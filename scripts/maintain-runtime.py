#!/usr/bin/env python3
"""Stage reviewed main revisions for the installed Maintain scheduler."""
from __future__ import annotations

import argparse
import contextlib
import fcntl
import io
import os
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
MARKER = b"Hog Hunter managed Maintain runtime v1\n"
REVISION = re.compile(r"[0-9a-f]{40}\Z")
REQUIRED = (
    LAUNCHER, Path("scripts/maintain.py"), Path("scripts/vacuum/scheduler.py"),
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


def active(root):
    try:
        raw = os.readlink(root / "current")
    except FileNotFoundError:
        return None
    if not raw.startswith("revisions/") or not REVISION.fullmatch(raw[len("revisions/"):]):
        raise MaintainRuntimeError("invalid managed runtime pointer")
    candidate = root / raw
    private_dir(candidate)
    script = candidate / LAUNCHER
    if script.is_symlink() or not script.is_file():
        raise MaintainRuntimeError("active revision is missing its scheduler")
    return candidate


def smoke_start(path):
    # --help exits in argparse before opening the Maintain store.  Isolate the
    # home and prevent imports from placing bytecode in the staged revision.
    with tempfile.TemporaryDirectory(prefix=".probe-", dir=path.parent) as home:
        subprocess.run([sys.executable, "-I", "-B", str(path / LAUNCHER), "--help"],
                       env={"HOME": home, "PATH": "/usr/bin:/bin", "TMPDIR": home},
                       cwd=path, check=True, timeout=8,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)


def stage_archive(root, sha, archive):
    revisions = root / "revisions"
    dest = revisions / sha
    if dest.exists():
        check_revision(dest)
        smoke_start(dest)
        return dest
    stage = Path(tempfile.mkdtemp(prefix=".stage-", dir=revisions))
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
    # Rename a symlink, never a working tree.  Another already-running tick
    # continues using its original physical path.
    with tempfile.TemporaryDirectory(prefix=".pointer-", dir=root) as staging:
        pointer = Path(staging) / "next"
        pointer.symlink_to(candidate.relative_to(root))
        os.replace(pointer, root / "current")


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
            if previous.name == sha:
                return previous
            git([*prefix, "merge-base", "--is-ancestor", previous.name, sha])
        data = git([*prefix, "archive", sha, "scripts", "config"]).stdout
        candidate = stage_archive(root, sha, data)
        promote(root, candidate)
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
    wrapper = Path(__file__).read_bytes()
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
        print("Maintain update deferred (" + type(error).__name__ + "); keeping " + candidate.name,
              file=sys.stderr, flush=True)
    script = candidate / LAUNCHER
    os.execv(sys.executable, [sys.executable, str(script), *argv])


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    try:
        if Path(__file__).name == LAUNCHER.name:
            run_tick(Path(__file__).resolve().parents[1], argv)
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
