#!/usr/bin/env python3
"""Stage reviewed main revisions for the installed Maintain scheduler."""
from __future__ import annotations

import argparse
import contextlib
import fcntl
import io
import json
import os
from dataclasses import dataclass
from pathlib import Path, PurePosixPath
import re
import secrets
import selectors
import signal
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import time

UPSTREAM = "https://github.com/Simple-With-Us/HogHunter.git"
DEFAULT_ROOT = Path.home() / "apps/lanes/_managed/hoghunter/maintain-runtime"
LAUNCHER = Path("scripts/robotic-vacuum.py")
PAYLOAD = Path("scripts/maintain-runtime.py")
MARKER = b"Hog Hunter managed Maintain runtime v1\n"
MAX_ARCHIVE = 12 * 1024 * 1024
MIN_FREE_BYTES = 256 * 1024 * 1024
ABI_VERSION = 2
MAX_REPLY_BYTES = 1024
REVISION = re.compile(r"[0-9a-f]{40}\Z")
POLICY = Path("config/robotic-vacuum.json")
REQUIRED = (
    LAUNCHER, PAYLOAD, Path("scripts/maintain.py"), Path("scripts/vacuum/scheduler.py"),
    Path("scripts/vacuum/lock.py"), Path("scripts/hoghunter-clean"),
    POLICY,
)


class MaintainRuntimeError(RuntimeError):
    pass


class UpdateDeferred(MaintainRuntimeError):
    """The payload ran correctly but could not fetch/stage safely."""


def report(message, *, error=False):
    # A full/unwritable launchd log must never change the scheduler outcome.
    # Keep protocol stdout separate: an unwritable reply is a bad plan.
    try:
        print(message, file=sys.stderr if error else sys.stdout, flush=True)
    except (OSError, ValueError):
        pass


def git(args, *, timeout=15):
    # The job needs no Git credentials, personal config, hooks or location overrides.
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
               GIT_TERMINAL_PROMPT="0", GIT_OPTIONAL_LOCKS="0")
    return subprocess.run(["/usr/bin/git", "--no-replace-objects", "-c", "credential.helper=",
                           "-c", "http.lowSpeedLimit=1024", "-c", "http.lowSpeedTime=10", *map(str, args)],
                          env=env, timeout=timeout, check=True, stdout=subprocess.PIPE)


def private_dir(path, *, create=False):
    if create:
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022:
        raise MaintainRuntimeError("managed directory is not private to its owner: " + str(path))


@contextlib.contextmanager
def locked(root):
    fd = os.open(root / ".update.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield


def atomic_bytes(dest, data):
    fd, name = tempfile.mkstemp(prefix=".stage-", dir=dest.parent)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(name, dest)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def validate_policy(data):
    """Refuse packaged policy bytes the scheduler's loader cannot use.

    Pure: it reads no file, environment or store.  It decodes as
    vacuum/config.py `load_config` does and requires a JSON object.  It lives
    here because the installed launcher is a copy of this file alone.
    """
    try:
        policy = json.loads(data.decode("utf-8"))
    except (ValueError, RecursionError) as error:
        raise MaintainRuntimeError("packaged policy is not valid UTF-8 JSON") from error
    if not isinstance(policy, dict):
        raise MaintainRuntimeError("packaged policy is not a JSON object")


def check_revision(path):
    private_dir(path)
    for relative in REQUIRED:
        candidate = path / relative
        if candidate.is_symlink() or not candidate.is_file():
            raise MaintainRuntimeError("candidate is missing " + str(relative))
    validate_policy((path / POLICY).read_bytes())
    for source in (path / "scripts").rglob("*.py"):
        compile(source.read_bytes(), str(source), "exec")


@dataclass(frozen=True)
class ActiveRevision:
    commit: str
    path: Path


def active(root):
    try:
        identity = json.loads((root / "current.json").read_bytes())
    except FileNotFoundError:
        return None
    if not isinstance(identity, dict):
        raise MaintainRuntimeError("invalid managed runtime pointer")
    commit, tree = identity.get("commit"), identity.get("tree")
    if (not isinstance(commit, str) or not REVISION.fullmatch(commit)
            or not isinstance(tree, str) or not re.fullmatch(r"[0-9a-f]{80}", tree)):
        raise MaintainRuntimeError("invalid managed runtime pointer")
    path = root / "revisions" / tree
    private_dir(path)
    # A missing updater is recoverable. A missing scheduler is not a usable
    # baseline, so verify this independently of the updater payload.
    source = path / LAUNCHER
    if source.is_symlink() or not source.is_file():
        raise MaintainRuntimeError("active revision is missing its scheduler")
    return ActiveRevision(commit, path)


def protocol_stdout(argv, *, timeout, env=None, cwd=None):
    """Read one small reply without buffering arbitrary child output."""
    deadline = time.monotonic() + timeout
    proc = subprocess.Popen(argv, env=env, cwd=cwd, start_new_session=True,
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL)
    pipe = proc.stdout
    assert pipe is not None
    reply = bytearray()
    reaped = False

    def remaining():
        left = deadline - time.monotonic()
        if left <= 0:
            raise MaintainRuntimeError("updater protocol timed out")
        return left

    try:
        with selectors.DefaultSelector() as selector:
            selector.register(pipe, selectors.EVENT_READ)
            while True:
                if not selector.select(remaining()):
                    raise MaintainRuntimeError("updater protocol timed out")
                # Read at most one byte over the cap to detect flooding.
                # We never call communicate() or accumulate any other output.
                part = os.read(pipe.fileno(), MAX_REPLY_BYTES + 1 - len(reply))
                if not part:
                    break
                reply.extend(part)
                if len(reply) > MAX_REPLY_BYTES:
                    raise MaintainRuntimeError("oversized updater reply")
        try:
            result = proc.wait(timeout=remaining())
            reaped = True
        except subprocess.TimeoutExpired as error:
            raise MaintainRuntimeError("updater protocol timed out") from error
        if result:
            raise MaintainRuntimeError(f"updater protocol child exited {result}")
        return bytes(reply)
    except BaseException:
        # Kill the whole new process group: a descendant inheriting stdout
        # must not keep the pipe or the planner alive after the deadline.
        if not reaped:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            try:
                proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                report("Maintain protocol child did not exit after SIGKILL", error=True)
        raise
    finally:
        pipe.close()


def smoke_start(path):
    # --help exits in argparse before opening the Maintain store.  Isolate the
    # home and prevent imports from placing bytecode in the staged revision.
    with tempfile.TemporaryDirectory(prefix=".probe-", dir=path.parent) as home:
        env = {"HOME": home, "PATH": "/usr/bin:/bin", "TMPDIR": home}
        subprocess.run([sys.executable, "-I", "-B", str(path / LAUNCHER), "--help"],
                       env=env, cwd=path, check=True, timeout=8,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)
        nonce = secrets.token_hex(16)
        reply = protocol_stdout([sys.executable, "-I", "-B", str(path / PAYLOAD),
                                 "--probe-managed", nonce],
                                env=env, cwd=path, timeout=8)
        if decode_reply(reply, nonce) != {"abi": ABI_VERSION, "nonce": nonce, "status": "probe"}:
            raise MaintainRuntimeError("candidate updater did not implement the managed protocol")


def stage_archive(root, tree, archive):
    revisions = root / "revisions"
    dest = revisions / tree
    if dest.exists():
        check_revision(dest)
        smoke_start(dest)
        return dest
    if len(archive) > MAX_ARCHIVE:
        raise MaintainRuntimeError("candidate exceeds managed archive size limit")
    if shutil.disk_usage(revisions).free < MIN_FREE_BYTES + len(archive):
        raise MaintainRuntimeError("insufficient free space to stage a revision without using the disk reserve")
    stage = Path(tempfile.mkdtemp(prefix=".stage-", dir=revisions))
    extracted = 0
    try:
        with tarfile.open(fileobj=io.BytesIO(archive), mode="r:") as package:
            for member in package:
                name = PurePosixPath(member.name)
                if (name.is_absolute() or ".." in name.parts or not name.parts
                        or name.parts[0] not in ("scripts", "config")):
                    raise MaintainRuntimeError("candidate archive escapes the managed revision")
                output = stage.joinpath(*name.parts)
                if member.isdir():
                    output.mkdir(mode=0o700, parents=True, exist_ok=True)
                elif member.isfile():
                    extracted += member.size
                    if extracted > len(archive):
                        raise MaintainRuntimeError("candidate expands beyond its archive allowance")
                    output.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                    with package.extractfile(member) as source, output.open("xb") as handle:
                        shutil.copyfileobj(source, handle)
                    output.chmod(0o700 if member.mode & 0o111 else 0o600)
                else:
                    raise MaintainRuntimeError("candidate archive contains a link or special file")
        check_revision(stage)
        smoke_start(stage)
        stage.rename(dest)
    finally:
        if stage.exists():
            shutil.rmtree(stage)
    return dest


def promote(root, candidate):
    # Update the commit and physical tree together, never mutate a working
    # tree.  A running tick continues using its original physical path.
    payload = {"commit": candidate.commit, "tree": candidate.path.name}
    atomic_bytes(root / "current.json", (json.dumps(payload) + "\n").encode())


def ensure_runtime(root):
    marker = root / "runtime-v1"
    if marker.is_symlink() or marker.read_bytes() != MARKER:
        raise MaintainRuntimeError("not a managed Maintain runtime")
    private_dir(root / "revisions")


def git_dir(root):
    repo = root / "objects.git"
    # git init inherits launchd's umask; create the root ourselves rather
    # than leaving it group-writable under a permissive umask.
    private_dir(repo, create=True)
    if not (repo / "HEAD").is_file():
        git(["init", "--bare", "--template=", repo])
    return ["--git-dir", repo]


def fetched_tip(prefix, *, fetch=False):
    if fetch:
        git([*prefix, "fetch", "--no-tags", "--no-recurse-submodules",
             UPSTREAM, "+refs/heads/main:refs/remotes/origin/main"])
    return git([*prefix, "rev-parse", "--verify", "refs/remotes/origin/main^{commit}"]).stdout.decode().strip()


def refresh_main(root):
    ensure_runtime(root)
    with locked(root):
        sha = fetched_tip(git_dir(root), fetch=True)
    if not REVISION.fullmatch(sha):
        raise MaintainRuntimeError("origin/main has no valid revision")
    return sha


def update(root, *, expected=None, activate=True, refreshed=False):
    ensure_runtime(root)
    with locked(root):
        previous = active(root)
        prefix = git_dir(root)
        sha = fetched_tip(prefix, fetch=not refreshed)
        if not REVISION.fullmatch(sha) or (expected is not None and sha != expected):
            raise MaintainRuntimeError("origin/main did not match the requested reviewed revision")
        if previous is not None:
            if previous.commit == sha:
                return previous
            git([*prefix, "merge-base", "--is-ancestor", previous.commit, sha])
        try:
            parts = git([*prefix, "rev-parse", f"{sha}:scripts", f"{sha}:config"]).stdout.decode().split()
            if len(parts) != 2 or not all(REVISION.fullmatch(part) for part in parts):
                raise MaintainRuntimeError("candidate has no valid scripts/config trees")
            tree = "".join(parts)
            if previous is not None and previous.path.name == tree:
                # App-only merges advance the commit receipt but need no new
                # scripts/config snapshot or repeated startup probe.
                path = previous.path
            else:
                data = git([*prefix, "archive", sha, "scripts", "config"]).stdout
                path = stage_archive(root, tree, data)
            candidate = ActiveRevision(sha, path)
            if activate:
                promote(root, candidate)
        except (OSError, subprocess.SubprocessError, MaintainRuntimeError,
                SyntaxError, ValueError, tarfile.TarError) as error:
            raise MaintainRuntimeError(f"main {sha} was not activated: {error}") from error
        if activate:
            report("Maintain runtime activated " + sha)
        return candidate


def install(root, expected):
    private_dir(root, create=True)
    marker = root / "runtime-v1"
    if not marker.exists():
        if marker.is_symlink() or any(root.iterdir()):
            raise MaintainRuntimeError("refusing to adopt an existing directory")
        atomic_bytes(marker, MARKER)
    if marker.is_symlink() or marker.read_bytes() != MARKER:
        raise MaintainRuntimeError("not a managed Maintain runtime")
    for item in ("scripts", "revisions"):
        private_dir(root / item, create=True)
    dest = root / LAUNCHER
    wrapper = Path(__file__).read_bytes()
    if dest.is_symlink() or (dest.exists() and dest.read_bytes() != wrapper):
        raise MaintainRuntimeError("managed launcher already exists with different contents")
    update(root, expected=expected)
    atomic_bytes(dest, wrapper)
    report("Staged launcher at " + str(dest) + "; launchd was not changed.")


def decode_reply(raw, nonce):
    if len(raw) > MAX_REPLY_BYTES:
        raise MaintainRuntimeError("oversized updater reply")
    value = json.loads(raw)
    if not isinstance(value, dict) or value.get("abi") != ABI_VERSION or value.get("nonce") != nonce:
        raise MaintainRuntimeError("invalid updater reply")
    return value


def payload_reply(nonce, *, root=None, expected=None):
    # Both the inert probe and actual planning use the same framed protocol.
    # The updateable payload may fetch and stage; it never promotes or runs
    # the current scheduler. Stable code owns both of those operations.
    reply = {"abi": ABI_VERSION, "nonce": nonce, "status": "probe"}
    if root is not None:
        try:
            candidate = update(root, expected=expected, activate=False, refreshed=True)
        except (OSError, subprocess.SubprocessError, MaintainRuntimeError) as error:
            report("Maintain payload deferred: " + str(error), error=True)
            reply["status"] = "deferred"
        else:
            reply.update(status="prepared", commit=candidate.commit, tree=candidate.path.name)
    return reply


def prepare_from_payload(root, baseline, tip):
    nonce = secrets.token_hex(16)
    raw = protocol_stdout([sys.executable, "-I", "-B", str(baseline.path / PAYLOAD),
                           "--plan-managed", str(root), tip, nonce], timeout=70)
    reply = decode_reply(raw, nonce)
    if reply.get("status") == "deferred":
        raise UpdateDeferred("payload could not stage its update")
    if reply.get("status") != "prepared":
        raise MaintainRuntimeError("updater did not prepare a revision")
    commit, tree = reply.get("commit"), reply.get("tree")
    if (not isinstance(commit, str) or not REVISION.fullmatch(commit)
            or not isinstance(tree, str) or not re.fullmatch(r"[0-9a-f]{80}", tree)):
        raise MaintainRuntimeError("updater proposed invalid revision")
    candidate = ActiveRevision(commit, root / "revisions" / tree)
    if commit != tip:
        raise MaintainRuntimeError(f"updater proposed {commit}, but checked main is {tip}")
    with locked(root):
        if active(root) != baseline:
            raise UpdateDeferred("managed receipt changed while staging")
        repo = root / "objects.git"
        private_dir(repo)
        prefix = ["--git-dir", repo]
        if fetched_tip(prefix) != commit:
            raise MaintainRuntimeError("prepared revision is not fetched origin/main")
        git([*prefix, "merge-base", "--is-ancestor", baseline.commit, commit])
        parts = git([*prefix, "rev-parse", f"{commit}:scripts", f"{commit}:config"]).stdout.decode().split()
        if len(parts) != 2 or "".join(parts) != tree:
            raise MaintainRuntimeError("prepared revision does not match fetched source trees")
        if candidate.path != baseline.path:
            check_revision(candidate.path)
            smoke_start(candidate.path)
        promote(root, candidate)
        report("Maintain runtime activated " + commit)
        return candidate


def still_active(root, baseline):
    try:
        return active(root) or baseline
    except Exception as error:
        report("Maintain receipt reread failed before dispatch: " + repr(error), error=True)
        return baseline


def run_tick(root, argv):
    private_dir(root)
    baseline = active(root)
    if baseline is None:
        raise MaintainRuntimeError("no staged scheduler to run")
    candidate = baseline
    try:
        # The stable dispatcher establishes the actual main revision. The
        # payload cannot keep the app stale by saying "same" or "deferred".
        # Unchanged ticks take only one fetch and no planner subprocess.
        tip = refresh_main(root)
    except Exception as error:
        report("Maintain main check deferred: " + repr(error) + "; keeping " + baseline.commit,
               error=True)
    else:
        if tip != baseline.commit:
            try:
                candidate = prepare_from_payload(root, baseline, tip)
            except Exception as error:
                report("Maintain updater could not stage main " + tip + ": " + repr(error)
                       + "; trying stable staging without another fetch", error=True)
                try:
                    candidate = update(root, expected=tip, refreshed=True)
                except Exception as fallback_error:
                    candidate = still_active(root, baseline)
                    report("Maintain stable update deferred: " + repr(fallback_error)
                           + "; keeping " + candidate.commit, error=True)
    # The only scheduler dispatch. It is intentionally outside all retries.
    script = candidate.path / LAUNCHER
    os.execv(sys.executable, [sys.executable, "-B", str(script), *argv])


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    try:
        source = Path(__file__).resolve()
        if source.name == LAUNCHER.name:
            run_tick(source.parents[1], argv)
            return 0
        if len(argv) == 2 and argv[0] == "--probe-managed":
            print(json.dumps(payload_reply(argv[1])))
            return 0
        if len(argv) == 4 and argv[0] == "--plan-managed":
            root = Path(argv[1]).resolve()
            if (source.parent.parent.parent != root / "revisions"
                    or not re.fullmatch(r"[0-9a-f]{80}", source.parent.parent.name)):
                raise MaintainRuntimeError("wrong managed payload path")
            if not REVISION.fullmatch(argv[2]):
                raise MaintainRuntimeError("invalid checked main revision")
            print(json.dumps(payload_reply(argv[3], root=root, expected=argv[2])))
            return 0
        parser = argparse.ArgumentParser(description=__doc__)
        parser.add_argument("--stage", required=True, metavar="REVIEWED_MAIN_SHA")
        parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
        args = parser.parse_args(argv)
        if not REVISION.fullmatch(args.stage):
            parser.error("--stage requires the full reviewed main SHA")
        install(args.root.expanduser(), args.stage)
        return 0
    except Exception as error:
        report("Maintain runtime: " + repr(error), error=True)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
