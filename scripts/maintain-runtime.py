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
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile

UPSTREAM = "https://github.com/Simple-With-Us/HogHunter.git"
DEFAULT_ROOT = Path.home() / "apps/lanes/_managed/hoghunter/maintain-runtime"
LAUNCHER = Path("scripts/robotic-vacuum.py")
PAYLOAD = Path("scripts/maintain-runtime.py")
MARKER = b"Hog Hunter managed Maintain runtime v1\n"
MAX_ARCHIVE = 12 * 1024 * 1024
MIN_FREE_BYTES = 256 * 1024 * 1024
BOOTSTRAP = b"""# Stable launchd ABI: no network or updater policy belongs here.
import json
import os
from pathlib import Path
import re
import sys

root = Path(__file__).resolve().parents[1]
try:
    identity = json.loads((root / "current.json").read_bytes())
    source = identity["tree"]
    if not re.fullmatch(r"[0-9a-f]{80}", source):
        raise ValueError("invalid active source")
    payload = root / "revisions" / source / "scripts/maintain-runtime.py"
    os.execv(sys.executable, [sys.executable, "-I", "-B", str(payload),
                              "--run-managed", str(root), *sys.argv[1:]])
except (OSError, ValueError, TypeError, KeyError) as error:
    print("Maintain managed launcher could not start: " + str(error),
          file=sys.stderr, flush=True)
    raise SystemExit(1)
"""
REVISION = re.compile(r"[0-9a-f]{40}\Z")
REQUIRED = (
    LAUNCHER, PAYLOAD, Path("scripts/maintain.py"), Path("scripts/vacuum/scheduler.py"),
    Path("scripts/vacuum/lock.py"), Path("scripts/hoghunter-clean"),
    Path("config/robotic-vacuum.json"),
)


class MaintainRuntimeError(RuntimeError):
    pass


def git(args, *, timeout=15):
    # The job needs no Git credentials, personal config, hooks or location overrides.
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
               GIT_TERMINAL_PROMPT="0", GIT_OPTIONAL_LOCKS="0")
    return subprocess.run(["/usr/bin/git", "--no-replace-objects", "-c", "credential.helper=", *map(str, args)],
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


def check_revision(path):
    private_dir(path)
    for relative in REQUIRED:
        candidate = path / relative
        if candidate.is_symlink() or not candidate.is_file():
            raise MaintainRuntimeError("candidate is missing " + str(relative))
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
    for entry in (LAUNCHER, PAYLOAD):
        source = path / entry
        if source.is_symlink() or not source.is_file():
            raise MaintainRuntimeError("active revision is missing " + str(entry))
    return ActiveRevision(commit, path)


def smoke_start(path):
    # --help exits in argparse before opening the Maintain store.  Isolate the
    # home and prevent imports from placing bytecode in the staged revision.
    with tempfile.TemporaryDirectory(prefix=".probe-", dir=path.parent) as home:
        env = {"HOME": home, "PATH": "/usr/bin:/bin", "TMPDIR": home}
        for executable, arg in ((LAUNCHER, "--help"), (PAYLOAD, "--probe-managed")):
            subprocess.run([sys.executable, "-I", "-B", str(path / executable), arg],
                           env=env, cwd=path, check=True, timeout=8,
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)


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


def update(root, *, expected=None):
    if (root / "runtime-v1").read_bytes() != MARKER:
        raise MaintainRuntimeError("not a managed Maintain runtime")
    private_dir(root / "revisions")
    with locked(root):
        previous = active(root)
        repo = root / "objects.git"
        if not repo.exists():
            git(["init", "--bare", "--template=", repo])
        private_dir(repo)
        prefix = ["--git-dir", repo]
        git([*prefix, "fetch", "--no-tags", "--no-recurse-submodules",
             UPSTREAM, "+refs/heads/main:refs/remotes/origin/main"])
        sha = git([*prefix, "rev-parse", "--verify", "refs/remotes/origin/main^{commit}"]).stdout.decode().strip()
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
            promote(root, candidate)
        except (OSError, subprocess.SubprocessError, MaintainRuntimeError,
                SyntaxError, ValueError, tarfile.TarError) as error:
            raise MaintainRuntimeError(f"main {sha} was not activated: {error}") from error
        print("Maintain runtime activated " + sha, flush=True)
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
    wrapper = BOOTSTRAP
    if dest.is_symlink() or (dest.exists() and dest.read_bytes() != wrapper):
        raise MaintainRuntimeError("managed launcher already exists with different contents")
    update(root, expected=expected)
    atomic_bytes(dest, wrapper)
    print("Staged launcher at " + str(dest) + "; launchd was not changed.", flush=True)


def run_tick(root, argv):
    private_dir(root)
    try:
        candidate = update(root)
    except (OSError, subprocess.SubprocessError, MaintainRuntimeError, SyntaxError, ValueError, tarfile.TarError) as error:
        candidate = active(root)
        if candidate is None:
            raise
        print("Maintain update deferred: " + str(error) + "; keeping " + candidate.commit,
              file=sys.stderr, flush=True)
    script = candidate.path / LAUNCHER
    os.execv(sys.executable, [sys.executable, str(script), *argv])


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    try:
        if argv == ["--probe-managed"]:
            return 0
        if len(argv) >= 2 and argv[0] == "--run-managed":
            root = Path(argv[1]).resolve()
            source = Path(__file__).resolve()
            if (source.parent.parent.parent != root / "revisions"
                    or not re.fullmatch(r"[0-9a-f]{80}", source.parent.parent.name)):
                raise MaintainRuntimeError("wrong managed payload path")
            run_tick(root, argv[2:])
            return 0
        parser = argparse.ArgumentParser(description=__doc__)
        parser.add_argument("--stage", required=True, metavar="REVIEWED_MAIN_SHA")
        parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
        args = parser.parse_args(argv)
        if not REVISION.fullmatch(args.stage):
            parser.error("--stage requires the full reviewed main SHA")
        install(args.root.expanduser(), args.stage)
        return 0
    except (OSError, subprocess.SubprocessError, MaintainRuntimeError, SyntaxError, ValueError, tarfile.TarError) as error:
        print("Maintain runtime: " + str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
