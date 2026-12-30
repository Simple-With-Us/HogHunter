#!/usr/bin/env python3
"""Bounded, pressure-gated server maintenance; stdout is a single v1 JSON result."""
from __future__ import annotations

import argparse
import contextlib
import datetime as dt
import fcntl
import grp
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import selectors
import signal
import stat
import subprocess
import time
import uuid

VERSION = 1
STRATEGIES = ("package-cache", "rotated-logs", "docker-images", "docker-build-cache",
              "git-tmp-pack", "node-package-cache", "stale-tmp", "apt-crash", "journal-archived",
              "agent-tmp-dirs", "fleet-scratch", "fleet-agent-cache", "fleet-lane-retire", "fleet-lane-deps")
DOCKER_STRATEGIES = ("docker-images", "docker-build-cache")
# Directory strategies (HH-260):  one root;  a candidate is a directory
# directly under the root whose WHOLE tree is at least the age floor old.
# Names on the denylist are never eligible.  The strategy stays report-only
# until the directory naming is agreed by the owner;  flipping
# AGENT_TMP_DIRS_REPORT_ONLY to False is that decision, not a code change.
AGENT_TMP_DIRS_REPORT_ONLY = True
DIR_WALK_LIMIT = 2000
DIR_SPECS = {
    "agent-tmp-dirs": ("/tmp", 7 * 86400,
                       (".X11-unix", ".ICE-unix", ".font-unix", ".Test-unix",
                        ".XIM-unix", "snap-private-tmp"),
                       ("systemd-private-", "snap.")),
}
# Shallow single-directory file strategies: directory, filename pattern, age
# floor in seconds, and name fragments that are never eligible.  Age floors
# for the strategies ported in HH-241 are chosen defaults at least as strict
# as the pre-existing file strategies (seven days; thirty for archived
# journals, matching rotated-logs); the orphan host script they replace was
# not readable from the repo, so its exact thresholds are not claimed here.
FILE_SPECS = {
    "package-cache": ("/var/cache/apt/archives", r"[A-Za-z0-9_.+%~-]+\.deb", 7 * 86400, ()),
    "rotated-logs": ("/var/log/fleet-backup", r"[A-Za-z0-9_.-]+\.log\.[0-9]+\.gz", 30 * 86400,
                     ("audit", "auth", "security")),
    "stale-tmp": ("/tmp", r"[A-Za-z0-9_.+%~-]+", 7 * 86400, ()),
    "apt-crash": ("/var/crash", r"[A-Za-z0-9_.+~-]+\.crash", 7 * 86400, ()),
}
# Bounded-walk file strategies: roots, filename pattern, age floor, maximum
# directory depth below each root.  Walks never follow symlinks, never enter
# a directory named node_modules, and stop at WALK_LIMIT visited entries.
# git tmp_pack files are only eligible inside a .git/objects/pack directory;
# archived journals are only the rotated ``*.journal~`` files, never an
# active ``*.journal``; node caches are only the fixed cache roots below,
# which is what makes the sweep cross-filesystem onto the fleet volume.
WALK_SPECS = {
    "git-tmp-pack": (("/mnt/fleet-extra/Code", "/root/Code"), r"tmp_pack_[A-Za-z0-9_.-]+", 7 * 86400, 2),
    "node-package-cache": (("/root/.npm/_cacache", "/root/.cache/pnpm",
                            "/root/.local/share/pnpm/store", "/root/.pnpm-store",
                            "/home/jay/.npm/_cacache", "/home/jay/.cache/pnpm",
                            "/home/jay/.local/share/pnpm/store",
                            "/mnt/fleet-extra/.npm/_cacache", "/mnt/fleet-extra/.cache/pnpm",
                            "/mnt/fleet-extra/.local/share/pnpm/store", "/mnt/fleet-extra/.pnpm-store",
                            "/mnt/fleet-extra/pnpm-store",
                            "/mnt/fleet-extra/agent-cache/npm/_cacache",
                            "/mnt/fleet-extra/agent-cache/pnpm",
                            "/mnt/fleet-extra/agent-cache/cache/pnpm"),
                           r"[A-Za-z0-9_.+%~-]+", 7 * 86400, 8),
    # pip only (HH-311):  each of its entries stands alone.  Single old files were
    # deleted out of installed Playwright browsers until the folders held nothing,
    # and uv, node-gyp and Prisma folders are installs that break the same way.
    "fleet-agent-cache": (("/mnt/fleet-extra/agent-cache/cache/pip",
                           "/mnt/fleet-extra/agent-cache/pip",
                           "/home/jay/.cache/pip",
                           "/root/.cache/pip"),
                          r"[A-Za-z0-9_.+%~-]+", 7 * 86400, 8),
    "journal-archived": (("/var/log/journal",), r"[A-Za-z0-9@_.-]+\.journal~", 30 * 86400, 2),
}
# Real /mnt/fleet-extra pnpm/npm caches hold 200k+ entries across roots; keep
# aggregate accounting while giving headroom alongside per-directory protected() caching.
WALK_LIMIT = 400000
SCRATCH_ROOTS = ("/mnt/fleet-extra/apps/scratch", "/mnt/fleet-extra/agent-cache/tmp", "/mnt/fleet-extra/scratch")
SCRATCH_AGE = 3 * 86400
# Agents keep working data in their scratch folders, and an idle file is not a
# finished one.  The inventory is reported and nothing is removed (HH-311,
# owner ruling 2026-12-30:  nothing an agent uses goes without asking first).
SCRATCH_REPORT_ONLY = True
LANE_DEPS_ROOT = "/mnt/fleet-extra/apps/lanes"
LANE_DEPS_AGE = 3 * 86400
# Mirrors scripts/vacuum/lanes.py REGENERABLE_NAMES, less DerivedData:  Linux
# has no Xcode, so a folder of that name here is somebody's copy (HH-300).  The
# fleet's dependency
# step never deletes removal-only .mypy_cache/.ruff_cache on its own, and
# every directory must be both untracked and explicitly ignored by Git.
LANE_DEPS_NAMES = frozenset(("node_modules", ".next", ".turbo", "dist", "build",
                             ".gradle", "Pods", "__pycache__",
                             ".venv", ".pytest_cache"))
# Entries one lane may cost (HH-295).  Each lane has its own allowance, so a
# large lane defers itself and never discards the lanes already checked.  The
# largest measured on 2026-12-25 held 297,285.
LANE_DEPS_WALK_LIMIT = 1000000
LANE_DEPS_SHARDS = 7
# With fleet-extra itself under pressure a scheduled run covers every lane and
# only the starting group rotates, once per slot of the four-hour cron, so a
# run that ends early is continued by the next one.
LANE_DEPS_SLOT = 4 * 3600
# HH-249 decisions 2 and 5:  a pressure pass at 85% used, and dependency
# folders may leave a lane idle for 24 hours, the floor and the gates the Mac
# engine already uses (DEPS_MIN_HOURS in scripts/vacuum/lanes.py).  Below 85%,
# and for a lane with uncommitted edits, the floor stays at LANE_DEPS_AGE.
LANE_DEPS_PRESSURE_PERCENT = 85.0
LANE_DEPS_PRESSURE_AGE = 86400
LANE_IDLE_AGE = 86400
REFLOG_TIME = re.compile(rb"> (\d{9,11}) [+-]\d{4}(?:\t|$)")
# No tree is started with less than this left of the work budget:  a tree cut
# short has fresh timestamps and would wait out the age floor again.
LANE_DEPS_TREE_RESERVE = 20
# Entries a second one tree is allowed for.  Walk and unlink together measured
# 19,400 a second on fleet-extra on 2026-12-25 with warm caches, so a tree needs
# this much slack to finish on a cold or busy volume.
LANE_DEPS_TREE_RATE = 8000
# Holds an inode by name without reading it or following a link.
PIN_FLAGS = getattr(os, "O_PATH", os.O_RDONLY | os.O_NONBLOCK) | os.O_NOFOLLOW
# Idle lane retirement (HH-286, owner approval 2026-12-29):  a linked worktree
# idle this long, clean and already pushed is removed whole;  its branch stays.
LANE_RETIRE_DAYS = 7
LANE_RETIRE_CONFIG = "/etc/hoghunter/lane-retire.json"
LANE_RETIRE_WALK_LIMIT = 400000
# Entries the look for links between lanes may read, over every tree together.
LANE_RETIRE_LINK_LIMIT = 4000000
# Seconds of the work budget it may use while other strategies wait their turn.
LANE_RETIRE_SHARE = 30
# A removal cut short leaves a held lock and half a lane, so none is started
# without this many seconds plus one for every LANE_DEPS_TREE_RATE entries.
LANE_RETIRE_RESERVE = 10
# Ignored folders any tool rebuilds.  Everything else Git ignores (databases,
# env files, notes) holds the lane, because `git worktree remove` deletes it.
LANE_RETIRE_CACHE_NAMES = LANE_DEPS_NAMES | {".mypy_cache", ".ruff_cache", ".tox", ".nox",
                                             ".parcel-cache", ".swc", ".nyc_output"}
LANE_RETIRE_CACHE_FILES = (".pyc", ".tsbuildinfo")
# A cleaner has deleted committed files from folders with these names.  Unstaged
# deletions there, and nothing else, are put back before the lane is removed.
LANE_RETIRE_RESTORE_NAMES = frozenset(("build", "__pycache__"))
LANE_RETIRE_RESTORE_LIMIT = 1000
# The most of a lane's own HEAD log that is read, and the most commits it may name.
LANE_RETIRE_REFLOG_BYTES = 1024**2
LANE_RETIRE_REFLOG_IDS = 512
LANE_RETIRE_GITHUB = re.compile(r"(?:https://(?:[^/@\s]+@)?github\.com/|ssh://git@github\.com(?::22)?/|git@github\.com:)\S+")
LANE_RETIRE_OPERATIONS = ("MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG", "BISECT_START",
                          "rebase-merge", "rebase-apply", "sequencer")
LANE_RETIRE_REFERENCE_ROOTS = (
    "/etc/systemd", "/run/systemd/system", "/run/systemd/transient", "/usr/lib/systemd/system",
    "/usr/local/lib/systemd", "/etc/crontab", "/etc/anacrontab", "/etc/cron.d", "/etc/cron.hourly",
    "/etc/cron.daily", "/etc/cron.weekly", "/etc/cron.monthly", "/var/spool/cron",
    "/usr/local/bin", "/usr/local/sbin", "/usr/local/libexec",
    "/home/jay/.local/bin", "/home/jay/.local/libexec", "/home/jay/.config/systemd")
LANE_RETIRE_REFERENCE_BYTES = 8 * 1024**2
LANE_SELECTOR = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}/[A-Za-z0-9][A-Za-z0-9._-]{0,127}")
LANE_DEPS_SKIP_OUTER_DIRS = frozenset(("test", "tests", "__tests__", "docs", ".build", "Fixtures", "DerivedData"))
SCRATCH_PRESERVE_DIRS = frozenset((".git", "node_modules", "bin", "bin-shim", "node26bin"))
SCRATCH_PRESERVE_SUFFIXES = (
    ".tar", ".tar.gz", ".tgz", ".tar.zst", ".tzst", ".tar.bz2", ".tbz2",
    ".tar.xz", ".txz", ".zip", ".7z", ".zst", ".sql", ".dump", ".bak",
    ".backup", ".db", ".sqlite", ".sqlite3", ".bundle",
)
SCRATCH_PRESERVE_TOKENS = ("recovery", "backup", "salvage")
SCRATCH_PRESERVE_RE = re.compile(r"\.(?:tar(?:\.[^.]+)+|sqlite\d*(?:-[a-z0-9]+)?|db-(?:wal|shm|journal))$")
HUMAN_DURATION_UNITS = {"second": 1, "minute": 60, "hour": 3600, "day": 86400,
                        "week": 7 * 86400, "month": 28 * 86400, "year": 365 * 86400}
HUMAN_DURATION_RE = re.compile(r"^(?:About\s+)?(\d+)\s+(second|minute|hour|day|week|month|year)s?\s+ago$")
HUMAN_DURATION_EXACT = {
    "Less than a second ago": 0,
    "About a minute ago": 0,
    "a minute ago": 60,
    "About an hour ago": 0,
    "an hour ago": 3600,
    "About a day ago": 86400,
    "a day ago": 86400,
    "About a week ago": 7 * 86400 - 1,
    "a week ago": 7 * 86400,
    "About a month ago": 28 * 86400 - 1,
    "a month ago": 28 * 86400,
    "About a year ago": 365 * 86400 - 1,
    "a year ago": 365 * 86400,
}


def is_preserved_scratch_file(name):
    """True for archives, backups, databases, SQLite sidecars, bundles, and recovery artifacts."""
    lowered = name.casefold()
    return (lowered.endswith(SCRATCH_PRESERVE_SUFFIXES)
            or bool(SCRATCH_PRESERVE_RE.search(lowered))
            or any(tok in lowered for tok in SCRATCH_PRESERVE_TOKENS))
DOCKER = ["/usr/bin/docker", "--host", "unix:///var/run/docker.sock"]
BUILD = DOCKER + ["buildx", "--builder", "default"]
AGE = 7 * 86400
LIMIT = 1000
# Tagged generations of one repository that always survive a reclaim: the
# current generation and the one before it, the rollback target (HH-242).
KEEP_GENERATIONS = 2
# The pressure gate the scheduled run and fleet-extra share, reported to the
# UI so the Mac card and the phone can say when a scheduled run would wake.
PRESSURE_USED_PERCENT = 80.0
PRESSURE_FREE_BYTES = 25 * 1024**3
SIZE_RE = re.compile(r"^(\d+(?:\.\d+)?)([kKMGTP]?B)$")
SIZE_MULTIPLIER = {"B": 1, "kB": 1000, "KB": 1000, "MB": 1000**2,
                   "GB": 1000**3, "TB": 1000**4, "PB": 1000**5}
def size_text_bytes(text):
    """A buildx `Size` string ("1.234GB") in bytes, or None when it is not one.
    Strict on purpose: an unrecognised unit is reported as unknown, never guessed."""
    if not isinstance(text, str):
        return None
    m = SIZE_RE.fullmatch(text.strip())
    if not m:
        return None
    mult = SIZE_MULTIPLIER.get(m.group(2))
    if mult is None:
        return None
    return int(round(float(m.group(1)) * mult))


class StopWork(Exception):
    pass


class LaneHeld(Exception):
    """A lane stays, for this reason;  "deferred" means it was not fully judged."""


class Maintenance:
    def __init__(self, root=Path("/"), runner=None, disk=None, clock=time.time,
                 monotonic=time.monotonic, active_files=None, budget=90, audit=None):
        self.root = Path(root)
        self.runner = runner or self.command
        self.disk = disk or self.measure_disk
        self.clock, self.monotonic = clock, monotonic
        self.deadline = monotonic() + budget
        self.active_files = active_files or self.open_files
        self.process_cwds = set()
        self.audit = audit or self.append_audit
        self.cancelled = False
        self.uncertain_child = False
        self.lock = self.path("/run/fleet-housekeeper.lock")
        self.owner = None
        self.lock_state = "unknown"
        self.removed_file_bytes = 0
        self.removed_file_bytes_by_filesystem = {}
        self.filesystem_mismatches = []
        self._mismatch_keys = set()

    def path(self, absolute):
        return self.root / absolute.lstrip("/")

    def credit_removed_bytes(self, st_dev, size):
        self.removed_file_bytes += size
        key = str(int(st_dev))
        self.removed_file_bytes_by_filesystem[key] = self.removed_file_bytes_by_filesystem.get(key, 0) + size

    def check(self):
        if self.cancelled:
            raise StopWork("cancelled")
        if self.monotonic() >= self.deadline:
            raise StopWork("work budget exhausted")

    @staticmethod
    def usage(s):
        """Use df's denominator so reserved blocks cannot mask user-space pressure."""
        used = s.f_blocks - s.f_bfree
        available = max(0, s.f_bavail)
        if used < 0 or used + available <= 0 or s.f_frsize <= 0 or available > s.f_bfree:
            raise ValueError("invalid filesystem capacity")
        return {"free_bytes": available * s.f_frsize, "total_bytes": s.f_blocks * s.f_frsize,
                "reserved_bytes": (s.f_bfree - available) * s.f_frsize,
                "used_percent": round(100 * used / (used + available), 2)}

    def measure_disk(self):
        return self.usage(os.statvfs(self.root))

    @staticmethod
    def resolved(path):
        """The fully resolved path: every symlink component followed."""
        return Path(os.path.realpath(path))

    def device_of(self, path):
        """The real filesystem device behind a path, from a stat of its
        fully resolved form, or None when the path cannot be stated.  A
        path name alone never states a filesystem: a chain such as
        /data/backups -> /mnt/fleet-extra/backups -> /backups can land on
        a different device than the name suggests (measured on the fleet
        server, 2026-11-30), so every act and every reported byte in this
        tool is attributed through this resolution, never the name."""
        try:
            return os.stat(self.resolved(path)).st_dev
        except OSError:
            return None

    def intended_device(self, absolute):
        """The device a target path is accounted against: the device
        behind the fleet-extra mount for targets under it, the root
        device for every other target.  The anchor itself is resolved,
        so the intended device is the real device of the filesystem the
        strategy exists to relieve, not a device inferred from a name."""
        if absolute == "/mnt/fleet-extra" or absolute.startswith("/mnt/fleet-extra/"):
            return self.device_of(self.path("/mnt/fleet-extra"))
        return self.device_of(self.root)

    def record_mismatch(self, strategy, absolute, intended, real, path):
        """Record that a target's real device differs from the device its
        strategy intends to relieve.  The mismatch is always reported.
        A directory or walk root that resolves onto another filesystem
        is still acted on, but only under its real device's accounting:
        its bytes are never reported under the intended filesystem.
        An entry inside a tree that sits on a different device than the
        tree's root is never entered or acted on; that crossing is the
        boundary the accounting must not cross silently."""
        record = {"strategy": strategy, "path": absolute,
                  "resolved_path": str(self.resolved(path)),
                  "intended_device": intended, "real_device": real}
        key = (strategy, absolute, record["resolved_path"], intended, real)
        if key not in self._mismatch_keys:
            self._mismatch_keys.add(key)
            self.filesystem_mismatches.append(record)
        return record

    def measure_fleet_extra(self):
        """Fleet-extra mount usage, or None when it is not mounted.

        The volume that fills (lanes, scratch, runtime data) is not the
        root filesystem this tool historically gated on, so a root-only
        reading left the fullest disk unmeasured and uncleaned.  The
        mount name alone is not evidence: the resolved path must land on
        a device other than the root device, or the reading would be the
        root filesystem's numbers credited to the fleet volume.
        """
        mount = self.path("/mnt/fleet-extra")
        try:
            # Mount detection runs on the resolved path, not the name:
            # ismount answers False for any symlink, so a fleet anchor
            # reached through a symlink chain would never be measured.
            if not os.path.ismount(self.resolved(mount)):
                return None
            device = self.device_of(mount)
            if device is None or device == self.device_of(self.root):
                return None
            s = os.statvfs(self.resolved(mount))
        except OSError:
            return None
        return {"mount": "/mnt/fleet-extra", "device": device, **self.usage(s)}

    def command(self, argv, *, identity=None, timeout=20):
        """Own the process group; cap output and kill/reap on timeout/cancellation."""
        self.check()
        end = min(self.deadline, self.monotonic() + timeout)
        child_env = {"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "HOME": "/root", "LC_ALL": "C"}
        credentials = {}
        if identity is not None:
            uid, gid, groups = identity
            child_env.update(HOME="/nonexistent", GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1",
                             GIT_OPTIONAL_LOCKS="0")
            credentials.update(user=uid, group=gid, extra_groups=groups)
        proc = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                start_new_session=True, env=child_env, **credentials)
        out = bytearray()
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(proc.stdout, selectors.EVENT_READ)
                while selector.get_map():
                    self.check()
                    if self.monotonic() >= end:
                        raise StopWork("subprocess timeout")
                    for key, _ in selector.select(0.1):
                        chunk = os.read(key.fd, 65536)
                        if not chunk:
                            selector.unregister(key.fileobj)
                        else:
                            out.extend(chunk)
                            if len(out) > 1024 * 1024:
                                raise StopWork("subprocess output limit")
                # A process may close stdout and continue running.
                while proc.poll() is None:
                    self.check()
                    if self.monotonic() >= end:
                        raise StopWork("subprocess timeout")
                    time.sleep(0.05)
            return proc.returncode, out.decode("utf-8", errors="strict")
        finally:
            if proc.poll() is None:
                # Read-only inventory is safe after owned-group termination and
                # reap.  Mutation uncertainty is separately persisted *before*
                # dispatch, since daemon work can outlive even a reaped CLI.
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                except OSError:
                    self.uncertain_child = True
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.uncertain_child = True
            finally:
                proc.stdout.close()

    def protected(self, path):
        """No symlink component; case-insensitive keep marker on any parent."""
        for parent in [path, *path.parents]:
            self.check()
            if parent.is_symlink():
                return True
            if parent.is_dir():
                with os.scandir(parent) as entries:
                    for i, entry in enumerate(entries):
                        if i >= LIMIT:
                            return True
                        if entry.name.casefold() == ".janitor-keep":
                            return True
            if parent == self.root:
                break
        return False

    def open_files(self):
        """Unknown/incomplete /proc inventory refuses local file deletion."""
        found, cwds, count = set(), set(), 0
        with os.scandir(self.path("/proc")) as processes:
            for i, process in enumerate(processes):
                self.check()
                if i >= 10000:
                    raise StopWork("process inventory limit")
                if not process.name.isdecimal():
                    continue
                try:
                    # A process's working directory is a hold on a directory
                    # tree even with no descriptor open inside it, so the
                    # cwd target joins the active set (HH-260).
                    count += 1
                    self.check()
                    if count > 50000:
                        raise StopWork("file descriptor inventory limit")
                    try:
                        s = os.stat(Path(process.path) / "cwd")
                        found.add((s.st_dev, s.st_ino))
                        # The path as well:  a process anywhere inside a lane
                        # holds the whole lane, not only its own directory.
                        cwds.add(os.readlink(Path(process.path) / "cwd"))
                    except FileNotFoundError:
                        pass
                    with os.scandir(Path(process.path) / "fd") as descriptors:
                        for fd in descriptors:
                            count += 1
                            self.check()
                            if count > 50000:
                                raise StopWork("file descriptor inventory limit")
                            try:
                                s = os.stat(fd.path)
                                found.add((s.st_dev, s.st_ino))
                            except FileNotFoundError:
                                pass
                except FileNotFoundError:
                    pass
        self.process_cwds = cwds
        return found

    def dir_trees(self, strategy):
        """Inventory orphaned agent scratch directories under one root (HH-260).

        A candidate is one directory directly under the root:  not a symlink,
        not excluded by name, not protected, its own mtime and ctime at least
        the age floor old, its (dev, inode) not held by a running process, and
        no entry inside (bounded walk) modified or created within the age
        floor -- the whole tree is idle.  Symlinks and non-regular entries
        inside make the tree ineligible, so removal never meets one.  Bytes
        are counted per tree into dir_tree_sizes;  hard-linked files inside
        are removed if the owner activates the strategy but are never
        credited bytes, because the space lives at the other links.
        """
        root_path, age, excluded_names, excluded_prefixes = DIR_SPECS[strategy]
        root = self.path(root_path)
        if not root.exists() or root.is_symlink() or self.protected(root):
            return []
        intended = self.intended_device(root_path)
        real = self.device_of(root)
        if real is None:
            self.record_mismatch(strategy, root_path, intended, real, root)
            return []
        if real != intended:
            self.record_mismatch(strategy, root_path, intended, real, root)
            intended = real
        active = self.active_files()
        self.dir_tree_sizes = {}
        self.dir_walk_capped = 0
        candidates = []
        with os.scandir(root) as entries:
            for i, entry in enumerate(entries):
                self.check()
                if i >= LIMIT:
                    raise StopWork("directory inventory limit")
                if entry.name in excluded_names:
                    continue
                if any(entry.name.startswith(prefix) for prefix in excluded_prefixes):
                    continue
                if entry.is_symlink() or not entry.is_dir(follow_symlinks=False):
                    continue
                s = entry.stat(follow_symlinks=False)
                if s.st_dev != intended:
                    self.record_mismatch(strategy, root_path + "/" + entry.name,
                                         intended, s.st_dev, Path(entry.path))
                    continue
                if self.protected(Path(entry.path)):
                    continue
                if (s.st_dev, s.st_ino) in active:
                    continue
                if self.clock() - max(s.st_mtime, s.st_ctime) < age:
                    continue
                size = self.dir_tree_idle_bytes(entry.path, age, active, intended)
                if size is None:
                    continue
                candidates.append((entry.path, s))
                self.dir_tree_sizes[entry.path] = size
        candidates.sort(key=lambda item: item[0])
        return candidates

    def dir_tree_idle_bytes(self, directory, age, active, intended):
        """Whole-tree idleness and byte total, bounded;  None when not idle.

        A tree qualifies when every entry stays on the tree's own device, is
        a regular single-link file or a directory, is not held open and is
        not a process cwd, and has mtime and ctime at least the age floor
        old.  The walk is bounded;  exceeding the cap, an unreadable
        directory, a symlink, a device hop or any other non-regular entry
        fails the tree closed.
        """
        total = 0
        visited = 0
        stack = [directory]
        while stack:
            self.check()
            current = stack.pop()
            try:
                with os.scandir(current) as entries:
                    listing = list(entries)
            except OSError:
                return None
            for entry in listing:
                self.check()
                visited += 1
                if visited > DIR_WALK_LIMIT:
                    self.dir_walk_capped += 1
                    return None
                try:
                    s = entry.stat(follow_symlinks=False)
                except OSError:
                    return None
                if stat.S_ISLNK(s.st_mode) or not (stat.S_ISREG(s.st_mode) or stat.S_ISDIR(s.st_mode)):
                    return None
                if s.st_dev != intended:
                    return None
                if (s.st_dev, s.st_ino) in active:
                    return None
                if self.clock() - max(s.st_mtime, s.st_ctime) < age:
                    return None
                if stat.S_ISDIR(s.st_mode):
                    stack.append(entry.path)
                elif s.st_nlink == 1:
                    total += int(s.st_size)
        return total

    def files(self, strategy):
        directory_path, pattern, age, excluded = FILE_SPECS[strategy]
        directory = self.path(directory_path)
        if not directory.exists() or self.protected(directory):
            return []
        intended = self.intended_device(directory_path)
        real = self.device_of(directory)
        if real is None:
            self.record_mismatch(strategy, directory_path, intended, real, directory)
            return []
        if real != intended:
            # The target resolves onto another filesystem (a /tmp tmpfs,
            # a symlink chain onto the fleet volume): record the
            # mismatch, then act under the real device's accounting so
            # a strategy that legitimately lives on its own filesystem
            # is not a permanent no-op, and its bytes are never
            # credited to the intended filesystem.
            self.record_mismatch(strategy, directory_path, intended, real, directory)
            intended = real
        candidates = []
        with os.scandir(directory) as entries:
            for i, entry in enumerate(entries):
                self.check()
                if i >= LIMIT:
                    raise StopWork("directory inventory limit")
                if any(word in entry.name.casefold() for word in excluded):
                    continue
                if not re.fullmatch(pattern, entry.name):
                    continue
                s = entry.stat(follow_symlinks=False)
                if stat.S_ISREG(s.st_mode) and s.st_dev != intended:
                    self.record_mismatch(strategy, directory_path + "/" + entry.name,
                                         intended, s.st_dev, Path(entry.path))
                    continue
                if stat.S_ISREG(s.st_mode) and s.st_nlink == 1 and self.clock() - max(s.st_mtime, s.st_ctime) >= age:
                    candidates.append((entry.name, s))
        return candidates

    def git_tmp_pack_walk(self, root_path, pattern, age, max_depth=6):
        """Walk grouping directories up to max_depth and inspect only
        <repo>/.git/objects/pack and worktrees/*/objects/pack inside repositories,
        so large repo working trees never burn WALK_LIMIT before reaching pack dirs."""
        root = self.path(root_path)
        if not root.exists() or root.is_symlink() or self.protected(root):
            return []
        intended = self.intended_device(root_path)
        real = self.device_of(root)
        if real is None:
            self.record_mismatch("git-tmp-pack", root_path, intended, real, root)
            return []
        if real != intended:
            self.record_mismatch("git-tmp-pack", root_path, intended, real, root)
            intended = real
        candidates = []
        visited = 0
        stack = [(root, 0)]
        while stack:
            self.check()
            directory, depth = stack.pop()
            try:
                with os.scandir(directory) as entries:
                    listing = list(entries)
            except OSError:
                continue
            git_entry = next((e for e in listing if e.name == ".git"), None)
            if git_entry is not None:
                if not git_entry.is_symlink() and git_entry.is_dir(follow_symlinks=False):
                    git_dir = Path(git_entry.path)
                    try:
                        gs = git_dir.lstat()
                    except OSError:
                        gs = None
                    if gs is not None and gs.st_dev != intended:
                        self.record_mismatch("git-tmp-pack", "/" + str(git_dir.relative_to(self.root)),
                                             intended, gs.st_dev, git_dir)
                        continue
                    pack_dirs = [git_dir / "objects" / "pack"]
                    worktrees_dir = git_dir / "worktrees"
                    if not worktrees_dir.is_symlink() and worktrees_dir.is_dir():
                        try:
                            with os.scandir(worktrees_dir) as wt_entries:
                                for wt in wt_entries:
                                    if not wt.is_symlink() and wt.is_dir(follow_symlinks=False):
                                        pack_dirs.append(Path(wt.path) / "objects" / "pack")
                        except OSError:
                            pass
                    for pack_dir in pack_dirs:
                        self.check()
                        if pack_dir.is_symlink() or not pack_dir.is_dir() or self.protected(pack_dir):
                            continue
                        ps = pack_dir.lstat()
                        if ps.st_dev != intended:
                            continue
                        try:
                            with os.scandir(pack_dir) as entries:
                                for entry in entries:
                                    self.check()
                                    visited += 1
                                    if visited > WALK_LIMIT:
                                        raise ValueError("walk inventory limit")
                                    if entry.is_symlink():
                                        continue
                                    try:
                                        s = entry.stat(follow_symlinks=False)
                                    except OSError:
                                        continue
                                    if not stat.S_ISREG(s.st_mode) or s.st_nlink != 1:
                                        continue
                                    if not re.fullmatch(pattern, entry.name):
                                        continue
                                    if s.st_dev != intended:
                                        self.record_mismatch("git-tmp-pack", "/" + str(Path(entry.path).relative_to(self.root)),
                                                             intended, s.st_dev, Path(entry.path))
                                        continue
                                    if self.clock() - max(s.st_mtime, s.st_ctime) < age:
                                        continue
                                    candidates.append((entry.path, s))
                        except OSError:
                            continue
                # Never descend into a repository or worktree working tree.
                continue
            for entry in listing:
                self.check()
                if (entry.name.startswith(".") or entry.name == "node_modules"
                        or entry.is_symlink() or not entry.is_dir(follow_symlinks=False)):
                    continue
                visited += 1
                if visited > WALK_LIMIT:
                    raise ValueError("walk inventory limit")
                try:
                    rs = entry.stat(follow_symlinks=False)
                except OSError:
                    continue
                if rs.st_dev != intended:
                    self.record_mismatch("git-tmp-pack", "/" + str(Path(entry.path).relative_to(self.root)),
                                         intended, rs.st_dev, Path(entry.path))
                    continue
                if depth < max_depth:
                    stack.append((Path(entry.path), depth + 1))
        return candidates

    def walk_files(self, strategy):
        """Bounded, symlink-free walk for the cross-directory strategies.

        Candidates are (absolute path string, stat) pairs so removal can
        revalidate each file in its own parent directory.  A protected or
        symlinked root or parent refuses that root, never the whole run's
        other roots; an unreadable directory is skipped, matching the
        shallow strategies' missing-directory behaviour.
        """
        roots, pattern, age, max_depth = WALK_SPECS[strategy]
        if strategy == "git-tmp-pack":
            candidates = []
            for root_path in roots:
                candidates.extend(self.git_tmp_pack_walk(root_path, pattern, age, max_depth=max_depth))
            candidates.sort(key=lambda item: item[0])
            return candidates
        candidates = []
        visited = 0
        protected_cache = {}
        for root_path in roots:
            if strategy == "fleet-agent-cache":
                visited = 0
            root = self.path(root_path)
            if not root.exists() or root.is_symlink():
                continue
            dir_protected = protected_cache.get(root)
            if dir_protected is None:
                dir_protected = self.protected(root)
                protected_cache[root] = dir_protected
            if dir_protected:
                continue
            intended = self.intended_device(root_path)
            real = self.device_of(root)
            if real is None:
                self.record_mismatch(strategy, root_path, intended, real, root)
                continue
            if real != intended:
                # As in files(): record the mismatch and walk under the
                # real device's accounting; entries that cross onto yet
                # another device are still refused below.
                self.record_mismatch(strategy, root_path, intended, real, root)
                intended = real
            stack = [(root, 0)]
            while stack:
                self.check()
                directory, depth = stack.pop()
                try:
                    with os.scandir(directory) as entries:
                        listing = list(entries)
                except OSError:
                    continue
                dir_protected = None
                for entry in listing:
                    self.check()
                    visited += 1
                    if visited > WALK_LIMIT:
                        raise ValueError("walk inventory limit")
                    try:
                        s = entry.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    if stat.S_ISDIR(s.st_mode):
                        if s.st_dev != intended:
                            # A directory on another device (a mount or a
                            # resolved hop) is another filesystem's tree:
                            # never entered under this root's accounting.
                            self.record_mismatch(strategy, "/" + str(Path(entry.path).relative_to(self.root)),
                                                 intended, s.st_dev, Path(entry.path))
                            continue
                        if (depth < max_depth and not entry.is_symlink()
                                and entry.name != "node_modules"):
                            stack.append((Path(entry.path), depth + 1))
                        continue
                    if not stat.S_ISREG(s.st_mode) or s.st_nlink != 1:
                        continue
                    if not re.fullmatch(pattern, entry.name):
                        continue
                    if s.st_dev != intended:
                        self.record_mismatch(strategy, "/" + str(Path(entry.path).relative_to(self.root)),
                                             intended, s.st_dev, Path(entry.path))
                        continue
                    if self.clock() - max(s.st_mtime, s.st_ctime) < age:
                        continue
                    if dir_protected is None:
                        dir_protected = protected_cache.get(directory)
                        if dir_protected is None:
                            dir_protected = self.protected(directory)
                            protected_cache[directory] = dir_protected
                    if dir_protected:
                        continue
                    candidates.append((entry.path, s))
        candidates.sort(key=lambda item: item[0])
        return candidates

    def scratch_candidates(self):
        """Idle regular files (>= SCRATCH_AGE) under SCRATCH_ROOTS, skipping .git and node_modules."""
        candidates = []
        protected_cache = {}
        for root_path in SCRATCH_ROOTS:
            visited = 0
            root = self.path(root_path)
            if not root.exists() or root.is_symlink():
                continue
            dir_protected = protected_cache.get(root)
            if dir_protected is None:
                dir_protected = self.protected(root)
                protected_cache[root] = dir_protected
            if dir_protected:
                continue
            intended = self.intended_device(root_path)
            real = self.device_of(root)
            if real is None:
                self.record_mismatch("fleet-scratch", root_path, intended, real, root)
                continue
            if real != intended:
                self.record_mismatch("fleet-scratch", root_path, intended, real, root)
                intended = real
            stack = [(root, 0)]
            while stack:
                self.check()
                directory, depth = stack.pop()
                try:
                    with os.scandir(directory) as entries:
                        listing = list(entries)
                except OSError:
                    continue
                if any(entry.name == ".git" for entry in listing):
                    # Any directory holding a .git file or directory is a checkout/worktree:
                    # never strip files or descend inside it.
                    continue
                dir_protected = None
                for entry in listing:
                    self.check()
                    visited += 1
                    if visited > WALK_LIMIT:
                        raise ValueError("walk inventory limit")
                    if entry.name in SCRATCH_PRESERVE_DIRS:
                        continue
                    try:
                        s = entry.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    if stat.S_ISDIR(s.st_mode):
                        if s.st_dev != intended:
                            self.record_mismatch("fleet-scratch", "/" + str(Path(entry.path).relative_to(self.root)),
                                                 intended, s.st_dev, Path(entry.path))
                            continue
                        if depth < 8 and not entry.is_symlink():
                            stack.append((Path(entry.path), depth + 1))
                        continue
                    if not stat.S_ISREG(s.st_mode) or s.st_nlink != 1 or is_preserved_scratch_file(entry.name):
                        continue
                    if s.st_dev != intended:
                        self.record_mismatch("fleet-scratch", "/" + str(Path(entry.path).relative_to(self.root)),
                                             intended, s.st_dev, Path(entry.path))
                        continue
                    if self.clock() - max(s.st_mtime, s.st_ctime) < SCRATCH_AGE:
                        continue
                    if dir_protected is None:
                        dir_protected = protected_cache.get(directory)
                        if dir_protected is None:
                            dir_protected = self.protected(directory)
                            protected_cache[directory] = dir_protected
                    if dir_protected:
                        continue
                    candidates.append((entry.path, s))
        candidates.sort(key=lambda item: item[0])
        return candidates

    def lane_dep_tree_idle_bytes(self, directory, age, active, intended, budget=None):
        """Inspect one candidate dependency/build dir inside a linked worktree.
        Symlinks inside node_modules (e.g. .bin) are allowed as leaf unlinks
        provided they are not followed and their own timestamps are >= age;
        nested .git, cross-device mounts, open files, or non-regular entries
        reject the tree.  When the lane's budget is passed, reaching
        LANE_DEPS_WALK_LIMIT or its time marks budget["truncated"] = True."""
        total = 0
        visited = 0
        stack = [directory]
        while stack:
            self.check()
            current = stack.pop()
            try:
                with os.scandir(current) as entries:
                    listing = list(entries)
            except OSError:
                return None
            for entry in listing:
                self.check()
                visited += 1
                if budget is not None:
                    budget["visited"] += 1
                    if budget["visited"] > LANE_DEPS_WALK_LIMIT or self.monotonic() >= budget["until"]:
                        budget["truncated"] = True
                        return None
                if visited > LANE_DEPS_WALK_LIMIT:
                    return None
                if entry.name == ".git" or entry.name.casefold() == ".janitor-keep":
                    return None
                try:
                    s = entry.stat(follow_symlinks=False)
                except OSError:
                    return None
                if s.st_dev != intended:
                    return None
                if (s.st_dev, s.st_ino) in active:
                    return None
                if self.clock() - max(s.st_mtime, s.st_ctime) < age:
                    return None
                if stat.S_ISLNK(s.st_mode):
                    continue
                if stat.S_ISDIR(s.st_mode):
                    stack.append(entry.path)
                elif stat.S_ISREG(s.st_mode):
                    if s.st_nlink == 1:
                        total += int(s.st_size)
                else:
                    return None
        return total

    @staticmethod
    def lane_git_identity():
        try:
            account = pwd.getpwnam("jay")
            fleet_gid = grp.getgrnam("fleet").gr_gid
            if (account.pw_uid == 0 or account.pw_gid == 0 or fleet_gid == 0
                    or fleet_gid not in os.getgrouplist(account.pw_name, account.pw_gid)):
                raise ValueError("unexpected fleet lane owner")
        except (KeyError, OSError, ValueError) as exc:
            raise StopWork("fleet lane Git owner unavailable") from exc
        return account.pw_uid, account.pw_gid, [fleet_gid]

    @staticmethod
    def lane_git_marker(path, uid):
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as handle:
            info = os.fstat(handle.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != uid or info.st_nlink != 1:
                raise ValueError("unexpected linked worktree marker")
            return handle.read(4097)

    def lane_git_binding(self, lane_path, uid):
        """Admit only reciprocal, owner-bound worktrees of the matching integration repo."""
        root = self.path(LANE_DEPS_ROOT)
        try:
            repo, lane = lane_path.relative_to(root).parts
            if not LANE_SELECTOR.fullmatch(f"{repo}/{lane}"):
                return False
            marker = lane_path / ".git"
            raw = self.lane_git_marker(marker, uid)
            prefix = b"gitdir: "
            if not raw.startswith(prefix) or not raw.endswith(b"\n") or len(raw) > 4096:
                return False
            worktree = Path(os.fsdecode(raw[len(prefix):-1]))
            common = self.path(f"/mnt/fleet-extra/Code/{repo}/.git")
            if (worktree.parent != common / "worktrees"
                    or not LANE_SELECTOR.fullmatch(f"{repo}/{worktree.name}")):
                return False
            if lane_path.resolve(strict=True) != lane_path or worktree.resolve(strict=True) != worktree:
                return False
            for directory in (lane_path, worktree):
                info = directory.lstat()
                if not stat.S_ISDIR(info.st_mode) or info.st_uid != uid:
                    return False
            common_info = common.lstat()
            if not stat.S_ISDIR(common_info.st_mode) or common_info.st_uid not in (0, uid):
                return False
            return (self.lane_git_marker(worktree / "gitdir", uid) == os.fsencode(marker) + b"\n"
                    and self.lane_git_marker(worktree / "commondir", uid) == b"../..\n")
        except (OSError, ValueError, RuntimeError):
            return False

    def lane_git_probe(self, lane_path, target_path, *args):
        try:
            relative = str(Path(target_path).relative_to(lane_path))
        except ValueError:
            return 128, ""
        identity = self.lane_git_identity()
        if not self.lane_git_binding(lane_path, identity[0]):
            return 128, ""
        # check-ignore rejects Git's literal pathspec magic, even when set
        # through the environment.  It takes filenames.  Prefix relative
        # paths so a leading colon cannot be parsed as pathspec magic.
        options = ["--literal-pathspecs"] if args[0] == "ls-files" else []
        return self.runner(["/usr/bin/git", "-c", "core.fsmonitor=false", "-C", str(lane_path),
                            *options, *args, "--", "./" + relative], identity=identity)

    def has_tracked_files(self, lane_path, target_path):
        """Return True (fail closed) if git tracks any file under target_path or if git fails."""
        try:
            code, out = self.lane_git_probe(lane_path, target_path, "ls-files", "-z")
        except StopWork as exc:
            if str(exc) == "subprocess output limit":
                return True
            raise
        return code != 0 or bool(out)

    def is_git_ignored(self, lane_path, target_path):
        """Return True only when git check-ignore confirms target_path is ignored."""
        try:
            code, _ = self.lane_git_probe(lane_path, target_path, "check-ignore", "-q")
        except StopWork:
            return False
        return code == 0

    def lane_tree_blocked_by_git(self, lane_path, target_path):
        """A familiar directory name alone does not establish that it is disposable."""
        target = Path(target_path)
        return self.has_tracked_files(lane_path, target) or not self.is_git_ignored(lane_path, target)

    @staticmethod
    def lane_dep_shard(selector, cycle):
        # A new assignment each cycle avoids permanently colliding large lanes.
        return hashlib.sha256(os.fsencode(f"{cycle}/{selector}")).digest()[0] % LANE_DEPS_SHARDS

    def process_in_lane(self, lane_path):
        """True when the last process inventory saw a working directory in this lane."""
        lane_real = str(self.resolved(lane_path))
        return any(cwd == lane_real or cwd.startswith(lane_real + "/") for cwd in self.process_cwds)

    @staticmethod
    def lane_head_time(worktree):
        """When this worktree's HEAD last moved, 0 when nothing recorded it.  An
        unreadable reflog raises."""
        newest = 0
        try:
            info = (worktree / "HEAD").lstat()
            newest = max(info.st_mtime, info.st_ctime)
        except FileNotFoundError:
            pass
        try:
            with os.fdopen(os.open(worktree / "logs/HEAD", os.O_RDONLY | os.O_NOFOLLOW), "rb") as log:
                log.seek(max(0, os.fstat(log.fileno()).st_size - 8192))
                entries = log.read().splitlines()
        except FileNotFoundError:
            entries = []
        if entries:
            moved = REFLOG_TIME.search(entries[-1])
            if moved is None:
                raise ValueError("unreadable reflog")
            newest = max(newest, int(moved.group(1)))
        return newest

    def lane_idle_floor(self, lane_path, age=LANE_DEPS_AGE, idle=LANE_IDLE_AGE):
        """The age this lane's folders must reach, or None while the lane is in
        use.  It is idle only when nothing shows work for `idle` seconds:  no
        process sits inside it, its HEAD has not moved and no uncommitted file
        changed.  An idle lane with uncommitted edits to tracked files keeps
        LANE_DEPS_AGE even when `age` is the shorter pressure floor.  The index
        is not read, because any seat's `git status` rewrites it (HH-249).  The
        reflog is read by its last entry, not its mtime:  Git's own expiry
        rewrites the file in every lane at once.  A fact that cannot be read
        means the lane is in use."""
        fresh = lambda s: self.clock() - max(s.st_mtime, s.st_ctime) < idle
        if self.process_in_lane(lane_path):
            return None
        try:
            identity = self.lane_git_identity()
            if not self.lane_git_binding(lane_path, identity[0]):
                return None
            worktree = Path(os.fsdecode(self.lane_git_marker(lane_path / ".git", identity[0])[len(b"gitdir: "):-1]))
            if self.clock() - self.lane_head_time(worktree) < idle:
                return None
            code, out = self.runner(["/usr/bin/git", "-c", "core.fsmonitor=false", "-C", str(lane_path),
                                     "status", "--porcelain", "--no-renames", "-z", "--untracked-files=all"],
                                    identity=identity)
            if code != 0:
                return None
            for record in filter(None, out.split("\0")):
                if not record.startswith("??"):
                    age = max(age, LANE_DEPS_AGE)
                try:
                    if fresh((lane_path / record[3:]).lstat()):
                        return None
                except FileNotFoundError:
                    continue
        except StopWork as exc:
            if str(exc) in ("subprocess output limit", "subprocess timeout"):
                return None
            raise
        except (OSError, ValueError):
            return None
        return age

    def lane_deps_lanes(self, root, intended, active, lane_scope=None, partition=None, rotation=None):
        """Selectors and paths of the linked worktrees this scope covers, in visiting order."""
        lanes = []
        try:
            repos = sorted(os.scandir(root), key=lambda e: e.name)
        except OSError:
            return lanes
        for repo_entry in repos:
            self.check()
            if repo_entry.name.startswith((".", "_")) or repo_entry.is_symlink() or not repo_entry.is_dir(follow_symlinks=False):
                continue
            if lane_scope is not None and repo_entry.name != lane_scope.split("/", 1)[0]:
                continue
            try:
                entries = sorted(os.scandir(repo_entry.path), key=lambda e: e.name)
            except OSError:
                continue
            for lane_entry in entries:
                self.check()
                if lane_entry.is_symlink() or not lane_entry.is_dir(follow_symlinks=False):
                    continue
                selector = f"{repo_entry.name}/{lane_entry.name}"
                if lane_scope is not None and selector != lane_scope:
                    continue
                if partition is not None and self.lane_dep_shard(selector, partition[0]) != partition[1]:
                    continue
                lane_path = Path(lane_entry.path)
                try:
                    # Only linked worktrees (regular .git file), never primary clones.
                    if not stat.S_ISREG((lane_path / ".git").lstat().st_mode):
                        continue
                    ls = lane_entry.stat(follow_symlinks=False)
                except OSError:
                    continue
                if ls.st_dev != intended:
                    self.record_mismatch("fleet-lane-deps", "/" + str(lane_path.relative_to(self.root)),
                                         intended, ls.st_dev, lane_path)
                    continue
                if self.protected(lane_path) or (ls.st_dev, ls.st_ino) in active:
                    continue
                lanes.append((selector, lane_path))
        if rotation is not None:
            cycle, first = rotation
            lanes.sort(key=lambda lane: ((self.lane_dep_shard(lane[0], cycle) - first) % LANE_DEPS_SHARDS, lane[0]))
        return lanes

    def lane_deps_in_lane(self, lane_path, active, intended, age, budget):
        """This lane's idle regenerable trees as (path, stat, bytes), or None when
        its walk was cut short:  half a lane is not evidence about that lane.
        The lane's own state is read once, before its first folder is walked:
        a lane in use offers nothing, and uncommitted edits raise the floor for
        every folder in it."""
        found = []
        judged = False
        stack = [(lane_path, 0)]
        while stack:
            self.check()
            cur, depth = stack.pop()
            try:
                entries = sorted(os.scandir(cur), key=lambda e: e.name)
            except OSError:
                continue
            for entry in entries:
                self.check()
                if entry.name == ".git" or entry.is_symlink() or not entry.is_dir(follow_symlinks=False):
                    continue
                budget["visited"] += 1
                if budget["visited"] > LANE_DEPS_WALK_LIMIT or self.monotonic() >= budget["until"]:
                    budget["truncated"] = True
                    return None
                is_cargo = (entry.name == "target" and (cur / "Cargo.toml").is_file() and not (cur / "Cargo.toml").is_symlink())
                if entry.name in LANE_DEPS_NAMES or is_cargo:
                    try:
                        ds = entry.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    if ds.st_dev != intended:
                        self.record_mismatch("fleet-lane-deps", "/" + str(Path(entry.path).relative_to(self.root)),
                                             intended, ds.st_dev, Path(entry.path))
                        continue
                    if self.protected(Path(entry.path).parent) or (ds.st_dev, ds.st_ino) in active:
                        continue
                    if self.clock() - max(ds.st_mtime, ds.st_ctime) < age:
                        continue
                    if not judged:
                        judged = True
                        floor = self.lane_idle_floor(lane_path, age)
                        if floor is None:
                            return []
                        age = floor
                        if self.clock() - max(ds.st_mtime, ds.st_ctime) < age:
                            continue
                    if self.lane_tree_blocked_by_git(lane_path, entry.path):
                        continue
                    size = self.lane_dep_tree_idle_bytes(entry.path, age, active, intended, budget=budget)
                    if budget["truncated"]:
                        return None
                    if size is not None:
                        found.append((entry.path, ds, size))
                elif depth < 2 and entry.name not in LANE_DEPS_SKIP_OUTER_DIRS:
                    stack.append((Path(entry.path), depth + 1))
        return found

    def lane_deps_candidates(self, lane_scope=None, partition=None, rotation=None, age=LANE_DEPS_AGE, share=1.0):
        """Find idle regenerable dependency/build dirs inside linked worktrees.
        Every lane is judged alone, under its own LANE_DEPS_WALK_LIMIT, so a
        lane that is too large or not reached in time is counted as deferred
        and the lanes already checked keep their result (HH-295).  `share` is
        the part of the remaining work budget the inventory may use."""
        self.lane_dep_tree_sizes = {}
        self.lane_deps_truncated = False
        self.lane_deps_checked = self.lane_deps_deferred = 0
        root = self.path(LANE_DEPS_ROOT)
        if lane_scope is not None and not self.lane_git_binding(root / lane_scope, self.lane_git_identity()[0]):
            raise ValueError("selected lane is not an owner-bound linked worktree")
        if not root.exists() or root.is_symlink() or self.protected(root):
            return []
        intended = self.intended_device(LANE_DEPS_ROOT)
        real = self.device_of(root)
        if real is None:
            self.record_mismatch("fleet-lane-deps", LANE_DEPS_ROOT, intended, real, root)
            return []
        if real != intended:
            self.record_mismatch("fleet-lane-deps", LANE_DEPS_ROOT, intended, real, root)
            intended = real
        active = self.active_files()
        now = self.monotonic()
        stop = now + max(0.0, self.deadline - now - LANE_DEPS_TREE_RESERVE) * share
        candidates = []
        for _selector, lane_path in self.lane_deps_lanes(root, intended, active, lane_scope, partition, rotation):
            self.check()
            found = None
            if self.monotonic() < stop:
                found = self.lane_deps_in_lane(lane_path, active, intended, age,
                                               {"visited": 0, "truncated": False, "until": stop})
            if found is None:
                self.lane_deps_deferred += 1
                continue
            self.lane_deps_checked += 1
            for path, info, size in found:
                candidates.append((path, info))
                self.lane_dep_tree_sizes[path] = size
        # Nothing at all was completed, so there is no inventory to report.
        self.lane_deps_truncated = self.lane_deps_deferred > 0 and self.lane_deps_checked == 0
        candidates.sort(key=lambda item: item[0])
        return candidates

    @staticmethod
    def lane_root_for(target_path):
        """Nearest ancestor holding a regular .git file (linked worktree root), or None."""
        for ancestor in target_path.parents:
            git_marker = ancestor / ".git"
            try:
                if stat.S_ISREG(git_marker.lstat().st_mode):
                    return ancestor
            except OSError:
                continue
        return None

    def remove_lane_deps(self, candidates, progress=None, age=LANE_DEPS_AGE):
        """Remove verified idle lane dependency/build trees bottom-up via O_NOFOLLOW
        fds, largest first.  Trees there is no time left to finish are counted in
        lane_deps_unstarted and wait, untouched, for the next run.  Trees a check
        here kept, after the inventory had offered them, are lane_deps_kept."""
        removed = begun = 0
        self.lane_deps_unstarted = self.lane_deps_kept = 0
        floors = {}
        sizes = getattr(self, "lane_dep_tree_sizes", {})
        for full_path, before in sorted(candidates, key=lambda item: (-sizes.get(item[0], 0), item[0])):
            self.check()
            if self.deadline - self.monotonic() < LANE_DEPS_TREE_RESERVE:
                self.lane_deps_unstarted += 1
                continue
            # Read again for every tree:  a large one takes long enough for a
            # seat to come back to the next lane.
            active = self.active_files()
            tree = Path(full_path)
            if self.protected(tree.parent):
                raise ValueError("directory became protected")
            lane_root = self.lane_root_for(tree)
            if lane_root is None:
                continue
            # Read once a lane.  This only saves walking a lane already known to
            # be in use;  the check that counts is the one after the walk.
            if lane_root not in floors:
                floors[lane_root] = self.lane_idle_floor(lane_root, age)
            floor = floors[lane_root]
            if floor is None or self.lane_tree_blocked_by_git(lane_root, tree):
                continue
            try:
                after = tree.lstat()
            except FileNotFoundError:
                continue
            if (before.st_dev, before.st_ino, before.st_mtime_ns, before.st_ctime_ns) != (
                    after.st_dev, after.st_ino, after.st_mtime_ns, after.st_ctime_ns):
                continue
            if ((after.st_dev, after.st_ino) in active
                    or self.clock() - max(after.st_mtime, after.st_ctime) < floor):
                continue
            entries = []
            failed = False
            visited = 0
            stack = [str(tree)]
            while stack and not failed:
                self.check()
                current = stack.pop()
                try:
                    with os.scandir(current) as listing:
                        found = list(listing)
                except OSError:
                    failed = True
                    break
                for entry in found:
                    self.check()
                    visited += 1
                    if visited > LANE_DEPS_WALK_LIMIT:
                        failed = True
                        break
                    if entry.name == ".git" or entry.name.casefold() == ".janitor-keep":
                        failed = True
                        break
                    try:
                        s = entry.stat(follow_symlinks=False)
                    except FileNotFoundError:
                        failed = True
                        break
                    if s.st_dev != before.st_dev or (s.st_dev, s.st_ino) in active:
                        failed = True
                        break
                    if self.clock() - max(s.st_mtime, s.st_ctime) < floor:
                        failed = True
                        break
                    if stat.S_ISLNK(s.st_mode):
                        entries.append((entry.path, s, False, True))
                    elif stat.S_ISDIR(s.st_mode):
                        stack.append(entry.path)
                        entries.append((entry.path, s, True, False))
                    elif stat.S_ISREG(s.st_mode):
                        entries.append((entry.path, s, False, False))
                    else:
                        failed = True
                        break
            if failed:
                continue
            if self.protected(tree.parent):
                raise ValueError("directory became protected")
            # The walk can take many seconds, long enough for a seat to come back.
            # Every gate is read again before the first unlink, the processes last,
            # and for every tree:  a lane can be taken up between two of its own.
            lane_root = self.lane_root_for(tree)
            if lane_root is None:
                continue
            floors[lane_root] = self.lane_idle_floor(lane_root, age)
            if (floors[lane_root] is None or floors[lane_root] > floor
                    or self.lane_tree_blocked_by_git(lane_root, tree)):
                continue
            active = self.active_files()
            if (self.process_in_lane(lane_root) or (before.st_dev, before.st_ino) in active
                    or any((s.st_dev, s.st_ino) in active for _path, s, _is_dir, _is_link in entries)):
                continue
            # Its real size is known now, so a large tree waits whole for a run
            # with room for it instead of being left half removed.
            if self.deadline - self.monotonic() < max(LANE_DEPS_TREE_RESERVE, len(entries) / LANE_DEPS_TREE_RATE):
                self.lane_deps_unstarted += 1
                continue
            begun += 1
            entries_removed = 0
            # Unlinking one name of a hard-linked file moves the ctime every other
            # name reports.  esbuild links its binary twice inside node_modules, and
            # reading that as a change left the second name and its folders behind.
            # The exact ctime our own unlink left is read through a descriptor held
            # across it, so any later change to the file still keeps the other names.
            own_ctime = {}
            for path, s, _is_dir, is_link in sorted((e for e in entries if not e[2]), key=lambda e: e[0], reverse=True):
                self.check()
                parent = Path(path).parent
                try:
                    fd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
                except OSError:
                    continue
                pinned = None
                try:
                    now = os.stat(Path(path).name, dir_fd=fd, follow_symlinks=False)
                    inode = (now.st_dev, now.st_ino)
                    if (*inode, now.st_size, now.st_mtime_ns, now.st_ctime_ns) != (
                            s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, own_ctime.get(inode, s.st_ctime_ns)):
                        continue
                    if (now.st_dev, now.st_ino) in active:
                        continue
                    if not is_link and not stat.S_ISREG(now.st_mode):
                        continue
                    if is_link and not stat.S_ISLNK(now.st_mode):
                        continue
                    if now.st_nlink > 1:
                        try:
                            pinned = os.open(Path(path).name, PIN_FLAGS, dir_fd=fd)
                        except OSError:
                            continue
                        held = os.fstat(pinned)
                        if (held.st_dev, held.st_ino, held.st_ctime_ns) != (*inode, now.st_ctime_ns):
                            continue
                    os.unlink(Path(path).name, dir_fd=fd)
                    if pinned is not None:
                        left = os.fstat(pinned)
                        if (left.st_size, left.st_mtime_ns, left.st_nlink) == (
                                now.st_size, now.st_mtime_ns, now.st_nlink - 1):
                            own_ctime[inode] = left.st_ctime_ns
                    entries_removed += 1
                    self.lane_deps_touched = True
                    if not is_link and now.st_nlink == 1:
                        self.credit_removed_bytes(now.st_dev, now.st_size)
                finally:
                    if pinned is not None:
                        os.close(pinned)
                    os.close(fd)
            for path, _s, _is_dir, _is_link in sorted((e for e in entries if e[2]), key=lambda e: e[0], reverse=True):
                self.check()
                parent = Path(path).parent
                try:
                    fd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
                except OSError:
                    continue
                try:
                    try:
                        os.rmdir(Path(path).name, dir_fd=fd)
                        entries_removed += 1
                        self.lane_deps_touched = True
                    except OSError:
                        pass
                finally:
                    os.close(fd)
            try:
                fd = os.open(tree.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            except OSError:
                if entries_removed:
                    self.lane_deps_partial = True
                continue
            try:
                try:
                    os.rmdir(tree.name, dir_fd=fd)
                    removed += 1
                    if progress is not None:
                        progress(removed)
                except OSError:
                    if entries_removed:
                        self.lane_deps_partial = True
            finally:
                os.close(fd)
        self.lane_deps_kept = len(candidates) - begun - self.lane_deps_unstarted
        return removed

    def lane_retire_days(self):
        """The idle floor in days:  LANE_RETIRE_DAYS, or the operator's override.
        None when the override exists but cannot be trusted, which turns the
        strategy off instead of guessing what the operator meant."""
        path = self.path(LANE_RETIRE_CONFIG)
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            return LANE_RETIRE_DAYS
        except OSError:
            return None
        try:
            with os.fdopen(fd, "rb") as handle:
                info = os.fstat(handle.fileno())
                folder = path.parent.lstat()
                if (not stat.S_ISREG(info.st_mode) or not stat.S_ISDIR(folder.st_mode)
                        or any(i.st_uid != os.geteuid() or i.st_mode & 0o022 for i in (info, folder))):
                    return None
                value = json.loads(handle.read(4097))
        except (OSError, ValueError):
            return None
        if not isinstance(value, dict) or set(value) != {"min_idle_days"}:
            return None
        days = value["min_idle_days"]
        return days if type(days) is int and 1 <= days <= 90 else None

    def lane_retire_tick(self):
        """Stop at the strategy's own share of the budget, not only at the run's."""
        self.check()
        if self.monotonic() >= self.lane_retire_until:
            raise LaneHeld("deferred")

    def lane_retire_processes(self):
        """What running processes hold:  open and mapped inodes, and every path
        or argument they name (command line, executable, descriptors, mappings,
        mounts).  The text never leaves this process.  A process that ends while
        it is read is gone;  any other failure raises."""
        held = set(self.active_files())
        names, namespaces, count = set(), set(), 0
        gone = (FileNotFoundError, ProcessLookupError)
        with os.scandir(self.path("/proc")) as processes:
            for process in processes:
                self.lane_retire_tick()
                if not process.name.isdecimal():
                    continue
                base = Path(process.path)
                try:
                    names.add((base / "cmdline").read_bytes().replace(b"\0", b"\n"))
                    try:
                        names.add(os.fsencode(os.readlink(base / "exe")))
                    except gone:
                        pass  # A kernel thread has no executable.
                    for fd in os.scandir(base / "fd"):
                        count += 1
                        if count > 50000:
                            raise StopWork("file descriptor inventory limit")
                        try:
                            names.add(os.fsencode(os.readlink(fd.path)))
                        except gone:
                            pass
                    for line in (base / "maps").read_bytes().splitlines():
                        fields = line.split(None, 5)
                        if len(fields) < 5 or fields[4] == b"0":
                            continue
                        major, minor = fields[3].split(b":")
                        held.add((os.makedev(int(major, 16), int(minor, 16)), int(fields[4])))
                        if len(fields) == 6:
                            names.add(fields[5])
                    namespace = os.readlink(base / "ns/mnt")
                    if namespace not in namespaces:
                        names.add((base / "mountinfo").read_bytes())
                        namespaces.add(namespace)
                except gone:
                    continue
        return held, b"\n".join(names)

    def lane_retire_references(self):
        """Text of every unit, cron file and installed script, with the targets of
        their links.  None when any of it could not be read in full."""
        texts, count = [], 0
        for absolute in LANE_RETIRE_REFERENCE_ROOTS:
            stack = [self.path(absolute)]
            while stack:
                self.lane_retire_tick()
                path = stack.pop()
                count += 1
                if count > 20000:
                    return None
                try:
                    if path.is_symlink():
                        texts += [os.fsencode(os.readlink(path)), os.fsencode(self.resolved(path))]
                    elif path.is_dir():
                        stack.extend(path.iterdir())
                        continue
                    if not stat.S_ISREG(path.stat().st_mode):
                        continue
                    with open(path, "rb") as handle:
                        head = handle.read(4)
                        if head == b"\x7fELF":
                            continue  # A compiled program is not a script that names a lane.
                        data = head + handle.read(LANE_RETIRE_REFERENCE_BYTES)
                    if len(data) > LANE_RETIRE_REFERENCE_BYTES:
                        return None
                    texts.append(data)
                except FileNotFoundError:
                    continue
                except OSError:
                    return None
        return b"\n".join(texts)

    def lane_retire_links(self):
        """Lanes that another lane links into, or None when the look was
        incomplete.  Reads three levels of each lane, and the packages directly
        inside each node_modules it meets there."""
        root = self.path(LANE_DEPS_ROOT)
        # Both spellings, because a link may be written through another link.
        prefixes = {str(root) + "/", str(self.resolved(root)) + "/"}
        selector = lambda path: next(("/".join(path[len(p):].split("/")[:2]) for p in prefixes if path.startswith(p)), None)
        linked, visited = set(), 0
        try:
            stack = [(repo.path, -1, False) for repo in os.scandir(root) if repo.is_dir(follow_symlinks=False)]
        except OSError:
            return None
        while stack:
            self.lane_retire_tick()
            current, depth, packages = stack.pop()
            try:
                entries = list(os.scandir(current))
            except (FileNotFoundError, NotADirectoryError):
                continue
            except OSError:
                return None
            for entry in entries:
                self.lane_retire_tick()
                visited += 1
                if visited > LANE_RETIRE_LINK_LIMIT:
                    return None
                try:
                    if entry.is_symlink():
                        first = os.path.normpath(os.path.join(current, os.readlink(entry.path)))
                        for target in (first, str(self.resolved(entry.path))):
                            lane = selector(target)
                            if lane is not None and lane != selector(entry.path):
                                linked.add(lane)
                    elif entry.name != ".git" and entry.is_dir(follow_symlinks=False):
                        if packages:
                            if entry.name.startswith("@"):
                                stack.append((entry.path, depth + 1, True))
                        elif depth < 3 or entry.name == "node_modules":
                            stack.append((entry.path, depth + 1, entry.name == "node_modules"))
                except FileNotFoundError:
                    continue
                except (OSError, RuntimeError):
                    return None
        return linked

    @staticmethod
    def lane_named_in(text, *names):
        """True when any "Repo/lane" name stands alone in the text, under any
        spelling of the folders above it."""
        return any(name in text and re.search(rb"(?<![A-Za-z0-9_-])" + re.escape(name) + rb"(?![A-Za-z0-9_-])", text)
                   for name in map(os.fsencode, names))

    def lane_retire_git(self, lane_path, *args, codes=(0,)):
        """Read-only Git as the lane's owner;  any other exit code raises."""
        identity = self.lane_git_identity()
        if not self.lane_git_binding(lane_path, identity[0]):
            raise LaneHeld("invalid-registration")
        self.lane_retire_tick()
        code, out = self.runner(["/usr/bin/git", "--no-replace-objects", "-c", "core.fsmonitor=false",
                                 "-C", str(lane_path), *args], identity=identity)
        if code not in codes:
            raise ValueError("git refused a read")
        return out

    def lane_retire_quick(self, lane_path, seconds, processes):
        """The checks that start no command and walk nothing.  Returns the
        worktree's own folder in the store."""
        uid = self.lane_git_identity()[0]
        if not self.lane_git_binding(lane_path, uid):
            raise LaneHeld("invalid-registration")
        worktree = Path(os.fsdecode(self.lane_git_marker(lane_path / ".git", uid)[len(b"gitdir: "):-1]))
        if self.protected(lane_path):
            raise LaneHeld("keep-marker")
        admin = {entry.name for entry in os.scandir(worktree)}
        if "locked" in admin:
            raise LaneHeld("locked")
        if admin.intersection(LANE_RETIRE_OPERATIONS) or any(name.endswith(".lock") for name in admin):
            raise LaneHeld("operation-in-progress")
        # Refs kept only for this worktree are deleted with it.
        def unreadable(error):
            if not isinstance(error, FileNotFoundError):  # No refs folder is the normal case.
                raise LaneHeld("unreadable")

        if any(files for _path, _dirs, files in os.walk(worktree / "refs", onerror=unreadable)):
            raise LaneHeld("private-refs")
        if "modules" in admin or os.path.lexists(lane_path / ".gitmodules"):
            raise LaneHeld("submodule")
        if "HEAD" not in admin:
            raise LaneHeld("unreadable")
        self.lane_retire_process_check(lane_path, worktree, processes)
        if self.clock() - self.lane_head_time(worktree) < seconds:
            raise LaneHeld("recently-active")
        return worktree

    def lane_retire_process_check(self, lane_path, worktree, processes, inodes=frozenset()):
        repo = lane_path.parent.name
        if (self.process_in_lane(lane_path) or self.process_in_lane(worktree)
                or not inodes.isdisjoint(processes[0])
                or self.lane_named_in(processes[1], f"{repo}/{lane_path.name}", f"{repo}/.git/worktrees/{worktree.name}")):
            raise LaneHeld("in-use")

    def lane_retire_walk(self, lane_path, seconds):
        """Every entry in the lane, ignored ones too:  all old, all on this disk,
        all removable by the owner, and no repository or keep marker inside."""
        uid = self.lane_git_identity()[0]
        top = lane_path.lstat()
        inodes, total, newest, visited = {(top.st_dev, top.st_ino)}, 0, 0, 0
        stack = [(str(lane_path), top)]
        while stack:
            current, info = stack.pop()
            # Git removes the lane as its owner.  A folder it could not empty
            # would leave half a lane, so that lane is never started.
            if info.st_uid != uid or info.st_mode & 0o700 != 0o700 or info.st_mode & stat.S_ISVTX:
                raise LaneHeld("not-removable")
            newest = max(newest, info.st_mtime, info.st_ctime)
            if self.clock() - newest < seconds:
                raise LaneHeld("recently-active")
            for entry in list(os.scandir(current)):
                self.lane_retire_tick()
                visited += 1
                if visited > LANE_RETIRE_WALK_LIMIT:
                    raise LaneHeld("too-large")
                if entry.name.casefold() == ".janitor-keep":
                    raise LaneHeld("keep-marker")
                if entry.name == ".git" and current != str(lane_path):
                    raise LaneHeld("nested-repository")
                s = entry.stat(follow_symlinks=False)
                if s.st_dev != top.st_dev:
                    raise LaneHeld("unusual-entry")
                inodes.add((s.st_dev, s.st_ino))
                newest = max(newest, s.st_mtime, s.st_ctime)
                if self.clock() - newest < seconds:
                    raise LaneHeld("recently-active")
                if stat.S_ISDIR(s.st_mode):
                    stack.append((entry.path, s))
                elif stat.S_ISREG(s.st_mode):
                    if s.st_nlink == 1:
                        total += int(s.st_size)
                elif not stat.S_ISLNK(s.st_mode):
                    raise LaneHeld("unusual-entry")
        return {"entries": visited, "bytes": total, "newest": newest, "inodes": inodes}

    def lane_retire_regenerable(self, lane_path, entry, tracked=frozenset()):
        """True when an ignored path is, or lies inside, something a tool rebuilds.
        A folder in `tracked` holds committed files, so it is source whatever its
        name is, and an ignored file beside them (build/local.env) is nobody's cache."""
        parts = Path(entry).parts
        if not parts or ".." in parts or entry.startswith("/"):
            return False
        for i, name in enumerate(parts):
            here = lane_path.joinpath(*parts[:i + 1])
            cargo = here.parent / "Cargo.toml"
            if ("/".join(parts[:i + 1]) not in tracked
                    and (name in LANE_RETIRE_CACHE_NAMES
                         or (name == "target" and cargo.is_file() and not cargo.is_symlink()))):
                # A plain file with a cache folder's name is not that folder.
                if not stat.S_ISREG(here.lstat().st_mode):
                    return True
        return not entry.endswith("/") and (parts[-1] == ".DS_Store" or parts[-1].endswith(LANE_RETIRE_CACHE_FILES))

    def lane_retire_clean(self, lane_path):
        """Nothing uncommitted, hidden or precious in the tree.  Returns the
        committed files a cleaner deleted from LANE_RETIRE_RESTORE_NAMES folders,
        which is the only difference allowed, and only while nothing else differs."""
        deleted = []
        for record in filter(None, self.lane_retire_git(lane_path, "status", "--porcelain", "--no-renames", "-z",
                                                        "--untracked-files=all", "--ignore-submodules=none").split("\0")):
            if not record.startswith(" D ") or LANE_RETIRE_RESTORE_NAMES.isdisjoint(Path(record[3:]).parts[:-1]):
                raise LaneHeld("uncommitted")
            deleted.append(record[3:])
        if len(deleted) > LANE_RETIRE_RESTORE_LIMIT:
            raise LaneHeld("uncommitted")
        tracked = set()
        for record in filter(None, self.lane_retire_git(lane_path, "ls-files", "-v", "-s", "-z").split("\0")):
            folder = os.path.dirname(record.split("\t", 1)[1])
            while folder and folder not in tracked:
                tracked.add(folder)
                folder = os.path.dirname(folder)
            if record[2:8] == "160000":
                raise LaneHeld("submodule")
            if not record.startswith("H "):  # Assume-unchanged or skip-worktree hides edits from status.
                raise LaneHeld("hidden-index-entry")
        for entry in filter(None, self.lane_retire_git(lane_path, "ls-files", "--others", "--ignored", "--exclude-standard",
                                                       "--directory", "-z").split("\0")):
            if not self.lane_retire_regenerable(lane_path, entry, tracked):
                raise LaneHeld("ignored-files")
        return deleted

    def lane_retire_head(self, lane_path):
        head = self.lane_retire_git(lane_path, "rev-parse", "--verify", "HEAD^{commit}").strip()
        if not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", head):
            raise ValueError("malformed head")
        return head

    def lane_retire_git_facts(self, lane_path, seconds):
        """Nothing uncommitted, hidden, half finished, unpushed or unreachable."""
        if self.lane_idle_floor(lane_path, seconds, idle=seconds) is None:
            raise LaneHeld("recently-active")
        deleted = self.lane_retire_clean(lane_path)
        for direction in ((), ("--push",)):
            urls = self.lane_retire_git(lane_path, "remote", "get-url", "--all", *direction, "origin",
                                        codes=(0, 2, 128)).splitlines()
            if not urls or not all(LANE_RETIRE_GITHUB.fullmatch(url) for url in urls):
                raise LaneHeld("not-on-github")
        head = self.lane_retire_head(lane_path)
        if self.lane_retire_git(lane_path, "rev-list", "--count", head, "--not", "--remotes=origin").strip() != "0":
            raise LaneHeld("unpushed")
        kept_by = self.lane_retire_git(lane_path, "for-each-ref", "--count=1", "--format=%(refname)",
                                       "--contains", head, "refs/heads").strip()
        if not kept_by.startswith("refs/heads/"):
            raise LaneHeld("no-local-branch")
        branch = self.lane_retire_git(lane_path, "symbolic-ref", "-q", "HEAD", codes=(0, 1)).strip()
        if branch and not branch.startswith("refs/heads/"):
            raise LaneHeld("no-local-branch")
        return {"deleted": deleted, "head": head, "branch": branch[len("refs/heads/"):] or None, "kept_by": kept_by[len("refs/heads/"):]}

    def lane_retire_reflog(self, lane_path, worktree):
        """Removing a worktree deletes its own HEAD log.  A commit left by a
        reset, amend or detached checkout may be named nowhere else, so every
        commit the log names must be on a branch, a remote ref or a tag."""
        fd = os.open(worktree / "logs" / "HEAD", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as handle:
            if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
                raise LaneHeld("unreadable")
            raw = handle.read(LANE_RETIRE_REFLOG_BYTES + 1)
        if not raw:
            return  # Git expired every entry:  the log names nothing that could be lost.
        if len(raw) > LANE_RETIRE_REFLOG_BYTES or not raw.endswith(b"\n"):
            raise LaneHeld("unreadable")
        named = set()
        for row in raw[:-1].split(b"\n"):
            fields = row.split(b" ", 2)
            if len(fields) != 3 or not all(re.fullmatch(rb"[0-9a-f]{40}|[0-9a-f]{64}", one) for one in fields[:2]):
                raise LaneHeld("unreadable")
            named.update(fields[:2])
        commits = sorted(one.decode("ascii") for one in named if one.strip(b"0"))
        if len(commits) > LANE_RETIRE_REFLOG_IDS:
            raise LaneHeld("reflog-only-work")
        if commits and self.lane_retire_git(lane_path, "rev-list", "--max-count=1", *commits,
                                            "--not", "--branches", "--remotes", "--tags").strip():
            raise LaneHeld("reflog-only-work")

    @contextlib.contextmanager
    def lane_unknown_holds(self):
        """Inside this block a fact that cannot be read is a reason to keep the lane."""
        try:
            yield
        except StopWork as exc:
            if str(exc) in ("subprocess output limit", "subprocess timeout"):
                raise LaneHeld("unreadable") from exc
            raise
        except (OSError, ValueError, RuntimeError) as exc:
            raise LaneHeld("unreadable") from exc

    def lane_retire_judge(self, lane_path, seconds, processes, references, links):
        """Every retirement rule, cheapest first.  Raises LaneHeld with the reason
        the lane stays.  Writes nothing."""
        with self.lane_unknown_holds():
            self.lane_retire_tick()
            worktree = self.lane_retire_quick(lane_path, seconds, processes)
            if references is None or links is None:
                raise LaneHeld("references-unknown")
            selector = f"{lane_path.parent.name}/{lane_path.name}"
            if selector in links or self.lane_named_in(references, selector):
                raise LaneHeld("referenced")
            walk = self.lane_retire_walk(lane_path, seconds)
            self.lane_retire_process_check(lane_path, worktree, processes, walk["inodes"])
            facts = self.lane_retire_git_facts(lane_path, seconds)
            self.lane_retire_reflog(lane_path, worktree)
            newest = max(walk["newest"], self.lane_head_time(worktree))
            return {**facts, **walk, "worktree": worktree, "idle_days": int((self.clock() - newest) // 86400)}

    def lane_retire_restore(self, lane_path, selector, facts, identity):
        """Put back exactly the committed files a cleaner deleted, then look again:
        Git must now see a clean lane on the same commit, with nobody in it."""
        with self.lane_unknown_holds():
            if any(os.path.lexists(lane_path / name) for name in facts["deleted"]):
                raise LaneHeld("changed")
        code, _ = self.mutation(
            ["/usr/bin/git", "--literal-pathspecs", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
             "-C", str(lane_path), "restore", "--worktree", "--", *facts["deleted"]],
            "fleet-lane-retire", selector, run_as=identity, timeout=max(20, self.deadline - self.monotonic()),
            # Git ended by itself and holds no lock:  at worst some committed files are back.
            settled=lambda code: code > 0 and not os.path.lexists(facts["worktree"] / "index.lock"))
        if code:
            raise LaneHeld("unreadable")
        with self.lane_unknown_holds():
            if self.lane_retire_clean(lane_path) or self.lane_retire_head(lane_path) != facts["head"]:
                raise LaneHeld("changed")
            self.lane_retire_process_check(lane_path, facts["worktree"], self.lane_retire_processes(), facts["inodes"])

    def lane_retire_candidates(self, seconds, until):
        """Lanes that pass every rule, as (path, stat).  Every lane gets the quick
        checks;  those left are judged in full in an order that changes each
        slot, so one not reached in time is not always the same one."""
        self.lane_retire_sizes, self.lane_retire_entries, self.lane_retire_held = {}, {}, {}
        self.lane_retire_checked = self.lane_retire_deferred = 0
        root = self.path(LANE_DEPS_ROOT)
        if not root.exists() or root.is_symlink() or self.protected(root):
            return []
        intended, real = self.intended_device(LANE_DEPS_ROOT), self.device_of(root)
        if real != intended:
            self.record_mismatch("fleet-lane-retire", LANE_DEPS_ROOT, intended, real, root)
        if real is None:
            return []
        self.lane_retire_until = until
        waiting = []

        def hold(reason):
            if reason == "deferred":
                self.lane_retire_deferred += 1
            else:
                self.lane_retire_checked += 1
                self.lane_retire_held[reason] = self.lane_retire_held.get(reason, 0) + 1

        try:
            processes = self.lane_retire_processes()
        except LaneHeld:
            processes = None  # Out of time:  every lane below is counted as deferred.
        for repo in sorted(os.scandir(root), key=lambda e: e.name):
            if repo.name.startswith((".", "_")) or not repo.is_dir(follow_symlinks=False):
                continue
            for lane in sorted(os.scandir(repo.path), key=lambda e: e.name):
                self.check()
                try:
                    # Only linked worktrees (regular .git file), never primary clones.
                    if (not lane.is_dir(follow_symlinks=False)
                            or not stat.S_ISREG((Path(lane.path) / ".git").lstat().st_mode)):
                        continue
                except OSError:
                    continue
                try:
                    if processes is None:
                        raise LaneHeld("deferred")
                    self.lane_retire_tick()
                    info = lane.stat(follow_symlinks=False)
                    if info.st_dev != real:
                        raise LaneHeld("unusual-entry")
                    self.lane_retire_quick(Path(lane.path), seconds, processes)
                    waiting.append((f"{repo.name}/{lane.name}", Path(lane.path), info))
                except LaneHeld as exc:
                    hold(str(exc))
                except (OSError, ValueError, RuntimeError):
                    hold("unreadable")
        slot = int(self.clock() // LANE_DEPS_SLOT)
        waiting.sort(key=lambda lane: hashlib.sha256(os.fsencode(f"{slot}/{lane[0]}")).digest())
        references = links = None
        try:
            if waiting:
                references, links = self.lane_retire_references(), self.lane_retire_links()
        except LaneHeld:
            pass  # Out of time:  the first tick of each judgement defers its lane.
        candidates = []
        for _selector, path, info in waiting:
            self.check()
            try:
                facts = self.lane_retire_judge(path, seconds, processes, references, links)
            except LaneHeld as exc:
                hold(str(exc))
                continue
            self.lane_retire_checked += 1
            candidates.append((str(path), info))
            self.lane_retire_sizes[str(path)] = facts["bytes"]
            self.lane_retire_entries[str(path)] = facts["entries"]
        return candidates

    def remove_lanes(self, candidates, seconds, until, progress=None):
        """Retire each lane with `git worktree remove`, never forced, after judging
        it again from fresh facts and writing down how to restore it.  Branches
        are never touched.  Lanes there is no time to finish wait whole."""
        removed = 0
        self.lane_retire_unstarted = self.lane_retire_kept = 0
        self.lane_retire_until = until
        for full_path, before in candidates:
            self.check()
            lane_path = Path(full_path)
            selector = f"{lane_path.parent.name}/{lane_path.name}"
            needed = lambda entries: LANE_RETIRE_RESERVE + entries / LANE_DEPS_TREE_RATE
            if until - self.monotonic() < needed(self.lane_retire_entries[full_path]):
                self.lane_retire_unstarted += 1
                continue
            try:
                facts = self.lane_retire_judge(lane_path, seconds, self.lane_retire_processes(),
                                               self.lane_retire_references(), self.lane_retire_links())
                after = lane_path.lstat()
                if (before.st_dev, before.st_ino) != (after.st_dev, after.st_ino):
                    raise LaneHeld("changed")
                # The judgement took time;  the processes are read once more, last.
                self.lane_retire_process_check(lane_path, facts["worktree"], self.lane_retire_processes(), facts["inodes"])
            except (LaneHeld, FileNotFoundError) as exc:
                if str(exc) == "deferred":
                    self.lane_retire_unstarted += 1
                else:
                    self.lane_retire_kept += 1
                continue
            if until - self.monotonic() < needed(facts["entries"]):
                self.lane_retire_unstarted += 1
                continue
            identity = self.lane_git_identity()
            store = facts["worktree"].parent.parent
            # No record, no removal:  append_audit raises and nothing is started.
            self.audit({"event": "lane-retire", "at": dt.datetime.now(dt.timezone.utc).isoformat(),
                        "path": full_path, "branch": facts["branch"], "kept_by_branch": facts["kept_by"],
                        "head": facts["head"], "git_common_dir": str(store), "bytes": facts["bytes"],
                        "idle_days": facts["idle_days"], "restored_files": len(facts["deleted"])})
            if facts["deleted"]:
                try:
                    self.lane_retire_restore(lane_path, selector, facts, identity)
                except LaneHeld:
                    self.lane_retire_kept += 1
                    continue
                if until - self.monotonic() < needed(facts["entries"]):
                    self.lane_retire_unstarted += 1
                    continue
            # Most integration repositories belong to root, and Git refuses to work
            # in another user's repository unless this command names it as safe.
            # Both folders are the ones the lane's own registration points at.
            code, _ = self.mutation(
                ["/usr/bin/git", "-c", f"safe.directory={store.parent}", "-c", f"safe.directory={store}",
                 "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-C", str(store.parent), "worktree", "remove", full_path],
                "fleet-lane-retire", selector, run_as=identity, timeout=max(20, self.deadline - self.monotonic()),
                # Git exits 128 when it refuses, before it deletes anything.  Once it
                # has begun it drops the registration whatever happens, so 128 with
                # both sides still in place is a lane left whole.
                settled=lambda code: code == 128 and self.lane_git_binding(lane_path, identity[0]))
            if code:
                self.lane_retire_kept += 1
                continue
            if os.path.lexists(lane_path) or os.path.lexists(facts["worktree"]):
                raise ValueError("lane remains after git reported its removal")
            removed += 1
            self.credit_removed_bytes(before.st_dev, facts["bytes"])
            if progress is not None:
                progress(removed)
        return removed

    @staticmethod
    def timestamp(value):
        if not isinstance(value, str):
            raise ValueError("missing timestamp")
        parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            raise ValueError("timestamp requires zone")
        return parsed.timestamp()

    def buildx_age_seconds(self, value):
        """Parse BuildKit LastUsedAt from either ISO-8601 timestamp or HumanDuration
        relative strings ("6 hours ago", "2 weeks ago", "Less than a second ago").
        Uses conservative lower bounds for months/years and fails closed on
        unrecognized strings."""
        if not isinstance(value, str):
            raise ValueError("missing timestamp")
        text = value.strip()
        try:
            return self.clock() - self.timestamp(text)
        except ValueError:
            pass
        if text in HUMAN_DURATION_EXACT:
            return HUMAN_DURATION_EXACT[text]
        m = HUMAN_DURATION_RE.fullmatch(text)
        if m:
            return int(m.group(1)) * HUMAN_DURATION_UNITS[m.group(2)]
        raise ValueError("unrecognized LastUsedAt timestamp")

    def verify_local_builder(self):
        code, out = self.runner(BUILD + ["inspect"])
        if code or len(out) > 65536:
            raise ValueError("local builder identity unavailable")
        lines = [line.strip() for line in out.splitlines()]
        drivers = [line.split(":", 1)[1].strip() for line in lines if line.startswith("Driver:")]
        endpoints = [line.split(":", 1)[1].strip() for line in lines if line.startswith("Endpoint:")]
        if drivers != ["docker"] or not endpoints or any(e not in ("default", "unix:///var/run/docker.sock") for e in endpoints):
            raise ValueError("default builder is not the local Docker driver")

    def docker_candidates(self, strategy):
        # Do not traverse Docker storage or any volume.  Respect parent keep markers.
        self.build_cache_sizes = {}
        if self.protected(self.path("/var/lib/docker")):
            return []
        if strategy == "docker-images":
            ids = self.image_ids()
            used = self.container_image_ids()
            records = {}
            for image in ids:
                self.check()
                records[image] = self.image_metadata(image)
            retained = self.retained_image_ids(records)
            parents = self.parent_image_ids(records)
            # Stashed for the removal-time revalidation in execute: the
            # set of images with dependent children is an inventory-time
            # fact, and revalidation must inspect only the candidate
            # itself (HH-242), so it is carried, not re-derived.
            self.image_parents = parents
            result = []
            self.image_sizes = {}
            for image in ids:
                self.check()
                eligible, size = self.image_eligible(image, records[image], used, retained, parents)
                if eligible:
                    result.append(image)
                    self.image_sizes[image] = size
            return result
        self.verify_local_builder()
        code, out = self.runner(BUILD + ["du", "--format=json"])
        if code:
            raise ValueError("age-qualified build cache inventory unavailable")
        result = []
        for i, line in enumerate(out.splitlines()):
            self.check()
            if i >= LIMIT:
                raise StopWork("build cache inventory limit")
            record = json.loads(line)
            if not isinstance(record, dict):
                raise ValueError("malformed build cache record")
            identity = record.get("ID")
            if not isinstance(identity, str) or not re.fullmatch(r"[a-z0-9]{10,80}", identity):
                raise ValueError("malformed cache identity")
            if (record.get("Reclaimable") is True and record.get("Mutable") is False
                    and record.get("Shared") is False and record.get("Type") == "regular"):
                try:
                    age_seconds = self.buildx_age_seconds(record.get("LastUsedAt"))
                except ValueError:
                    continue
                if age_seconds >= AGE:
                    result.append(identity)
                    parsed = size_text_bytes(record.get("Size"))
                    self.build_cache_sizes[identity] = parsed
        return result[:20]

    def candidate_bytes(self, strategy, candidates):
        """Exact reclaimable bytes for a strategy's candidates, or None when
        the inventory cannot state them.  File sizes come from the same
        directory listing; image sizes from one inspect of the exact
        identities; build-cache sizes are only reported when every candidate
        carried a parseable buildx Size."""
        if strategy in DIR_SPECS:
            known = getattr(self, "dir_tree_sizes", {})
            values = [known.get(identity) for identity, _ in candidates]
            if any(value is None for value in values):
                return None
            return sum(values)
        if strategy == "fleet-lane-retire":
            return sum(self.lane_retire_sizes[path] for path, _ in candidates)
        if strategy == "fleet-lane-deps":
            if getattr(self, "lane_deps_truncated", False):
                return None
            known = getattr(self, "lane_dep_tree_sizes", {})
            values = [known.get(identity) for identity, _ in candidates]
            if any(value is None for value in values):
                return None
            return sum(values)
        if strategy not in DOCKER_STRATEGIES:
            return sum(int(s.st_size) for _, s in candidates)
        if strategy == "docker-images":
            known = getattr(self, "image_sizes", {})
            values = [known.get(identity) for identity in candidates]
            if any(value is None for value in values):
                return None
            return sum(values)
        known = getattr(self, "build_cache_sizes", {})
        sizes = {}
        for identity in candidates:
            value = known.get(identity)
            if value is None:
                return None
            sizes[identity] = value
        return sum(sizes.values())

    def image_ids(self):
        """Every local image identity, tagged or dangling, bounded by LIMIT."""
        code, out = self.runner(DOCKER + ["image", "ls", "--no-trunc", "--quiet"])
        if code:
            raise ValueError("Docker image inventory unavailable")
        ids = list(dict.fromkeys(out.split()))
        if len(ids) > LIMIT:
            raise StopWork("image inventory limit")
        return ids

    def container_image_ids(self):
        """Image identities referenced by any container, running or stopped.

        An image a container still names is never reclaimable, however old
        or superseded it is: removing it would break that container's next
        start and any rollback that goes through it."""
        code, out = self.runner(DOCKER + ["ps", "-a", "--no-trunc", "--quiet"])
        if code:
            raise ValueError("Docker container inventory unavailable")
        ids = list(dict.fromkeys(out.split()))
        if len(ids) > LIMIT:
            raise StopWork("container inventory limit")
        for identity in ids:
            if not re.fullmatch(r"[a-f0-9]{64}", identity):
                raise ValueError("malformed container identity")
        if not ids:
            return set()
        code, out = self.runner(DOCKER + ["container", "inspect", "--format", "{{json .Image}}"] + ids)
        if code:
            raise ValueError("Docker container inventory unavailable")
        lines = out.splitlines()
        if len(lines) != len(ids):
            raise ValueError("malformed container inventory")
        used = set()
        for line in lines:
            value = json.loads(line)
            if not isinstance(value, str) or not re.fullmatch(r"sha256:[a-f0-9]{64}", value):
                raise ValueError("malformed container image identity")
            used.add(value)
        return used

    @staticmethod
    def image_tags(record):
        """Real repository tags of an inspected image; the ``<none>:<none>``
        placeholder Docker reports for untagged images is not a tag."""
        return [tag for tag in (record["tags"] or []) if tag != "<none>:<none>"]

    def retained_image_ids(self, records):
        """The newest KEEP_GENERATIONS tagged generations of each
        repository, by creation time (HH-242 eligibility clause (c)).

        The newest generation is normally the one a container runs, which
        the container-reference check already protects; the generation
        before it is the rollback target, so the retained window is two:
        both survive, and only older generations of the same repository
        are reclaimable."""
        generations = {}
        for identity, record in records.items():
            created = self.timestamp(record["created"])
            for tag in self.image_tags(record):
                repository = tag.rsplit(":", 1)[0] if ":" in tag else tag
                generations.setdefault(repository, []).append((created, identity))
        retained = set()
        for repository_generations in generations.values():
            repository_generations.sort(reverse=True)
            retained.update(identity for _, identity in repository_generations[:KEEP_GENERATIONS])
        return retained

    def image_metadata(self, identity):
        """Inspect only one exact image using one selected-field JSON object."""
        self.check()
        if not isinstance(identity, str) or not re.fullmatch(r"sha256:[a-f0-9]{64}", identity):
            raise ValueError("malformed image identity")
        code, data = self.runner(DOCKER + ["image", "inspect", "--format",
            '{"created":{{json .Created}},"tags":{{if index . "RepoTags"}}{{json (index . "RepoTags")}}{{else}}[]{{end}},"labels":{{with index . "Config"}}{{with index . "Labels"}}{{json .}}{{else}}{}{{end}}{{else}}{}{{end}},"size":{{json .Size}},"parent":{{if index . "Parent"}}{{json (index . "Parent")}}{{else}}null{{end}}}', identity])
        if code:
            raise ValueError("image changed during inventory")
        record = json.loads(data)
        if not isinstance(record, dict) or not {"created", "tags", "labels", "size"} <= set(record) <= {"created", "tags", "labels", "size", "parent"}:
            raise ValueError("malformed image metadata")
        parent = record.get("parent")
        if parent is not None and not isinstance(parent, str):
            raise ValueError("malformed image parent")
        # Docker reports the parent identity in the same sha256 form as
        # the image identities themselves, or as a bare hex digest on
        # older daemons; normalize so it can be compared to an identity.
        if parent and not parent.startswith("sha256:") and re.fullmatch(r"[a-f0-9]{64}", parent):
            parent = "sha256:" + parent
        record["parent"] = parent or None
        tags, labels, size = record["tags"], record["labels"], record["size"]
        if ((labels is not None and not isinstance(labels, dict))
                or (tags is not None and (not isinstance(tags, list) or any(not isinstance(t, str) for t in tags)))
                or (size is not None and (not isinstance(size, int) or isinstance(size, bool) or size < 0))):
            raise ValueError("malformed image tags, labels or size")
        return record

    @staticmethod
    def parent_image_ids(records):
        """Identities that at least one other inventoried image was built
        from.  Docker refuses a by-ID removal without force for such an
        image ("image has dependent child images"), and a refused removal
        is an unconfirmed dispatch under this tool's fail-closed design,
        so a parent image is never eligible while a child exists."""
        return {record["parent"] for identity, record in records.items()
                if record.get("parent") and record["parent"] != identity}

    def image_eligible(self, identity, record=None, used=None, retained=None, parents=None):
        """Eligibility for one exact image, dangling or tagged (HH-242).

        An image is eligible only when it is at least AGE old, carries no
        keep label, is referenced by no container (running or stopped),
        has no dependent child image, and — when tagged — is not among
        the newest KEEP_GENERATIONS generations of any repository it
        tags.  Called without inventory context (the removal-time
        revalidation in execute), every fact is read fresh, so a container
        reference or a newer retention set that appeared after the scan
        still prevents removal."""
        if record is None:
            record = self.image_metadata(identity)
        labels, size = record["labels"], record["size"]
        eligible = (not any(str(k).casefold() in ("janitor-keep", "hoghunter.keep") for k in (labels or {}))
                and self.clock() - self.timestamp(record["created"]) >= AGE)
        if not eligible:
            return False, size
        if used is None:
            used = self.container_image_ids()
        if identity in used:
            return False, size
        if parents is None:
            parents = self.parent_image_ids(
                {image: self.image_metadata(image) for image in self.image_ids()})
        if identity in parents:
            return False, size
        tags = self.image_tags(record)
        if tags:
            # Removal is by exact identity without force, and Docker refuses
            # a by-ID removal when an image carries more than one tag
            # reference ("referenced in multiple repositories"); a failed
            # mutation would leave uncertain dispatch evidence behind.  A
            # multi-tagged image is therefore never eligible — untagging the
            # extra references first is a separate, deliberate act.
            if len(tags) > 1:
                return False, size
            if retained is None:
                retained = self.retained_image_ids(
                    {image: self.image_metadata(image) for image in self.image_ids()})
            if identity in retained:
                return False, size
        return True, size

    def remove_files(self, strategy, candidates, progress=None):
        directory = self.path(FILE_SPECS[strategy][0])
        if self.protected(directory):
            raise ValueError("directory became protected")
        fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        lockfd = None
        removed = 0
        try:
            if strategy == "package-cache":
                lockfd = os.open("lock", os.O_RDWR | os.O_NOFOLLOW, dir_fd=fd)
                fcntl.lockf(lockfd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            active = self.active_files()
            for name, before in candidates:
                self.check()
                after = os.stat(name, dir_fd=fd, follow_symlinks=False)
                if (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (
                        after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns):
                    continue
                if (after.st_dev, after.st_ino) in active or not stat.S_ISREG(after.st_mode) or after.st_nlink != 1:
                    continue
                if self.protected(directory):
                    raise ValueError("directory became protected")
                os.unlink(name, dir_fd=fd)
                removed += 1
                self.credit_removed_bytes(after.st_dev, after.st_size)
                if progress is not None:
                    progress(removed)
        finally:
            if lockfd is not None:
                os.close(lockfd)
            os.close(fd)
        return removed

    def remove_dir_trees(self, strategy, candidates, progress=None):
        """Remove inventoried agent scratch trees with per-tree revalidation.

        Each tree is re-walked at removal time:  the directory stat must be
        unchanged, every entry must still be a regular single-link file or a
        directory, nothing may be open or a process cwd, and nothing may be
        fresher than the inventory age floor.  Any surprise skips the whole
        tree.  Files are unlinked through their own parent directory
        descriptor;  directories are then removed bottom-up with the same
        descriptor discipline.  Hard-linked files are unlinked but are never
        credited bytes.  A tree whose removal is interrupted stays partially
        removed, and its files are still counted exactly as unlinked.
        """
        _root_path, age, _names, _prefixes = DIR_SPECS[strategy]
        active = self.active_files()
        removed = 0
        for full_path, before in candidates:
            self.check()
            tree = Path(full_path)
            if self.protected(tree):
                raise ValueError("directory became protected")
            try:
                after = tree.lstat()
            except FileNotFoundError:
                continue
            if (before.st_dev, before.st_ino, before.st_mtime_ns, before.st_ctime_ns) != (
                    after.st_dev, after.st_ino, after.st_mtime_ns, after.st_ctime_ns):
                continue
            if (after.st_dev, after.st_ino) in active:
                continue
            entries = []
            failed = False
            visited = 0
            stack = [str(tree)]
            while stack and not failed:
                self.check()
                current = stack.pop()
                try:
                    with os.scandir(current) as listing:
                        found = list(listing)
                except OSError:
                    failed = True
                    break
                for entry in found:
                    self.check()
                    visited += 1
                    if visited > DIR_WALK_LIMIT:
                        failed = True
                        break
                    try:
                        s = entry.stat(follow_symlinks=False)
                    except FileNotFoundError:
                        failed = True
                        break
                    if s.st_dev != before.st_dev:
                        # A nested mount is another filesystem's tree; the
                        # inventory never walked it, so removal refuses it.
                        failed = True
                        break
                    if (s.st_dev, s.st_ino) in active:
                        # Covers nested directories too: a process whose cwd
                        # is inside the tree holds that directory, and the
                        # removal must leave it (HH-260).
                        failed = True
                        break
                    if self.clock() - max(s.st_mtime, s.st_ctime) < age:
                        failed = True
                        break
                    if stat.S_ISDIR(s.st_mode):
                        stack.append(entry.path)
                        entries.append((entry.path, s, True))
                        continue
                    if not stat.S_ISREG(s.st_mode):
                        failed = True
                        break
                    entries.append((entry.path, s, False))
            if failed:
                continue
            for path, s, _is_dir in sorted((e for e in entries if not e[2]), key=lambda e: e[0], reverse=True):
                self.check()
                parent = Path(path).parent
                if self.protected(parent):
                    raise ValueError("directory became protected")
                try:
                    fd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
                except OSError:
                    continue
                try:
                    now = os.stat(Path(path).name, dir_fd=fd, follow_symlinks=False)
                    if (now.st_dev, now.st_ino, now.st_size, now.st_mtime_ns, now.st_ctime_ns) != (
                            s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns):
                        continue
                    if (now.st_dev, now.st_ino) in active or not stat.S_ISREG(now.st_mode):
                        continue
                    os.unlink(Path(path).name, dir_fd=fd)
                    removed += 1
                    if now.st_nlink == 1:
                        self.credit_removed_bytes(now.st_dev, now.st_size)
                    if progress is not None:
                        progress(removed)
                finally:
                    os.close(fd)
            for path, _s, _is_dir in sorted((e for e in entries if e[2]), key=lambda e: e[0], reverse=True):
                self.check()
                parent = Path(path).parent
                if self.protected(parent):
                    raise ValueError("directory became protected")
                try:
                    fd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
                except OSError:
                    continue
                try:
                    try:
                        os.rmdir(Path(path).name, dir_fd=fd)
                    except OSError:
                        pass
                finally:
                    os.close(fd)
            try:
                parent = tree.parent
                fd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            except OSError:
                return removed
            try:
                try:
                    os.rmdir(tree.name, dir_fd=fd)
                except OSError:
                    pass
            finally:
                os.close(fd)
        return removed

    def remove_walk_files(self, candidates, progress=None):
        """Unlink walk candidates with the same revalidation as remove_files:
        unchanged stat tuple, single link, regular file, not open, and no
        keep marker or symlink on the parent at removal time.  Files are
        handled through a descriptor of their own parent directory, so a
        swapped parent symlink cannot redirect the unlink."""
        active = self.active_files()
        removed = 0
        for full_path, before in candidates:
            self.check()
            path = Path(full_path)
            parent, name = path.parent, path.name
            if self.protected(parent):
                raise ValueError("directory became protected")
            try:
                fd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            except OSError:
                continue
            try:
                try:
                    after = os.stat(name, dir_fd=fd, follow_symlinks=False)
                except OSError:
                    continue
                if (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (
                        after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns):
                    continue
                if (after.st_dev, after.st_ino) in active or not stat.S_ISREG(after.st_mode) or after.st_nlink != 1:
                    continue
                os.unlink(name, dir_fd=fd)
            finally:
                os.close(fd)
            removed += 1
            self.credit_removed_bytes(after.st_dev, after.st_size)
            if progress is not None:
                progress(removed)
        return removed

    def append_audit(self, record):
        path = self.path("/var/log/hoghunter-maintenance.jsonl")
        if self.protected(path):
            raise ValueError("audit path protected")
        fd = os.open(path, os.O_CREAT | os.O_APPEND | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid():
                raise ValueError("audit ownership refused")
            os.fchmod(fd, 0o600)
            os.write(fd, (json.dumps(record, separators=(",", ":")) + "\n").encode())
            os.fsync(fd)
        finally:
            os.close(fd)

    def process_start(self, pid):
        # /proc stat comm may contain spaces and parentheses; fields follow its final close.
        text = (self.path("/proc") / str(pid) / "stat").read_text()
        close = text.rfind(")")
        fields = text[close + 2:].split() if close >= 0 else []
        if len(fields) <= 19:
            raise ValueError("malformed process stat")
        start = int(fields[19])
        if start <= 0:
            raise ValueError("malformed process start ticks")
        return start

    def sync_lock_directory(self):
        fd = os.open(self.lock, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            if os.fstat(fd).st_ino != self.owner["inode"]:
                raise OSError("lock changed")
            os.fsync(fd)
        finally:
            os.close(fd)

    def mutation(self, argv, strategy, identity, *, run_as=None, timeout=20, settled=None):
        """Write durable dispatch intent before a CLI can send daemon-side work.

        Parent death, CLI failure and ambiguous completion leave an extra lock
        file that automatic dead-owner recovery must never remove.  `run_as`
        drops the command to that owner.  `settled` is for a local command with
        no daemon behind it:  once that command has ended with an error, a True
        answer for its exit code proves nothing is half done, and the code is returned.
        """
        self.check()
        if self.owner is None or json.loads((self.lock / "owner.json").read_text()) != self.owner:
            raise OSError("lock owner changed")
        marker = self.lock / "dispatch.json"
        fd = os.open(marker, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w") as stream:
            json.dump({"owner": self.owner, "strategy": strategy, "identity": identity}, stream)
            stream.flush()
            os.fsync(stream.fileno())
        self.sync_lock_directory()
        try:
            if run_as is None:
                code, output = self.runner(argv)
            else:
                code, output = self.runner(argv, identity=run_as, timeout=timeout)
        except StopWork:
            raise
        except Exception as exc:
            raise StopWork("cleanup dispatch completion unconfirmed; operator inspection required") from exc
        if self.uncertain_child or (code and not (settled is not None and settled(code))):
            raise StopWork("cleanup dispatch completion unconfirmed; operator inspection required")
        # Success is the only automatic evidence that the synchronous daemon
        # request finished; a nonzero/exception/kill keeps the dispatch record.
        marker.unlink()
        self.sync_lock_directory()
        return code, output

    def acquire_lock(self):
        # All new-tool callers share this guard; legacy/unknown locks are left alone.
        self.lock_state = "unknown"
        guard = os.open(self.lock.with_suffix(".guard"), os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            try:
                fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                self.lock_state = "busy"
                return False
            if self.lock.exists() or self.lock.is_symlink():
                try:
                    ds = self.lock.lstat()
                    op = self.lock / "owner.json"
                    owner_stat = op.lstat()
                    if not stat.S_ISDIR(ds.st_mode) or ds.st_uid != os.geteuid() or not stat.S_ISREG(owner_stat.st_mode):
                        return False
                    if owner_stat.st_uid != os.geteuid() or stat.S_IMODE(owner_stat.st_mode) != 0o600 or owner_stat.st_size > 2048:
                        return False
                    owner = json.loads(op.read_text())
                    if (not isinstance(owner, dict) or set(owner) != {"pid", "start_ticks", "inode", "nonce"}
                            or any(type(owner[k]) is not int or owner[k] <= 0 for k in ("pid", "start_ticks", "inode"))
                            or not isinstance(owner["nonce"], str) or not re.fullmatch(r"[a-f0-9]{32}", owner["nonce"])
                            or owner["inode"] != ds.st_ino):
                        return False
                    if set(x.name for x in self.lock.iterdir()) != {"owner.json"}:
                        return False
                    try:
                        os.kill(owner["pid"], 0)
                    except ProcessLookupError:
                        pass  # Proven dead; never recover on age or an unreadable process.
                    else:
                        if self.process_start(owner["pid"]) == owner["start_ticks"]:
                            self.lock_state = "busy"
                            return False
                    if self.lock.lstat().st_ino != ds.st_ino or op.lstat().st_ino != owner_stat.st_ino:
                        return False
                    op.unlink()
                    self.lock.rmdir()
                except (OSError, ValueError, TypeError):
                    return False
            try:
                self.lock.mkdir(mode=0o700)
            except FileExistsError:
                return False
            inode = self.lock.stat().st_ino
            self.owner = {"pid": os.getpid(), "start_ticks": self.process_start(os.getpid()),
                          "inode": inode, "nonce": uuid.uuid4().hex}
            try:
                owner_fd = os.open(self.lock / "owner.json", os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
                with os.fdopen(owner_fd, "w") as stream:
                    json.dump(self.owner, stream)
                    stream.flush()
                    os.fsync(stream.fileno())
            except BaseException:
                # Unknown/incomplete record stays held for operator inspection.
                self.owner = None
                raise
            return True
        finally:
            os.close(guard)

    def release_lock(self):
        if self.lock.is_symlink() or self.lock.stat().st_ino != self.owner["inode"]:
            raise OSError("lock changed")
        op = self.lock / "owner.json"
        if op.is_symlink() or json.loads(op.read_text()) != self.owner:
            raise OSError("lock owner changed")
        if set(x.name for x in self.lock.iterdir()) != {"owner.json"}:
            raise OSError("outstanding dispatch or unknown lock evidence")
        op.unlink()
        self.lock.rmdir()

    def execute(self, mode="scheduled", strategies=("package-cache", "rotated-logs", "docker-build-cache", "git-tmp-pack", "node-package-cache", "stale-tmp", "apt-crash", "journal-archived", "agent-tmp-dirs", "fleet-scratch", "fleet-agent-cache", "fleet-lane-retire", "fleet-lane-deps"), confirm=False, dry_run=False, manual=False, lane_scope=None):
        started = self.monotonic()
        before = self.disk()
        result = {"schema_version": VERSION, "tool": "hoghunter-server-maintenance", "mode": mode,
                  "status": "skipped", "reason": "no eligible work", "dry_run": dry_run,
                  "before": before, "after": before, "reclaimed_bytes": 0, "observed_free_delta_bytes": 0, "removed_file_bytes": 0, "candidate_count": 0,
                  "strategies": [], "filesystem_mismatches": [],
                  "lock": {"path": "/run/fleet-housekeeper.lock", "acquired": False},
                  "cancellation": {"requested": False}, "duration_seconds": 0,
                  "thresholds": {"used_percent_at_or_above": PRESSURE_USED_PERCENT,
                                 "free_bytes_at_or_below": PRESSURE_FREE_BYTES}}
        held = False
        lock_inode = None
        requested_strategies = ()
        healthy_skip = busy_skip = False
        try:
            if (type(mode) is not str or mode not in ("scan", "plan", "run", "scheduled")
                    or not isinstance(strategies, (tuple, list)) or any(type(s) is not str for s in strategies)
                    or not set(strategies).issubset(STRATEGIES) or len(set(strategies)) != len(strategies)
                    or not strategies or type(confirm) is not bool or type(dry_run) is not bool
                    or type(manual) is not bool or (manual and mode == "scheduled")):
                raise ValueError("unknown mode or strategy")
            requested_strategies = tuple(strategies)
            if lane_scope is not None and (not isinstance(lane_scope, str) or not LANE_SELECTOR.fullmatch(lane_scope)
                                           or not manual or requested_strategies != ("fleet-lane-deps",)):
                raise ValueError("a lane selector requires manual fleet-lane-deps")
            lane_partition = lane_rotation = None
            lane_age = LANE_DEPS_AGE
            self.removed_file_bytes = 0
            self.removed_file_bytes_by_filesystem = {}
            self.lane_deps_touched = False
            self.filesystem_mismatches = []
            self._mismatch_keys = set()
            result["started_at"] = dt.datetime.now(dt.timezone.utc).isoformat()
            if manual:
                result["manual"] = True
            mutating = mode in ("run", "scheduled") and not dry_run
            if mode == "run" and not confirm and not dry_run:
                raise ValueError("explicit run requires --confirm")
            pressure = (before["used_percent"] >= PRESSURE_USED_PERCENT
                        or before["free_bytes"] <= PRESSURE_FREE_BYTES)
            extra = self.measure_fleet_extra()
            if extra is not None:
                extra_pressure = (extra["used_percent"] >= PRESSURE_USED_PERCENT
                                  or extra["free_bytes"] <= PRESSURE_FREE_BYTES)
                result["fleet_extra"] = extra
                result["fleet_extra_pressure"] = extra_pressure
                pressure = pressure or extra_pressure
                if extra["used_percent"] >= LANE_DEPS_PRESSURE_PERCENT:
                    lane_age = LANE_DEPS_PRESSURE_AGE
                if mode == "scheduled" and extra_pressure:
                    lane_rotation = divmod(int(self.clock() // LANE_DEPS_SLOT), LANE_DEPS_SHARDS)
            if mode == "scheduled" and lane_rotation is None:
                lane_partition = divmod(int(self.clock() // 86400), LANE_DEPS_SHARDS)
            result["pressure"] = pressure
            if not pressure and not manual and mode == "scheduled" and "fleet-lane-retire" in strategies:
                # Idle lanes are retired whatever the disks say (HH-286);  every
                # other strategy keeps its pressure gate.
                strategies = requested_strategies = ("fleet-lane-retire",)
                result["reason"] = "measured filesystems healthy; only idle lanes were checked"
            elif not pressure and not manual:
                healthy_skip = True
                result["reason"] = "measured filesystems healthy; no cleanup inventory needed"
                return result
            if mutating:
                if self.protected(self.lock.parent):
                    raise ValueError("lock parent protected")
                if not self.acquire_lock():
                    if self.lock_state == "busy":
                        busy_skip = True
                        result["reason"] = "shared remote cleanup lock busy; no work started"
                    else:
                        result.update(status="partial", reason="shared remote cleanup lock requires inspection; no work started")
                    return result
                held = True
                lock_inode = self.lock.stat().st_ino
                result["lock"]["owner"] = self.owner
                result["lock"]["acquired"] = True
                self.audit({"event": "started", "owner": self.owner, "mode": mode, "strategies": list(strategies)})
            for strategy in strategies:
                self.check()
                item = {"id": strategy, "status": "skipped", "inventory_complete": False,
                        "candidate_count": 0, "removed_count": 0, "attempted_count": 0, "reason": "no eligible candidates"}
                result["strategies"].append(item)
                mismatch_start = len(self.filesystem_mismatches)
                mismatch_copied = 0
                try:
                    if strategy in FILE_SPECS:
                        candidates = self.files(strategy)
                    elif strategy in WALK_SPECS:
                        candidates = self.walk_files(strategy)
                    elif strategy in DIR_SPECS:
                        candidates = self.dir_trees(strategy)
                    elif strategy == "fleet-scratch":
                        candidates = self.scratch_candidates()
                    elif strategy == "fleet-lane-retire":
                        days = self.lane_retire_days()
                        if days is None:
                            item.update(status="failed", reason="lane-retire.json is not usable; no lane was judged")
                            continue
                        item["min_idle_days"] = days
                        retire_from = self.monotonic()
                        retire_until = self.deadline - 5
                        if len(strategies) > 1:
                            retire_until = min(retire_until, retire_from + LANE_RETIRE_SHARE)
                        candidates = self.lane_retire_candidates(
                            days * 86400, retire_from + (retire_until - retire_from) * (0.5 if mutating else 1.0))
                        item["lanes"] = {"checked": self.lane_retire_checked, "deferred": self.lane_retire_deferred}
                        item["held"] = dict(sorted(self.lane_retire_held.items()))
                    elif strategy == "fleet-lane-deps":
                        if lane_scope is not None:
                            item["scope"] = {"kind": "lane", "lane": lane_scope}
                        elif lane_rotation is not None:
                            cycle, shard = lane_rotation
                            item["scope"] = {"kind": "fleet-rotation", "cycle": cycle,
                                             "index": shard, "count": LANE_DEPS_SHARDS}
                        elif lane_partition is not None:
                            cycle, shard = lane_partition
                            item["scope"] = {"kind": "utc-day-shard", "cycle": cycle,
                                             "index": shard, "count": LANE_DEPS_SHARDS}
                        else:
                            item["scope"] = {"kind": "fleet"}
                        item["age_floor_hours"] = lane_age // 3600
                        candidates = self.lane_deps_candidates(
                            lane_scope, lane_partition, lane_rotation, lane_age, 0.5 if mutating else 1.0)
                        item["lanes"] = {"checked": self.lane_deps_checked, "deferred": self.lane_deps_deferred}
                    else:
                        candidates = self.docker_candidates(strategy)
                    truncated = (strategy == "fleet-lane-deps" and getattr(self, "lane_deps_truncated", False)
                                 or strategy == "fleet-lane-retire" and self.lane_retire_deferred > 0
                                 and self.lane_retire_checked == 0)
                    if truncated:
                        # Client result contract requires incomplete rows to be
                        # partial/failed with zero counts and no scan reclaim estimate.
                        item.update(status="partial", inventory_complete=False,
                                    candidate_count=0, removed_count=0, attempted_count=0,
                                    reason="walk inventory limit reached before completing lane scan")
                        continue
                    item["candidate_count"] = len(candidates)
                    item["inventory_complete"] = True
                    result["candidate_count"] += len(candidates)
                    mismatches = self.filesystem_mismatches[mismatch_start:]
                    if mismatches:
                        item["filesystem_mismatches"] = mismatches
                        result["filesystem_mismatches"].extend(mismatches)
                        mismatch_copied = len(mismatches)
                    if candidates and strategy not in DOCKER_STRATEGIES:
                        # Every candidate was verified against the device
                        # that really holds it, so these are the real
                        # devices the reported bytes belong to.  Bytes are
                        # split per device so one filesystem's total is
                        # never folded into another's.  A directory
                        # candidate's inode st_size is the directory entry
                        # itself, so DIR_SPECS bytes come from the recorded
                        # tree totals instead (HH-260).
                        tree_sizes = (getattr(self, "dir_tree_sizes", {}) if strategy in DIR_SPECS
                                      else getattr(self, "lane_dep_tree_sizes", {}) if strategy == "fleet-lane-deps"
                                      else self.lane_retire_sizes if strategy == "fleet-lane-retire"
                                      else {})
                        item["filesystem_devices"] = sorted({int(s.st_dev) for _, s in candidates})
                        per_device = {}
                        for candidate_path, s in candidates:
                            size = tree_sizes.get(candidate_path)
                            if size is None:
                                size = int(s.st_size)
                            per_device[int(s.st_dev)] = per_device.get(int(s.st_dev), 0) + size
                        item["reclaimable_bytes_by_filesystem"] = {
                            str(dev): size for dev, size in sorted(per_device.items())}
                    sizes = self.candidate_bytes(strategy, candidates)
                    if sizes is not None:
                        item["reclaimable_bytes"] = sizes
                    # A lane left for the next run is said out loud:  "nothing eligible"
                    # must never stand in for "not looked at" (HH-295).
                    waiting = (self.lane_deps_deferred if strategy == "fleet-lane-deps"
                               else self.lane_retire_deferred if strategy == "fleet-lane-retire" else 0)
                    waiting_reason = f"{waiting} lanes were not fully checked and wait for the next run"
                    if not candidates:
                        if waiting:
                            item.update(status="partial", reason=waiting_reason)
                        elif strategy == "fleet-lane-retire":
                            item["reason"] = "no lane passed every retirement rule"
                        elif mismatches:
                            item["reason"] = "real filesystem differs from the intended filesystem; no action taken"
                        continue
                    if not mutating:
                        if waiting:
                            item.update(status="partial", reason=waiting_reason)
                        else:
                            item.update(status="planned", reason="age-qualified candidates; no changes")
                        continue
                    if strategy in DIR_SPECS and AGENT_TMP_DIRS_REPORT_ONLY:
                        # The directory naming is not agreed yet (HH-260):
                        # the inventory is the deliverable, and nothing is
                        # removed in any mode until the owner activates it.
                        item.update(status="report-only",
                                    reason="agent scratch directory naming not agreed; report-only by owner request")
                        continue
                    if strategy == "fleet-scratch" and SCRATCH_REPORT_ONLY:
                        item.update(status="report-only",
                                    reason="agent files are not removed without their owner's OK")
                        continue
                    if strategy in FILE_SPECS:
                        item["removed_count"] = self.remove_files(strategy, candidates,
                            progress=lambda count: item.update(removed_count=count))
                    elif strategy in WALK_SPECS or strategy == "fleet-scratch":
                        item["removed_count"] = self.remove_walk_files(candidates,
                            progress=lambda count: item.update(removed_count=count))
                    elif strategy in DIR_SPECS:
                        item["removed_count"] = self.remove_dir_trees(strategy, candidates,
                            progress=lambda count: item.update(removed_count=count))
                    elif strategy == "fleet-lane-retire":
                        item["removed_count"] = self.remove_lanes(candidates, days * 86400, retire_until,
                            progress=lambda count: item.update(removed_count=count))
                        waiting += self.lane_retire_unstarted
                        if waiting:
                            item.update(status="partial", reason=f"{waiting} lanes wait for the next run")
                    elif strategy == "fleet-lane-deps":
                        self.lane_deps_partial = False
                        item["removed_count"] = self.remove_lane_deps(candidates,
                            progress=lambda count: item.update(removed_count=count), age=lane_age)
                        if self.lane_deps_partial:
                            item.update(status="partial", reason="files removed but a dependency directory remains")
                        elif self.lane_deps_unstarted:
                            item.update(status="partial",
                                        reason=f"{self.lane_deps_unstarted} eligible folders wait for the next run")
                        elif waiting:
                            item.update(status="partial", reason=waiting_reason)
                    else:
                        for identity in candidates:
                            self.check()
                            # Exact reviewed identities only; never force image removal, containers or volumes.
                            if self.protected(self.path("/var/lib/docker")):
                                raise ValueError("Docker storage became protected")
                            if strategy == "docker-images" and not self.image_eligible(
                                    identity, parents=getattr(self, "image_parents", None))[0]:
                                continue
                            if strategy == "docker-build-cache":
                                self.verify_local_builder()
                            argv = (DOCKER + ["image", "rm", identity] if strategy == "docker-images" else
                                    BUILD + ["prune", "--force", "--filter", "id=^" + identity + "$",
                                             "--filter", "until=168h", "--filter", "inuse=false",
                                             "--filter", "mutable=false", "--filter", "shared=false",
                                             "--filter", "type=regular"])
                            self.mutation(argv, strategy, identity)
                            item["attempted_count"] += 1
                    if item["status"] != "partial":
                        item.update(status="ran" if item["removed_count"] or item["attempted_count"] else "skipped", reason="completed bounded eligible work")
                    if strategy == "fleet-lane-deps" and self.lane_deps_kept:
                        item["reason"] += (f"; kept {self.lane_deps_kept} of {len(candidates)} folders that changed "
                                           "or came back into use after the inventory")
                    if strategy == "fleet-lane-retire" and self.lane_retire_kept:
                        item["reason"] += f"; kept {self.lane_retire_kept} of {len(candidates)} lanes that failed the last check"
                except (OSError, ValueError, json.JSONDecodeError) as exc:
                    touched = (strategy == "fleet-lane-deps" and (self.lane_deps_touched or item["removed_count"])
                               or strategy == "fleet-lane-retire" and item["removed_count"])
                    item.update(status="partial" if touched else "failed", reason=type(exc).__name__)
                finally:
                    # Mismatch evidence recorded before an inventory
                    # exception (a walk or directory limit, an OSError)
                    # reaches the result on every exit path, not only on
                    # a successful inventory.
                    rest = self.filesystem_mismatches[mismatch_start + mismatch_copied:]
                    if rest:
                        item.setdefault("filesystem_mismatches", []).extend(rest)
                        result["filesystem_mismatches"].extend(rest)
            statuses = [s["status"] for s in result["strategies"]]
            worked = self.lane_deps_touched or any(
                s["removed_count"] or s["attempted_count"] for s in result["strategies"])
            if "failed" in statuses:
                result.update(status="partial" if worked else "failed", reason="one or more strategies failed closed")
            elif "partial" in statuses:
                result.update(status="partial", reason="one or more strategies did not complete")
            elif worked:
                result.update(status="ran", reason="completed eligible maintenance")
            elif "planned" in statuses:
                result.update(status="planned", reason="eligible maintenance planned; no changes")
            elif "report-only" in statuses:
                result.update(status="skipped",
                              reason="agent files reported; none are removed without an OK")
        except StopWork as exc:
            result.update(status="cancelled" if self.cancelled else "partial", reason=str(exc))
            for item in result["strategies"]:
                if item["status"] == "skipped" and (item["candidate_count"] or not item["inventory_complete"]):
                    item.update(status="partial", reason=str(exc))
        except (OSError, ValueError) as exc:
            result.update(status="failed", reason=type(exc).__name__)
        finally:
            result["cancellation"]["requested"] = self.cancelled
            if held:
                try:
                    if self.uncertain_child:
                        # This extra field makes the record unknown to automatic recovery.
                        self.owner["uncertain_child"] = True
                        op = self.lock / "owner.json"
                        if op.is_symlink():
                            raise OSError("lock owner changed")
                        with op.open("w") as stream:
                            json.dump(self.owner, stream)
                            stream.flush()
                            os.fsync(stream.fileno())
                        raise OSError("child completion unconfirmed")
                    self.release_lock()
                    result["lock"]["released"] = True
                except OSError:
                    result["lock"]["released"] = False
                    if result["status"] not in ("cancelled", "failed"):
                        result["status"] = "partial"
                    result["reason"] = "shared lock retained; child completion or ownership requires inspection"
            try:
                result["after"] = self.disk()
                result["observed_free_delta_bytes"] = result["after"]["free_bytes"] - before["free_bytes"]
                result["removed_file_bytes"] = self.removed_file_bytes
                result["removed_file_bytes_by_filesystem"] = dict(sorted(self.removed_file_bytes_by_filesystem.items()))
                if "fleet_extra" in result:
                    extra_after = self.measure_fleet_extra()
                    if extra_after is not None:
                        result["fleet_extra_after"] = extra_after
                        result["fleet_extra_observed_free_delta_bytes"] = (
                            extra_after["free_bytes"] - result["fleet_extra"]["free_bytes"])
            except OSError:
                result.update(status="partial", reason="final disk measurement unavailable")
            result["duration_seconds"] = round(self.monotonic() - started, 3)
            # A terminal response accounts for every validated selection even
            # when a budget/cancellation/lock failure stopped before inventory.
            # Zero here is only a known count, not proof of zero eligibility.
            if not (result["status"] == "skipped" and (healthy_skip or busy_skip)):
                covered = {item["id"] for item in result["strategies"]}
                missing = [s for s in requested_strategies if s not in covered]
                for strategy in missing:
                    result["strategies"].append({"id": strategy, "status": "partial", "inventory_complete": False,
                        "candidate_count": 0, "removed_count": 0, "attempted_count": 0,
                        "reason": "not attempted; run ended before strategy inventory"})
                if missing and result["status"] in ("ran", "skipped", "planned"):
                    result["status"] = "partial"
            result["finished_at"] = dt.datetime.now(dt.timezone.utc).isoformat()
            known = [item.get("reclaimable_bytes") for item in result["strategies"]]
            if result["strategies"]:
                result["reclaimable_bytes"] = sum(k for k in known if k is not None)
                result["reclaimable_complete"] = (all(k is not None for k in known)
                                                  and not any((item.get("lanes") or {}).get("deferred")
                                                              for item in result["strategies"]))
                per_filesystem = {}
                for item in result["strategies"]:
                    for dev, size in (item.get("reclaimable_bytes_by_filesystem") or {}).items():
                        per_filesystem[dev] = per_filesystem.get(dev, 0) + size
                if per_filesystem:
                    result["reclaimable_bytes_by_filesystem"] = per_filesystem
            if held:
                try:
                    self.audit(dict(result, event="finished"))
                except (OSError, ValueError):
                    result.update(status="partial", reason="maintenance audit unavailable")
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", nargs="?", default="scheduled", choices=("scan", "plan", "run", "scheduled"))
    parser.add_argument("--strategy", action="append", choices=STRATEGIES)
    parser.add_argument("--confirm", action="store_true")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--manual", action="store_true", help="explicit scan/plan/run even without disk pressure")
    parser.add_argument("--lane", metavar="REPO/LANE", help="scope a manual fleet-lane-deps operation")
    args = parser.parse_args()
    if args.mode == "run" and not args.strategy:
        parser.error("run requires one or more --strategy values")
    if args.manual and args.mode == "scheduled":
        parser.error("--manual is only accepted for scan, plan or run")
    if args.lane is not None and (not args.manual or args.strategy != ["fleet-lane-deps"]
                                  or not LANE_SELECTOR.fullmatch(args.lane)):
        parser.error("--lane requires --manual --strategy fleet-lane-deps and a REPO/LANE selector")
    tool = Maintenance()
    for signum in (signal.SIGTERM, signal.SIGINT):
        signal.signal(signum, lambda *_: setattr(tool, "cancelled", True))
    if os.geteuid() != 0:
        parser.error("requires root")
    defaults = tuple(s for s in STRATEGIES if s != "docker-images")
    result = tool.execute(args.mode, args.strategy or defaults, args.confirm, args.dry_run, args.manual, args.lane)
    print(json.dumps(result, separators=(",", ":")))
    return 0 if result["status"] in ("ran", "skipped", "planned") else 1


if __name__ == "__main__":
    raise SystemExit(main())
