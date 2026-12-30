#!/usr/bin/env python3
"""Linux-runnable tests for the Robotic Vacuum lane doctor integration.

Covers vacuum/lanes.py (report gates, the Vacuum's own re-check, dependency folders), vacuum/janitor.py
(retire with git worktree remove, never force), the engine steps that use them, and the --dry-run CLI.
Everything runs in temp directories with fake doctor output and real throwaway git repos.  Nothing here
touches the real home directory, the real lane doctor, or any real checkout.

CI runs scripts/test-robotic-vacuum.py, which loads this file; it also runs standalone.
"""
from __future__ import annotations

import atexit
import contextlib
import dataclasses
import datetime as dt
import importlib.util
import io
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from pathlib import Path
from unittest.mock import patch

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / "scripts"))

# --------------------------------------------------------------------------- hermetic process
#
# GitHub's Ubuntu runner has no global git identity and no ~/.gitconfig, a Mac usually has both, and a test that
# commits without its own identity passes on one and fails on the other.  Nothing below may lean on the machine:
# every git call gets the identity from git_identity_env, HOME is an empty folder, and no banner can be posted.
# scripts/test-robotic-vacuum.py carries the same block, because either file can be the one that is run.

NO_NOTIFY = "HOGHUNTER_NO_NOTIFY"
# Variables that would point a test at the owner's real setup or at the wrong repository.
AMBIENT_ENV = (
    "FLEET_APPS_JSON",
    "HOGHUNTER_LANE_DOCTOR_COMMAND",
    "JANITOR_MAX_LOAD",
    "XDG_CONFIG_HOME",
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_COMMON_DIR",
    "GIT_OBJECT_DIRECTORY",
)


def git_identity_env(global_config: str = os.devnull) -> dict:
    """The four identity variables plus a global config that holds nothing (or the file given), so a git
    command behaves the same on a Mac with a ~/.gitconfig and on a runner with none."""
    return {
        "GIT_CONFIG_GLOBAL": global_config,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Vacuum Test",
        "GIT_AUTHOR_EMAIL": "vacuum-test@example.invalid",
        "GIT_COMMITTER_NAME": "Vacuum Test",
        "GIT_COMMITTER_EMAIL": "vacuum-test@example.invalid",
        "GIT_TERMINAL_PROMPT": "0",
    }


def isolate_process_environment() -> str:
    """Point HOME at an empty folder, drop ambient settings, pin the git identity, and switch notifications
    off for every process this run starts.  Returns the fake HOME.  Runs once, at import."""
    home = tempfile.mkdtemp(prefix="hhtest-home-")
    atexit.register(shutil.rmtree, home, True)
    for name in AMBIENT_ENV:
        os.environ.pop(name, None)
    os.environ.update(git_identity_env())
    os.environ["HOME"] = home
    os.environ[NO_NOTIFY] = "1"
    return home


FAKE_HOME = isolate_process_environment()

from vacuum import alerts  # noqa: E402
from vacuum import budget  # noqa: E402
from vacuum import janitor  # noqa: E402
from vacuum import lanes  # noqa: E402
from vacuum.config import default_keep_worktree_regex, load_config, step_enabled, steps_for_trigger  # noqa: E402
from vacuum.engine import VacuumEngine  # noqa: E402
from vacuum.janitor import apply_retire_worktrees, plan_retire_worktrees, retire_worktrees  # noqa: E402
from vacuum.models import RunRecord, StepResult, StepStatus, TriggerKind  # noqa: E402
from vacuum.store import VacuumStore  # noqa: E402
from vacuum import budget as _vacuum_budget  # noqa: E402

# The lane check asks ps once per process whether the host already has stuck lsof
# processes (HH-258).  This pins that probe's answer to "none", so its ps never runs
# here and stuck lsof on the host cannot change what the probe says; the probe's own
# tests replace this answer.  It pins only the probe: TestCliDryRun still reaches the
# lane check's real `lsof -d cwd -Fn`, which on a Mac with a wedged mount would sit
# out its 60 s timeout.
_vacuum_budget._stuck_on_host["lsof"] = 0


def install_notify_leak_guard() -> None:
    """Make notify_macos raise unless a test patches it.  The environment switch already stops a real banner;
    this makes the call itself a failure, so a test that reaches a notification by accident cannot pass.  A
    test that expects one patches vacuum.alerts.notify_macos for its own duration."""
    real = getattr(alerts.notify_macos, "real", alerts.notify_macos)

    def guard(title, body):
        raise AssertionError(f"notify_macos({title!r}, ...) was called by a test that did not expect a notification")

    guard.real = real  # type: ignore[attr-defined]
    alerts.notify_macos = guard


def real_notify_macos():
    """The real function, for the tests of notify_macos itself."""
    return getattr(alerts.notify_macos, "real", alerts.notify_macos)


install_notify_leak_guard()

NEVER = re.compile(r"(?!)")
SHA_A = "a" * 40
REPO_SLUG = "Simple-With-Us/HogHunter"
# The floor AFC's lane doctor applies when it is not told one (scripts/fleet_lanes/doctor.py FRESH_DAYS).
# The engine never relies on it, so only tests name it, to play a doctor whose default is not Hog Hunter's.
DOCTOR_FRESH_DAYS = 7
# What `defaults read` answers when Xcode has no DerivedData setting of its own.  A test of the default folder
# stubs the setting with it, so the host's own setting cannot turn the test's step into a report (Kody, #495).
ABSENT_XCODE_SETTING = subprocess.CompletedProcess(
    [],
    1,
    stdout="",
    stderr="defaults[1:2] The domain/default pair of (com.apple.dt.Xcode, "
    "IDECustomDerivedDataLocation) does not exist",
)


# --------------------------------------------------------------------------- fixtures


class Runner:
    """Process runner for the code under test.  git and du are real; pgrep and lsof are scripted."""

    def __init__(self, pgrep_rc: int = 1, lsof_paths=None, lsof_rc: int = 0, fail_remove=()):
        self.pgrep_rc = pgrep_rc
        self.lsof_paths = ["/"] if lsof_paths is None else list(lsof_paths)
        self.lsof_rc = lsof_rc
        self.fail_remove = set(fail_remove)
        self.calls: list = []

    def __call__(self, argv, **kwargs):
        self.calls.append(list(argv))
        exe = argv[0]
        if exe == "pgrep":
            return subprocess.CompletedProcess(argv, self.pgrep_rc, "", "")
        if exe == "lsof":
            out = "".join(f"p1\nfcwd\nn{p}\n" for p in self.lsof_paths)
            return subprocess.CompletedProcess(argv, self.lsof_rc, out, "")
        if "worktree" in argv and "remove" in argv and argv[-1] in self.fail_remove:
            return subprocess.CompletedProcess(argv, 1, "", "fatal: refused by test")
        return subprocess.run(argv, **kwargs)

    def removals(self) -> list:
        return [c for c in self.calls if "worktree" in c and "remove" in c]


class Sandbox:
    """A fake home with one full clone under ~/Code and helpers to cut lanes from it.

    Remote-tracking refs are written with update-ref instead of a real push: same effect on `--remotes`,
    far fewer processes.  Pass a TestCase (per-test) or a TestCase class (per-class, read-only tests)."""

    def __init__(self, owner) -> None:
        cleanup = owner.addCleanup if isinstance(owner, unittest.TestCase) else owner.addClassCleanup
        root = tempfile.mkdtemp(prefix="hhlanes-")
        cleanup(shutil.rmtree, root, True)
        self.root = Path(os.path.realpath(root))
        self.home = self.root / "home"
        self.lanes_root = self.home / "apps" / "lanes" / "hoghunter"
        self.lanes_root.mkdir(parents=True)
        (self.root / "gitconfig").write_text("", encoding="utf-8")
        patcher = patch.dict(os.environ, git_identity_env(str(self.root / "gitconfig")))
        patcher.start()
        cleanup(patcher.stop)
        self.main = self.home / "Code" / "HogHunter"
        self.main.mkdir(parents=True)
        self.git(self.main, "init", "-q", "-b", "main")
        self.exclude = self.main / ".git" / "info" / "exclude"
        self.exclude.parent.mkdir(parents=True, exist_ok=True)
        self.exclude.write_text(".env\ndata/\nnode_modules/\ndist/\n", encoding="utf-8")
        (self.main / "README.md").write_text("fixture\n", encoding="utf-8")
        self.git(self.main, "add", "README.md")
        self.git(self.main, "commit", "-q", "-m", "base")
        self.git(self.main, "update-ref", "refs/remotes/origin/main", "HEAD")

    def git(self, cwd, *args: str) -> str:
        res = subprocess.run(["git", "-C", str(cwd), *args], capture_output=True, text=True)
        if res.returncode != 0:
            raise AssertionError(f"git {' '.join(args)} failed: {res.stderr}")
        return res.stdout.strip()

    def ignore(self, *patterns: str) -> None:
        """Add patterns to the main repository's info/exclude, which every lane shares."""
        with open(self.exclude, "a", encoding="utf-8") as handle:
            handle.write("".join(p + "\n" for p in patterns))

    def push(self, lane) -> None:
        """Make the lane's current HEAD count as pushed: what `git push` does to the remote-tracking ref."""
        name = self.branch(lane)
        self.git(lane, "update-ref", f"refs/remotes/origin/{name}", "HEAD")

    def commit(self, lane, name: str = "more.txt") -> None:
        (Path(lane) / name).write_text("more\n", encoding="utf-8")
        self.git(lane, "add", name)
        self.git(lane, "commit", "-q", "-m", f"add {name}")

    def lane(self, name: str = "claude-lane", branch: str | None = None, push: bool = True, commit: bool = True) -> Path:
        branch = branch or f"claude/{name}"
        path = self.lanes_root / name
        self.git(self.main, "worktree", "add", "-q", "-b", branch, str(path))
        if commit:
            self.git(path, "commit", "-q", "--allow-empty", "-m", "lane work")
        if push:
            self.push(path)
        return path

    def head(self, path) -> str:
        return self.git(path, "rev-parse", "HEAD")

    def branch(self, path) -> str:
        return self.git(path, "symbolic-ref", "--short", "HEAD")

    def row(self, lane, **over) -> dict:
        path = lane
        row = {
            "path": str(path),
            "realpath": str(path),
            "kind": "LINKED-WORKTREE",
            "location_class": "LANE_NESTED",
            "owner_repo": REPO_SLUG,
            # The doctor records the parent repository of every checkout it
            # reports (fleet_lanes.doctor sets it for each one), and the
            # Vacuum's re-check compares the live repository against it.
            "parent_repo": str(self.main),
            "tool_cache": False,
            "branch": over["branch"] if "branch" in over else self.branch(path),
            "head_sha": self.head(path),
            "lane_age_days": 12.0,
            "idle_days": 9.0,
            "dirty_tracked": 0,
            "dirty_untracked": 0,
            "unpushed": 0,
            "pr_state": "MERGED",
            "pr_number": 7,
            "registered": True,
            "cwd_procs": [],
            "active": False,
            "janitor_keep": False,
            "safety": "SAFE-TO-REMOVE",
            "read_errors": [],
        }
        row.update(over)
        return row

    def report(self, rows, candidates=None, now: float | None = None, **top) -> dict:
        now = time.time() if now is None else now
        rep = {
            "schema": 2,
            "generated_at": dt.datetime.fromtimestamp(now - 60, dt.timezone.utc).isoformat(),
            "host": "fixture",
            "layout_mode": "nested",
            "home": str(self.home),
            "lsof": "ok",
            "gh": "ok",
            "gh_repos": {REPO_SLUG: "ok"},
            "warnings": [],
            "checkouts": list(rows),
            "anomalies": [],
            "summary": {},
            "cleaner_candidates": [r["realpath"] for r in rows] if candidates is None else list(candidates),
            "cleaner_min_days": 3,
        }
        rep.update(top)
        return rep

    def cfg(self, **lane_over) -> dict:
        cfg = load_config(home=self.home)
        cfg["housekeeper_lock"] = str(self.root / "lock")
        cfg["data_dir"] = str(self.root / "data")
        cfg["keep_worktree_regex"] = r"(?!)"
        cfg["lanes"] = dict(cfg["lanes"], doctor_command=[sys.executable, "fake-doctor"], **lane_over)
        return cfg

    def settings(self, **lane_over) -> "lanes.LaneSettings":
        """Settings read from a config whose `lanes` block carries lane_over."""
        return lanes.lane_settings(self.cfg(**lane_over), self.home, env={})

    def ctx(self, runner=None, keep=NEVER, clock=time.time, **lane_over) -> "lanes.LaneContext":
        return lanes.LaneContext(self.home, keep, self.settings(**lane_over), runner or Runner(), clock)


class PgrepPassthrough(Runner):
    """Like Runner, but pgrep is the real binary, so a test can prove what a real process search matches."""

    def __call__(self, argv, **kwargs):
        if argv[0] == "pgrep":
            self.calls.append(list(argv))
            return subprocess.run(argv, **kwargs)
        return super().__call__(argv, **kwargs)


def backdate(root, seconds: float) -> None:
    """Set the mtime of root and everything under it (symlinks not followed) to `seconds` ago."""
    old = time.time() - seconds
    for dirpath, dirnames, filenames in os.walk(root):
        for name in dirnames + filenames:
            os.utime(os.path.join(dirpath, name), (old, old), follow_symlinks=False)
    os.utime(root, (old, old), follow_symlinks=False)


def nested_clone(folder: Path) -> Path:
    """A git repository with one commit that exists nowhere else, the way pip install -e git+... leaves one."""
    folder.mkdir(parents=True)
    env = dict(os.environ, **git_identity_env())  # the commit must not lean on a global identity
    for args in (("init", "-q", "-b", "main"), ("add", "work.py"), ("commit", "-q", "-m", "local only")):
        if args[0] == "add":
            (folder / "work.py").write_text("local only\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(folder), *args], check=True, capture_output=True, env=env)
    return folder


def doctor_returning(report, rc: int = 0, text: str | None = None):
    payload = json.dumps(report) if text is None else text

    def run(argv, timeout):
        return subprocess.CompletedProcess(argv, rc, payload, "")

    return run


def refused_reason(scan, path) -> str:
    for item in scan.refused:
        if item["path"] == str(path):
            return item["reason"]
    return ""


# --------------------------------------------------------------------------- report gates (fail closed)


class TestReportGates(unittest.TestCase):
    """Anything missing, stale, malformed or partial means nothing is removable, with a reason for the log."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.sb = Sandbox(cls)
        cls.lane = cls.sb.lane()

    def setUp(self) -> None:
        self.row = self.sb.row(self.lane)

    def scan(self, report, rc: int = 0, text: str | None = None, clock=time.time, **lane_over):
        settings = self.sb.settings(**lane_over)
        rep = lanes.load_report(settings, self.sb.home, doctor_returning(report, rc, text), clock)
        return rep, lanes.removable_lanes(rep, self.sb.ctx(clock=clock, **lane_over))

    def assert_nothing(self, scan, needle: str) -> None:
        self.assertFalse(scan.ok)
        self.assertEqual(scan.choices, [])
        self.assertIn(needle, scan.reason)

    def test_good_report_yields_the_lane(self) -> None:
        _rep, scan = self.scan(self.sb.report([self.row]))
        self.assertTrue(scan.ok, scan.reason)
        self.assertEqual([c.path for c in scan.choices], [str(self.lane)])

    def test_a_stuck_lsof_starts_no_lane_doctor(self) -> None:
        """HH-258: the doctor runs its own `lsof -d cwd -Fpcn` in a session of
        its own for every report and walks away from one it cannot kill, so
        each doctor run during a wedge left one more lsof stuck outside every
        group the tick owns, for a report that says lsof is unavailable and is
        refused anyway.  Once lsof is known to hang, the doctor is not started
        and nothing is removable."""
        for stuck_here, on_host in (({"lsof"}, 0), (set(), 3)):
            calls = []

            def runner(argv, timeout, calls=calls):
                calls.append(list(argv))
                raise AssertionError("the lane doctor was started")

            with patch.object(lanes.budget, "_stuck_executables", stuck_here), \
                 patch.object(lanes.budget, "_stuck_on_host", {"lsof": on_host}):
                rep = lanes.load_report(self.sb.settings(), self.sb.home, runner, time.time)
                scan = lanes.removable_lanes(rep, self.sb.ctx())
            self.assertEqual(calls, [], (stuck_here, on_host))
            self.assertFalse(rep.ok)
            self.assertIn("lsof is stuck on a filesystem that is not answering; lane doctor not started", rep.reason)
            self.assert_nothing(scan, "lane doctor not started")
        # Two stuck on the host is not yet a pile: the doctor still runs.
        with patch.object(lanes.budget, "_stuck_executables", set()), \
             patch.object(lanes.budget, "_stuck_on_host", {"lsof": 2}):
            rep = lanes.load_report(self.sb.settings(), self.sb.home,
                                    doctor_returning(self.sb.report([self.row])), time.time)
        self.assertTrue(rep.ok, rep.reason)

    def test_stale_report_yields_nothing(self) -> None:
        old = time.time() - 3600
        _rep, scan = self.scan(self.sb.report([self.row], now=old))
        self.assert_nothing(scan, "stale")

    def test_age_limit_is_configurable_but_report_just_inside_passes(self) -> None:
        _rep, scan = self.scan(self.sb.report([self.row], now=time.time() - 800))
        self.assertTrue(scan.ok, scan.reason)

    def test_missing_doctor_command_yields_nothing(self) -> None:
        cfg = self.sb.cfg()
        cfg["lanes"]["doctor_command"] = ["~/apps/lane", "ls", "--json"]  # nothing installed in the fake home
        settings = lanes.lane_settings(cfg, self.sb.home, env={})
        self.assertEqual(settings.command[0], str(self.sb.home / "apps" / "lane"))
        rep = lanes.load_report(settings, self.sb.home, doctor_returning(self.sb.report([self.row])))
        self.assertFalse(rep.ok)
        self.assertIn("missing", rep.reason)
        self.assertEqual(lanes.removable_lanes(rep, self.sb.ctx()).choices, [])

    def test_doctor_runner_that_cannot_start_yields_nothing(self) -> None:
        def broken(argv, timeout):
            raise FileNotFoundError("no such tool")

        rep = lanes.load_report(self.sb.settings(), self.sb.home, broken)
        self.assertFalse(rep.ok)
        self.assertIn("could not run", rep.reason)

    def test_nonzero_exit_yields_nothing(self) -> None:
        rep, scan = self.scan(self.sb.report([self.row]), rc=3)
        self.assertFalse(rep.ok)
        self.assert_nothing(scan, "exited 3")

    def test_invalid_json_yields_nothing(self) -> None:
        _rep, scan = self.scan({}, text="not json at all")
        self.assert_nothing(scan, "not valid JSON")

    def _timeout_runner(self):
        def run(argv, timeout):
            raise subprocess.TimeoutExpired(argv, timeout)

        return run

    def _seed_cache(self, report) -> Path:
        cache = self.sb.root / "cache" / "lane-doctor-report.json"
        cache.parent.mkdir(parents=True, exist_ok=True)
        cache.write_text(json.dumps(report), encoding="utf-8")
        return cache

    def test_timeout_fallback_carries_the_elapsed_seconds(self) -> None:
        cache = self._seed_cache(self.sb.report([self.row]))
        base = time.time()
        ticks = iter([base, base + 300.0, base + 300.0, base + 300.0])
        rep = lanes.load_report(
            self.sb.settings(), self.sb.home, self._timeout_runner(),
            clock=lambda: next(ticks), cache_file=cache,
        )
        self.assertTrue(rep.ok, rep.reason)
        self.assertEqual(rep.seconds, 300.0)

    def test_timeout_without_a_cache_yields_nothing(self) -> None:
        rep = lanes.load_report(self.sb.settings(), self.sb.home, self._timeout_runner())
        self.assertFalse(rep.ok)
        self.assertIn("timed out", rep.reason)
        self.assertEqual(lanes.removable_lanes(rep, self.sb.ctx()).choices, [])

    def test_timeout_falls_back_to_a_fresh_enough_cache(self) -> None:
        cache = self._seed_cache(self.sb.report([self.row]))
        rep = lanes.load_report(self.sb.settings(), self.sb.home, self._timeout_runner(), cache_file=cache)
        self.assertTrue(rep.ok, rep.reason)
        self.assertTrue(rep.cached)
        scan = lanes.removable_lanes(rep, self.sb.ctx())
        self.assertTrue(scan.ok, scan.reason)
        self.assertEqual([c.path for c in scan.choices], [str(self.lane)])

    def test_timeout_ignores_a_cache_older_than_a_day(self) -> None:
        cache = self._seed_cache(self.sb.report([self.row], now=time.time() - 25 * 3600))
        rep = lanes.load_report(self.sb.settings(), self.sb.home, self._timeout_runner(), cache_file=cache)
        self.assertFalse(rep.ok)
        # An unusable cache changes nothing: the original failure reason stands.
        self.assertIn("timed out", rep.reason)

    def test_bad_json_falls_back_to_the_cache(self) -> None:
        cache = self._seed_cache(self.sb.report([self.row]))
        rep = lanes.load_report(
            self.sb.settings(), self.sb.home, doctor_returning({}, text="not json at all"), cache_file=cache
        )
        self.assertTrue(rep.ok, rep.reason)
        self.assertTrue(rep.cached)

    def test_a_fresh_report_is_saved_to_the_cache(self) -> None:
        cache = self.sb.root / "cache" / "lane-doctor-report.json"
        report = self.sb.report([self.row])
        rep = lanes.load_report(
            self.sb.settings(), self.sb.home, doctor_returning(report), cache_file=cache
        )
        self.assertTrue(rep.ok, rep.reason)
        self.assertFalse(rep.cached)
        saved = json.loads(cache.read_text(encoding="utf-8"))
        self.assertEqual(saved["generated_at"], report["generated_at"])

    def test_an_unvalidatable_fresh_report_never_overwrites_the_cache(self) -> None:
        good = self.sb.report([self.row])
        cache = self._seed_cache(good)
        stale = self.sb.report([self.row], now=time.time() - 3600)
        rep = lanes.load_report(
            self.sb.settings(), self.sb.home, doctor_returning(stale), cache_file=cache
        )
        self.assertFalse(rep.ok)
        self.assertIn("stale", rep.reason)
        saved = json.loads(cache.read_text(encoding="utf-8"))
        self.assertEqual(saved["generated_at"], good["generated_at"])

    def test_a_dry_run_reads_but_never_writes_the_cache(self) -> None:
        # Its own cache file: the class Sandbox (and _seed_cache) shares
        # sb.root / "cache" across tests in this class.
        cache = self.sb.root / "dryrun-cache" / "lane-doctor-report.json"
        rep = lanes.load_report(
            self.sb.settings(), self.sb.home, doctor_returning(self.sb.report([self.row])),
            cache_file=cache, cache_write=False,
        )
        self.assertTrue(rep.ok, rep.reason)
        self.assertFalse(cache.exists(), "planning persists no state")
        cache.parent.mkdir(parents=True, exist_ok=True)
        cache.write_text(json.dumps(self.sb.report([self.row])), encoding="utf-8")
        before = cache.read_bytes()
        rep = lanes.load_report(
            self.sb.settings(), self.sb.home, self._timeout_runner(),
            cache_file=cache, cache_write=False,
        )
        self.assertTrue(rep.ok, rep.reason)
        self.assertTrue(rep.cached)
        self.assertEqual(cache.read_bytes(), before)

    def test_non_object_json_yields_nothing(self) -> None:
        _rep, scan = self.scan({}, text="[1, 2, 3]")
        self.assert_nothing(scan, "not a JSON object")

    def test_one_failed_gh_lookup_does_not_throw_the_whole_report_away(self) -> None:
        """The doctor's overall gh status says whether EVERY repository's PR
        lookup came back.  One failed lookup (a retired repo, a network blip)
        used to stop every lane on the machine from being retired, even the
        ones in repositories whose lookup was fine."""
        for status in ("failed", "partial", "skipped"):
            _rep, scan = self.scan(self.sb.report([self.row], gh=status))
            self.assertTrue(scan.ok, status)
            self.assertEqual([c.path for c in scan.choices], [str(self.lane)], status)
            # The report's status travels with the plan, so a reader can see
            # that the report was partial.
            self.assertIn(status, scan.lookup_status, status)

    def test_the_evidence_names_the_lane_own_repository_lookup(self) -> None:
        """The per-lane evidence must not claim a flat "gh ok" when the
        report's overall lookup was partial.  A listed lane is one whose OWN
        repository answered, so its line says so, and a lane whose own
        repository did not answer is refused rather than listed."""
        report = self.sb.report([self.row], gh="partial")
        report["gh_repos"] = {REPO_SLUG: "ok"}
        _rep, scan = self.scan(report)
        self.assertEqual(len(scan.choices), 1, scan.refused)
        self.assertIn("gh ok", scan.choices[0].reasons)
        # The report's own status travels with the plan, so a reader sees
        # that the report was partial even where the lane is fine.
        self.assertIn("partial", scan.lookup_status)
        report["gh_repos"] = {REPO_SLUG: "partial"}
        _rep, scan = self.scan(report)
        self.assertEqual(scan.choices, [])
        self.assertIn("gh lookup", refused_reason(scan, self.lane))

    def test_gh_repo_not_ok_refuses_that_candidate(self) -> None:
        _rep, scan = self.scan(self.sb.report([self.row], gh_repos={REPO_SLUG: "failed"}))
        self.assertTrue(scan.ok)
        self.assertEqual(scan.choices, [])
        self.assertIn("gh lookup", refused_reason(scan, self.lane))

    def test_missing_gh_repos_refuses_that_candidate(self) -> None:
        report = self.sb.report([self.row])
        del report["gh_repos"]
        _rep, scan = self.scan(report)
        self.assertEqual(scan.choices, [])
        self.assertIn("gh lookup", refused_reason(scan, self.lane))

    def test_schema_one_yields_nothing(self) -> None:
        _rep, scan = self.scan(self.sb.report([self.row], schema=1))
        self.assert_nothing(scan, "schema 1")

    def test_missing_or_bad_schema_yields_nothing(self) -> None:
        for bad in (None, "2", True):
            _rep, scan = self.scan(self.sb.report([self.row], schema=bad))
            self.assertFalse(scan.ok)
            self.assertEqual(scan.choices, [])

    def test_min_schema_cannot_be_configured_below_two(self) -> None:
        _rep, scan = self.scan(self.sb.report([self.row], schema=1), min_schema=1)
        self.assert_nothing(scan, "schema 1")

    def test_future_dated_report_yields_nothing(self) -> None:
        _rep, scan = self.scan(self.sb.report([self.row], now=time.time() + 900))
        self.assert_nothing(scan, "future")

    def test_small_clock_skew_is_tolerated(self) -> None:
        _rep, scan = self.scan(self.sb.report([self.row], now=time.time() + 60 + 240))
        self.assertTrue(scan.ok, scan.reason)

    def test_missing_unparseable_or_naive_generated_at_yields_nothing(self) -> None:
        for bad in (None, "", "yesterday", "2026-10-08T05:09:34"):
            report = self.sb.report([self.row])
            if bad is None:
                del report["generated_at"]
            else:
                report["generated_at"] = bad
            _rep, scan = self.scan(report)
            self.assert_nothing(scan, "generated_at")

    def test_zulu_timestamps_parse(self) -> None:
        report = self.sb.report([self.row])
        report["generated_at"] = dt.datetime.fromtimestamp(time.time() - 30, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        _rep, scan = self.scan(report)
        self.assertTrue(scan.ok, scan.reason)

    def test_lsof_not_ok_yields_nothing(self) -> None:
        _rep, scan = self.scan(self.sb.report([self.row], lsof="unavailable"))
        self.assert_nothing(scan, "lsof")

    def test_report_for_another_home_yields_nothing(self) -> None:
        _rep, scan = self.scan(self.sb.report([self.row], home="/Users/somebody-else"))
        self.assert_nothing(scan, "different home")

    def test_candidate_not_in_checkouts_is_refused(self) -> None:
        ghost = str(self.sb.lanes_root / "ghost")
        _rep, scan = self.scan(self.sb.report([self.row], candidates=[ghost]))
        self.assertTrue(scan.ok)
        self.assertEqual(scan.choices, [])
        self.assertIn("not found in checkouts", refused_reason(scan, ghost))

    def test_missing_candidate_list_yields_nothing(self) -> None:
        report = self.sb.report([self.row])
        del report["cleaner_candidates"]
        _rep, scan = self.scan(report)
        self.assert_nothing(scan, "cleaner_candidates")

    def test_real_script_timeout_is_killed_and_yields_nothing(self) -> None:
        script = self.sb.root / "slow-doctor.py"
        script.write_text("import time\ntime.sleep(30)\n", encoding="utf-8")
        cfg = self.sb.cfg()
        cfg["lanes"]["doctor_command"] = [sys.executable, str(script)]
        # The timeout is a code constant; a test shortens it on the settings object, never through config.
        settings = dataclasses.replace(lanes.lane_settings(cfg, self.sb.home, env={}), timeout_seconds=1)
        started = time.time()
        rep = lanes.load_report(settings, self.sb.home)
        self.assertLess(time.time() - started, 15)
        self.assertFalse(rep.ok)
        self.assertIn("timed out", rep.reason)

    def test_real_script_through_env_override_is_accepted(self) -> None:
        report_path = self.sb.root / "report.json"
        report_path.write_text(json.dumps(self.sb.report([self.row])), encoding="utf-8")
        script = self.sb.root / "fake-doctor.py"
        script.write_text(
            textwrap.dedent(
                """
                import datetime, json, sys
                data = json.load(open(sys.argv[1]))
                data["generated_at"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
                print(json.dumps(data))
                """
            ),
            encoding="utf-8",
        )
        env = {lanes.DOCTOR_ENV_VAR: f"{sys.executable} {script} {report_path}"}
        settings = lanes.lane_settings(self.sb.cfg(), self.sb.home, env=env)
        rep = lanes.load_report(settings, self.sb.home)
        self.assertTrue(rep.ok, rep.reason)
        scan = lanes.removable_lanes(rep, self.sb.ctx())
        self.assertEqual([c.path for c in scan.choices], [str(self.lane)])


class TestSettings(unittest.TestCase):
    CONSTANTS = (900.0, 420.0, 2, 3.0, 24.0)

    @staticmethod
    def limits(settings) -> tuple:
        return (
            settings.max_report_age_seconds,
            settings.timeout_seconds,
            settings.min_schema,
            settings.retire_min_days,
            settings.deps_min_hours,
        )

    def test_defaults(self) -> None:
        settings = lanes.lane_settings({}, Path("/home/example"), env={})
        self.assertEqual(settings.command, ("/home/example/apps/lane", "ls", "--json"))
        self.assertEqual(self.limits(settings), self.CONSTANTS)

    def test_config_cannot_move_any_limit_in_either_direction(self) -> None:
        # Review finding: max_report_age_seconds 1e9 used to make a saved report count as fresh forever.
        for block in (
            {"max_report_age_seconds": 1e9, "timeout_seconds": 1e9},
            {"min_schema": 1, "dependency_min_idle_hours": 2, "timeout_seconds": "bad"},
            {"min_schema": 3, "dependency_min_idle_hours": 48, "max_report_age_seconds": 60},
            {"max_report_age_seconds": float("inf"), "timeout_seconds": -1, "min_schema": None},
        ):
            settings = lanes.lane_settings({"lanes": dict(block, doctor_command=["/bin/doctor"])}, Path("/h"), env={})
            self.assertEqual(self.limits(settings), self.CONSTANTS, block)
            self.assertEqual(settings.command, ("/bin/doctor",))

    def test_shipped_config_numbers_have_no_effect(self) -> None:
        cfg = load_config(path=Path("/nonexistent/config.json"), home=Path("/h"))
        self.assertEqual(self.limits(lanes.lane_settings(cfg, Path("/h"), env={})), self.CONSTANTS)

    def test_retention_config_is_bounded_and_invalid_values_default_to_three(self) -> None:
        for value, expected in (
            (1, 1.0), (5, 5.0), (5.0, 5.0), (90, 90.0),
            (0, 3.0), (91, 3.0), (3.5, 3.0), (True, 3.0), ("bad", 3.0),
        ):
            settings = lanes.lane_settings({"lanes": {"retire_min_days": value}}, Path("/h"), env={})
            self.assertEqual(settings.retire_min_days, expected, value)

    def test_inactive_days_are_bounded_and_default_to_seven(self) -> None:
        self.assertEqual(lanes.lane_settings({}, Path("/h"), env={}).retire_inactive_days, 7.0)
        for value, expected in ((1, 1.0), (90, 90.0), (0, 7.0), (91, 7.0), (7.5, 7.0), (True, 7.0), (None, 7.0), ("bad", 7.0)):
            settings = lanes.lane_settings({"lanes": {"retire_inactive_days": value}}, Path("/h"), env={})
            self.assertEqual((settings.retire_inactive_days, settings.retire_min_days), (expected, 3.0), value)

    def test_retention_env_uses_canonical_ascii_integer_strings_for_both_names(self) -> None:
        keys = (
            "hoghunter.maintain.janitor.retireMinDays",
            "HOGHUNTER_MAINTAIN_JANITOR_RETIRE_MIN_DAYS",
        )
        for key in keys:
            for value, expected in (("1", 1.0), ("90", 90.0)):
                cfg = load_config(path=Path("/nonexistent/config.json"), home=Path("/h"), env={key: value})
                self.assertEqual(lanes.lane_settings(cfg, Path("/h"), env={}).retire_min_days, expected, (key, value))
            for value in ("03", " 3 ", "²", "³", "٣", "3.0", "9" * 5000):
                cfg = load_config(path=Path("/nonexistent/config.json"), home=Path("/h"), env={key: value})
                self.assertEqual(lanes.lane_settings(cfg, Path("/h"), env={}).retire_min_days, 3.0, (key, value[:16]))

    def test_retention_config_uses_canonical_strings_and_accepts_integral_json_numbers(self) -> None:
        with tempfile.TemporaryDirectory(prefix="hh-retire-config-") as temp:
            path = Path(temp) / "config.json"
            for value in ("03", " 3 ", "²", "³", "٣", "3.0", "9" * 5000):
                path.write_text(json.dumps({"lanes": {"retire_min_days": value}}), encoding="utf-8")
                cfg = load_config(path=path, home=Path(temp), env={})
                self.assertEqual(lanes.lane_settings(cfg, Path(temp), env={}).retire_min_days, 3.0, value[:16])
            for value in (1, 3, 3.0, 90):
                path.write_text(json.dumps({"lanes": {"retire_min_days": value}}), encoding="utf-8")
                cfg = load_config(path=path, home=Path(temp), env={})
                self.assertEqual(lanes.lane_settings(cfg, Path(temp), env={}).retire_min_days, float(value), value)

    def test_configured_retention_is_passed_to_doctor_every_time(self) -> None:
        sb = Sandbox(self)
        settings = sb.settings(retire_min_days=5)
        seen = []
        payload = sb.report([], cleaner_min_days=5)

        def run(argv, timeout):
            seen.append(list(argv))
            return subprocess.CompletedProcess(argv, 0, json.dumps(payload), "")

        report = lanes.load_report(settings, sb.home, doctor_runner=run)
        self.assertTrue(report.ok, report.reason)
        self.assertEqual(seen[0], [*settings.command, "--cleaner-retention-days", "5"])

        # HH-268: the shipped default travels too, because the doctor's own default is not Hog Hunter's,
        # and so does the doctor's own default.
        for days in (lanes.DEFAULT_RETIRE_MIN_DAYS, DOCTOR_FRESH_DAYS):
            argv, error = lanes._doctor_argv(sb.settings(retire_min_days=days))
            self.assertEqual(error, "")
            self.assertEqual(argv, [*settings.command, "--cleaner-retention-days", str(days)], days)

        matching_cfg = sb.cfg(retire_min_days=5)
        matching_cfg["lanes"]["doctor_command"] = [*settings.command, "--cleaner-retention-days", "5"]
        matching = lanes.lane_settings(matching_cfg, sb.home, env={})
        report = lanes.load_report(matching, sb.home, doctor_runner=run)
        self.assertTrue(report.ok, report.reason)
        self.assertEqual(seen[1], list(matching.command), "an exact command-line value is not duplicated")

        conflicting_cfg = sb.cfg(retire_min_days=5)
        conflicting_cfg["lanes"]["doctor_command"] = [*settings.command, "--cleaner-retention-days", "4"]
        conflicting = lanes.lane_settings(conflicting_cfg, sb.home, env={})
        refused = lanes.load_report(conflicting, sb.home, doctor_runner=run)
        self.assertFalse(refused.ok)
        self.assertIn("conflicts", refused.reason)
        self.assertEqual(len(seen), 2, "a conflicting configured command must not run")

    def test_report_retention_metadata_must_match_and_a_silent_report_is_refused_for_every_retention(self) -> None:
        sb = Sandbox(self)
        settings = sb.settings(retire_min_days=5)
        mismatched = lanes.validate_report(sb.report([], cleaner_min_days=7), settings, sb.home)
        self.assertFalse(mismatched.ok)
        self.assertIn("expected 5", mismatched.reason)

        # HH-268 review (Kody): the engine always asks for a floor and schema 2 always reports one, so a
        # report that does not say which floor it applied proves nothing, the doctor's own 7 included.
        missing = sb.report([])
        del missing["cleaner_min_days"]
        as_text = sb.report([], cleaner_min_days="3")
        for days in (1, lanes.DEFAULT_RETIRE_MIN_DAYS, 5, DOCTOR_FRESH_DAYS, 90):
            for silent in (missing, as_text):
                refused = lanes.validate_report(silent, sb.settings(retire_min_days=days), sb.home)
                self.assertFalse(refused.ok, (days, silent.get("cleaner_min_days")))
                self.assertIn("no cleaner_min_days", refused.reason)
            self.assertTrue(lanes.validate_report(sb.report([], cleaner_min_days=days),
                                                  sb.settings(retire_min_days=days), sb.home).ok, days)

    def test_shipped_default_loads_from_a_doctor_whose_own_floor_differs(self) -> None:
        # HH-268: a doctor applies its own 7 days unless told otherwise.  With the shipped 3 days the
        # engine used to send no flag, the doctor answered 7, and every report was refused.
        sb = Sandbox(self)
        settings = sb.settings()
        self.assertNotEqual(settings.retire_min_days, DOCTOR_FRESH_DAYS)
        seen = []

        def doctor(argv, timeout):
            seen.append(list(argv))
            floor = DOCTOR_FRESH_DAYS
            if lanes.DOCTOR_RETIRE_DAYS_FLAG in argv:
                floor = int(argv[argv.index(lanes.DOCTOR_RETIRE_DAYS_FLAG) + 1])
            return subprocess.CompletedProcess(argv, 0, json.dumps(sb.report([], cleaner_min_days=floor)), "")

        report = lanes.load_report(settings, sb.home, doctor_runner=doctor)
        self.assertTrue(report.ok, report.reason)
        self.assertEqual(seen, [[*settings.command, "--cleaner-retention-days", str(lanes.DEFAULT_RETIRE_MIN_DAYS)]])

    def test_cached_report_with_a_different_retention_floor_is_rejected(self) -> None:
        sb = Sandbox(self)
        settings = sb.settings(retire_min_days=5)
        cache = sb.root / "cache" / "lane-doctor-report.json"
        cache.parent.mkdir(parents=True, exist_ok=True)
        cache.write_text(json.dumps(sb.report([], cleaner_min_days=7)), encoding="utf-8")

        def broken(argv, timeout):
            raise FileNotFoundError("doctor unavailable")

        report = lanes.load_report(settings, sb.home, doctor_runner=broken, cache_file=cache)
        self.assertFalse(report.ok)
        self.assertFalse(report.cached, "the mismatched cache must never be used")
        self.assertIn("could not run", report.reason)

    def test_adaptive_doctor_timeout_grows_after_a_slow_success(self) -> None:
        settings = lanes.lane_settings({}, Path("/h"), env={})
        cache = Path("/tmp/hh-doctor-cache-test.json")
        lanes.record_doctor_duration(cache, 350.0)
        timeout = lanes.adaptive_doctor_timeout(settings, cache)
        self.assertGreater(timeout, settings.timeout_seconds)
        self.assertLessEqual(timeout, lanes.DOCTOR_TIMEOUT_MAX_SECONDS)

    def test_a_stale_report_stays_stale_whatever_the_config_says(self) -> None:
        sb = Sandbox(self)
        lane = sb.lane()
        cfg = sb.cfg(max_report_age_seconds=1e9)
        report = sb.report([sb.row(lane)], now=time.time() - 86400)
        rep = lanes.load_report(lanes.lane_settings(cfg, sb.home, env={}), sb.home, doctor_returning(report))
        self.assertFalse(rep.ok)
        self.assertIn("stale", rep.reason)

    def test_env_override_wins_and_is_split_without_a_shell(self) -> None:
        settings = lanes.lane_settings({}, Path("/h"), env={lanes.DOCTOR_ENV_VAR: "/bin/echo 'two words' ~/x; rm -rf /"})
        self.assertEqual(settings.command, ("/bin/echo", "two words", "/h/x;", "rm", "-rf", "/"))

    def test_garbage_command_means_no_command(self) -> None:
        for bad in (None, 5, [1, 2], [""], []):
            settings = lanes.lane_settings({"lanes": {"doctor_command": bad}}, Path("/h"), env={})
            self.assertEqual(settings.command, ())
        rep = lanes.load_report(lanes.lane_settings({"lanes": {"doctor_command": []}}, Path("/h"), env={}), Path("/h"))
        self.assertFalse(rep.ok)

    def test_no_command_is_refused_before_the_cache_even_with_the_retention_flag(self) -> None:
        # HH-268 review: the retention flag is always added, but it must not turn no command into a
        # command named after the flag, whose failed run would fall back to a young cached report.
        sb = Sandbox(self)
        cache = sb.root / "cache" / "lane-doctor-report.json"
        cache.parent.mkdir(parents=True, exist_ok=True)
        cache.write_text(json.dumps(sb.report([])), encoding="utf-8")
        ran = []

        def doctor(argv, timeout):
            ran.append(list(argv))
            raise FileNotFoundError(argv[0])

        for env in ({}, {lanes.DOCTOR_ENV_VAR: "'unterminated"}):
            cfg = sb.cfg()
            cfg["lanes"]["doctor_command"] = []
            settings = lanes.lane_settings(cfg, sb.home, env=env)
            self.assertEqual(settings.command, ())
            self.assertEqual(lanes._doctor_argv(settings), ([], ""))
            rep = lanes.load_report(settings, sb.home, doctor_runner=doctor, cache_file=cache)
            self.assertFalse(rep.ok, env)
            self.assertFalse(rep.cached, env)
            self.assertEqual(rep.reason, "no doctor command configured")
        self.assertEqual(ran, [], "no command must never run")
        # The same cache is good: a real command whose run fails does fall back to it.
        fallback = lanes.load_report(sb.settings(), sb.home, doctor_runner=doctor, cache_file=cache)
        self.assertTrue(fallback.ok and fallback.cached, fallback.reason)

    def test_load_config_applies_infisical_env_knobs(self) -> None:
        # Test 1: hoghunter.maintain.* namespace overrides.
        env_dotted = {
            "hoghunter.maintain.step.shutdown_simulators": "false",
            "hoghunter.maintain.step.coolify_remote": "true",
            "hoghunter.maintain.step.cleanmymac_cli": "1",
            "hoghunter.maintain.interval.watchSec": "120",
            "hoghunter.maintain.interval.janitorSec": "900",
            "hoghunter.maintain.interval.fullSec": "7200",
            "hoghunter.maintain.historyMaxRuns": "350",
            "hoghunter.maintain.cleanBudgetSec": "450",
            "hoghunter.maintain.coolifySshHost": "deploy.fleet.internal",
            "hoghunter.maintain.janitor.maxLoadHard": "180.5",
            "hoghunter.maintain.janitor.lowFreeGib": "95.0",
            "hoghunter.maintain.watch.diskFreeWarnGb": "30.0",
            "hoghunter.maintain.watch.swapUsedPct": "85.0",
            "hoghunter.maintain.janitor.retireMinDays": "3",
        }
        cfg_dotted = load_config(path=Path("/nonexistent/config.json"), home=Path("/h"), env=env_dotted)
        self.assertFalse(cfg_dotted["steps"]["shutdown_simulators"]["enabled"])
        self.assertTrue(cfg_dotted["steps"]["coolify_remote"]["enabled"])
        self.assertTrue(cfg_dotted["steps"]["cleanmymac_cli"]["enabled"])
        self.assertEqual(cfg_dotted["intervals_seconds"]["watch"], 120)
        self.assertEqual(cfg_dotted["intervals_seconds"]["janitor"], 900)
        self.assertEqual(cfg_dotted["intervals_seconds"]["full"], 7200)
        self.assertEqual(cfg_dotted["history_max_runs"], 350)
        self.assertEqual(cfg_dotted["hoghunter_clean_budget_sec"], 450)
        self.assertEqual(cfg_dotted["coolify_ssh_host"], "deploy.fleet.internal")
        self.assertEqual(cfg_dotted["janitor"]["max_load_hard"], 180.5)
        self.assertEqual(cfg_dotted["janitor"]["low_free_gib"], 95.0)
        self.assertEqual(cfg_dotted["resource_watch"]["disk_free_warn_gb"], 30.0)
        self.assertEqual(cfg_dotted["resource_watch"]["swap_used_pct"], 85.0)
        self.assertEqual(lanes.lane_settings(cfg_dotted, Path("/h"), env={}).retire_min_days, 3.0)

        # Test 2: HOGHUNTER_MAINTAIN_* uppercase namespace overrides.
        env_upper = {
            "HOGHUNTER_MAINTAIN_STEP_SHUTDOWN_SIMULATORS": "0",
            "HOGHUNTER_MAINTAIN_STEP_COOLIFY_REMOTE": "on",
            "HOGHUNTER_MAINTAIN_STEP_XCODE_DERIVED_DATA": "off",
            "HOGHUNTER_MAINTAIN_INTERVAL_WATCH_SEC": "150",
            "HOGHUNTER_MAINTAIN_INTERVAL_JANITOR_SEC": "1200",
            "HOGHUNTER_MAINTAIN_INTERVAL_FULL_SEC": "10000",
            "HOGHUNTER_MAINTAIN_HISTORY_MAX_RUNS": "400",
            "HOGHUNTER_MAINTAIN_CLEAN_BUDGET_SEC": "500",
            "HOGHUNTER_MAINTAIN_COOLIFY_SSH_HOST": "coolify.custom.internal",
            "HOGHUNTER_MAINTAIN_JANITOR_MAX_LOAD_HARD": "220.0",
            "HOGHUNTER_MAINTAIN_JANITOR_LOW_FREE_GIB": "70.0",
            "HOGHUNTER_MAINTAIN_WATCH_DISK_FREE_WARN_GB": "20.0",
            "HOGHUNTER_MAINTAIN_WATCH_SWAP_USED_PCT": "75.0",
            "HOGHUNTER_MAINTAIN_JANITOR_RETIRE_MIN_DAYS": "5",
        }
        cfg_upper = load_config(path=Path("/nonexistent/config.json"), home=Path("/h"), env=env_upper)
        self.assertFalse(cfg_upper["steps"]["shutdown_simulators"]["enabled"])
        self.assertTrue(cfg_upper["steps"]["coolify_remote"]["enabled"])
        self.assertFalse(cfg_upper["steps"]["xcode_derived_data"]["enabled"])
        self.assertEqual(cfg_upper["intervals_seconds"]["watch"], 150)
        self.assertEqual(cfg_upper["intervals_seconds"]["janitor"], 1200)
        self.assertEqual(cfg_upper["intervals_seconds"]["full"], 10000)
        self.assertEqual(cfg_upper["history_max_runs"], 400)
        self.assertEqual(cfg_upper["hoghunter_clean_budget_sec"], 500)
        self.assertEqual(cfg_upper["coolify_ssh_host"], "coolify.custom.internal")
        self.assertEqual(cfg_upper["janitor"]["max_load_hard"], 220.0)
        self.assertEqual(cfg_upper["janitor"]["low_free_gib"], 70.0)
        self.assertEqual(cfg_upper["resource_watch"]["disk_free_warn_gb"], 20.0)
        self.assertEqual(cfg_upper["resource_watch"]["swap_used_pct"], 75.0)
        self.assertEqual(lanes.lane_settings(cfg_upper, Path("/h"), env={}).retire_min_days, 5.0)

        for invalid in ("0", "91", "3.5", "n/a"):
            cfg_invalid = load_config(
                path=Path("/nonexistent/config.json"), home=Path("/h"),
                env={"hoghunter.maintain.janitor.retireMinDays": invalid},
            )
            self.assertEqual(lanes.lane_settings(cfg_invalid, Path("/h"), env={}).retire_min_days, 3.0, invalid)


# --------------------------------------------------------------------------- the Vacuum's own re-check


class TestRecheck(unittest.TestCase):
    def setUp(self) -> None:
        self.sb = Sandbox(self)
        self.lane = self.sb.lane("claude-ok")

    def removable(self, rows=None, runner=None, keep=NEVER, **report_over):
        rows = rows if rows is not None else [self.sb.row(self.lane)]
        report = lanes.validate_report(self.sb.report(rows, **report_over), self.sb.settings(), self.sb.home)
        self.assertTrue(report.ok, report.reason)
        return lanes.removable_lanes(report, self.sb.ctx(runner=runner, keep=keep))

    def assert_blocked(self, scan, needle: str, path=None) -> None:
        self.assertEqual(scan.choices, [])
        self.assertIn(needle, refused_reason(scan, path or self.lane))

    def test_nested_lane_is_accepted_and_carries_size_and_command(self) -> None:
        runner = Runner()
        scan = self.removable(runner=runner)
        self.assertEqual(len(scan.choices), 1, scan.refused)
        choice = scan.choices[0]
        self.assertGreater(choice.size_bytes or 0, 0)
        self.assertEqual(choice.command, ["git", "-C", str(self.sb.main), "worktree", "remove", str(self.lane)])
        self.assertIn("PR MERGED #7", choice.reasons)

    def test_a_stuck_lsof_is_not_started_again_and_the_lane_is_left_alone(self) -> None:
        """HH-258: once an lsof this tick started has survived SIGKILL, or the
        host already has three stuck from earlier ticks, the next check would
        only get stuck beside them.  The check fails the way a failed lsof
        always has, so the lane is skipped, and no lsof is started."""
        for stuck_here, on_host in (({"lsof"}, 0), (set(), 3)):
            runner = Runner()
            with patch.object(lanes.budget, "_stuck_executables", stuck_here), \
                 patch.object(lanes.budget, "_stuck_on_host", {"lsof": on_host}):
                scan = self.removable(runner=runner)
            self.assert_blocked(scan, "process check failed: lsof is stuck on a filesystem that is not answering")
            self.assertEqual([c for c in runner.calls if c[0] == "lsof"], [], runner.calls)

    def test_configured_retention_controls_actual_retirement_boundary(self) -> None:
        settings = self.sb.settings(retire_min_days=3)
        ctx = lanes.LaneContext(self.sb.home, NEVER, settings, Runner())
        exact = self.sb.row(self.lane, lane_age_days=3.0, idle_days=3.0)
        report = lanes.validate_report(self.sb.report([exact], cleaner_min_days=3), settings, self.sb.home)
        self.assertEqual(len(lanes.removable_lanes(report, ctx).choices), 1)
        too_young = self.sb.row(self.lane, lane_age_days=2.99, idle_days=3.0)
        report = lanes.validate_report(self.sb.report([too_young], cleaner_min_days=3), settings, self.sb.home)
        self.assert_blocked(lanes.removable_lanes(report, ctx), "lane_age_days")

    def test_ignored_env_file_blocks(self) -> None:
        (self.lane / ".env").write_text("LOCAL_ONLY=1\n", encoding="utf-8")
        self.assert_blocked(self.removable(), "ignored local state")

    def test_ignored_database_file_blocks(self) -> None:
        (self.lane / "data").mkdir()
        (self.lane / "data" / "app.db").write_bytes(b"sqlite")
        self.assert_blocked(self.removable(), "ignored local state: data/")

    def test_ignored_data_dir_blocks_even_beside_regenerable_dirs(self) -> None:
        (self.lane / "node_modules").mkdir()
        (self.lane / "node_modules" / "pkg.js").write_text("x\n", encoding="utf-8")
        (self.lane / "data").mkdir()
        (self.lane / "data" / "keep.txt").write_text("x\n", encoding="utf-8")
        self.assert_blocked(self.removable(), "data/")

    def test_regenerable_ignored_dirs_do_not_block(self) -> None:
        (self.lane / "node_modules").mkdir()
        (self.lane / "node_modules" / "pkg.js").write_text("x\n", encoding="utf-8")
        (self.lane / "dist").mkdir()
        (self.lane / "dist" / "out.js").write_text("x\n", encoding="utf-8")
        scan = self.removable()
        self.assertEqual(len(scan.choices), 1, scan.refused)

    def test_untracked_file_blocks(self) -> None:
        (self.lane / "notes.txt").write_text("scratch\n", encoding="utf-8")
        self.assert_blocked(self.removable(), "untracked files: notes.txt")

    def test_untracked_regenerable_dir_still_blocks_removal(self) -> None:
        (self.lane / ".next").mkdir()
        (self.lane / ".next" / "cache").write_text("x\n", encoding="utf-8")
        self.assert_blocked(self.removable(), "untracked")

    def test_tracked_change_blocks(self) -> None:
        (self.lane / "README.md").write_text("changed\n", encoding="utf-8")
        self.assert_blocked(self.removable(), "tracked changes")

    def test_unpushed_commit_on_a_detached_head_blocks(self) -> None:
        self.sb.commit(self.lane)
        self.sb.git(self.lane, "checkout", "-q", "--detach")
        # The report is built AFTER the commit, so its head sha matches: only the unpushed rule can refuse.
        # On a detached HEAD no branch ref keeps the commit once the lane is gone.
        row = self.sb.row(self.lane, branch=None)
        self.assert_blocked(self.removable([row]), "unpushed commits: 1 on a detached HEAD")

    def test_unpushed_commit_without_merged_evidence_blocks(self) -> None:
        # The report gate already demands MERGED; the live rule refuses on its own as well.
        self.sb.commit(self.lane)
        for state in ("OPEN", "CLOSED"):
            why = lanes.recheck_for_removal(str(self.lane), self.sb.row(self.lane, pr_state=state), self.sb.ctx())[1]
            self.assertEqual(why, "unpushed commits: 1", state)

    def test_unpushed_commits_on_the_reported_branch_are_accepted_with_a_note(self) -> None:
        # A squash-merged lane whose remote branch was pruned: the doctor's MERGED PR covers this head.
        self.sb.commit(self.lane)
        scan = self.removable()
        self.assertEqual(len(scan.choices), 1, scan.refused)
        self.assertIn(f"1 unpushed, kept by branch {self.sb.branch(self.lane)} and PR #7 head", scan.choices[0].reasons)
        self.assertNotIn("0 unpushed", scan.choices[0].reasons)

    def _head_log(self):
        return Path(self.sb.git(self.lane, "rev-parse", "--absolute-git-dir")) / "logs" / "HEAD"

    def _abandon_commit(self):
        branch = self.sb.branch(self.lane)
        self.sb.git(self.lane, "checkout", "-q", "--detach")
        self.sb.commit(self.lane, "unpublished.txt")
        orphan = self.sb.head(self.lane)
        self.sb.git(self.lane, "checkout", "-q", branch)
        return orphan

    def test_returning_to_the_merged_tip_does_not_cover_a_detached_commit(self) -> None:
        orphan = self._abandon_commit()
        self.assert_blocked(self.removable(), "HEAD reflog contains work")
        # A detached HEAD in another temporary worktree is not a lasting reference.
        sibling = self.lane.parent / "review-copy"
        self.sb.git(self.sb.main, "worktree", "add", "-q", "--detach", str(sibling), orphan)
        self.assert_blocked(self.removable(), "HEAD reflog contains work")
        self.sb.commit(sibling, "descendant.txt")
        self.sb.git(sibling, "tag", "-a", "saved", "-m", "preserved")
        self.assertEqual(len(self.removable().choices), 1)

    def test_first_old_oid_counts_even_when_the_earlier_records_expired(self) -> None:
        orphan = self._abandon_commit()
        log = self._head_log()
        last = log.read_bytes().splitlines(keepends=True)[-1]
        self.assertTrue(last.startswith(orphan.encode() + b" "))
        log.write_bytes(last)
        self.assert_blocked(self.removable(), "HEAD reflog contains work")
        self.sb.git(self.lane, "branch", "recovered", orphan)
        self.assertEqual(len(self.removable().choices), 1)

    def test_replace_ref_cannot_supply_history_for_an_unpublished_revision(self) -> None:
        orphan = self._abandon_commit()
        # A local replacement makes the tip look like a descendant of the abandoned work.
        tree = self.sb.git(self.lane, "rev-parse", "HEAD^{tree}")
        replacement = self.sb.git(self.lane, "commit-tree", tree, "-p", orphan, "-m", "synthetic history")
        self.sb.git(self.lane, "replace", "HEAD", replacement)
        self.sb.git(self.lane, "merge-base", "--is-ancestor", orphan, "HEAD")
        self.assert_blocked(self.removable(), "HEAD reflog contains work")

    def test_incomplete_or_indirect_reflog_cannot_authorize_removal(self) -> None:
        log = self._head_log()
        original = log.read_bytes()
        for bad in (b"", original[:-1], b"bad record\n" + original,
                    b"X" * (lanes._REFLOG_BYTES + 1), original.replace(b" ", b"\t", 1)):
            with self.subTest(length=len(bad)):
                log.write_bytes(bad)
                self.assert_blocked(self.removable(), "HEAD reflog")
        log.unlink()
        self.assert_blocked(self.removable(), "HEAD reflog")
        saved = log.with_name("saved")
        saved.write_bytes(original)
        log.symlink_to(saved)
        self.assert_blocked(self.removable(), "HEAD reflog")
        log.unlink()
        os.mkfifo(log)
        self.assert_blocked(self.removable(), "HEAD reflog")

    def test_reflog_missing_object_and_revision_limit_hold_the_lane(self) -> None:
        log = self._head_log()
        original = log.read_bytes()
        row = original.splitlines(keepends=True)[0]
        log.write_bytes(b"f" * 40 + row[40:] + original)
        self.assert_blocked(self.removable(), "HEAD reflog coverage")
        log.write_bytes(b"".join(f"{n:040x}".encode() + row[40:]
                                 for n in range(lanes._REFLOG_IDS + 1)) + original)
        self.assert_blocked(self.removable(), "too many revisions")

    def test_reflog_replaced_during_coverage_is_refused(self) -> None:
        log = self._head_log()

        class Replaced(Runner):
            def __call__(self, argv, **kwargs):
                if "--max-count=1" in argv and "--branches" in argv:
                    clone = log.with_name("copy")
                    clone.write_bytes(log.read_bytes())
                    clone.replace(log)
                return super().__call__(argv, **kwargs)

        self.assert_blocked(self.removable(runner=Replaced()), "HEAD reflog changed")

    def test_pushed_lane_says_zero_unpushed(self) -> None:
        self.assertIn("0 unpushed", self.removable().choices[0].reasons)

    def test_branch_name_reused_with_a_different_head_sha_is_refused(self) -> None:
        # Squash-merge, delete the branch, reuse the name: the doctor's PR evidence is for the OLD head sha.
        stale = self.sb.row(self.lane, head_sha=SHA_A)
        self.assert_blocked(self.removable([stale]), "HEAD moved since the doctor report")

    def test_new_pushed_commit_after_the_report_is_refused(self) -> None:
        row = self.sb.row(self.lane)
        self.sb.commit(self.lane, "later.txt")
        self.sb.push(self.lane)
        self.assert_blocked(self.removable([row]), "HEAD moved")

    def test_branch_switched_after_the_report_is_refused(self) -> None:
        row = self.sb.row(self.lane)
        self.sb.git(self.lane, "checkout", "-q", "-b", "claude/other")
        self.sb.push(self.lane)
        self.assert_blocked(self.removable([row]), "branch changed")

    def test_keep_marker_on_disk_blocks(self) -> None:
        (self.lane / ".janitor-keep").write_text("", encoding="utf-8")
        scan = self.removable()
        self.assertEqual(scan.choices, [])
        # Either gate may fire first (a marker is also an untracked file); the marker must name itself.
        self.assertIn("keep marker", refused_reason(scan, self.lane))

    def test_keep_marker_in_report_blocks(self) -> None:
        self.assert_blocked(self.removable([self.sb.row(self.lane, janitor_keep=True)]), "keep marker")

    def test_keep_regex_blocks(self) -> None:
        keep = re.compile(re.escape(str(self.sb.lanes_root)) + r"/claude-ok$")
        self.assert_blocked(self.removable(keep=keep), "keep list")

    def test_full_clone_is_not_a_linked_worktree(self) -> None:
        clone = self.sb.home / "apps" / "lanes" / "hoghunter" / "claude-clone"
        self.sb.git(self.sb.root, "clone", "-q", str(self.sb.main), str(clone))
        row = self.sb.row(clone, kind="FULL-CLONE", branch="main")
        self.assert_blocked(self.removable([row]), "not a linked worktree", clone)
        # A report that wrongly calls it a linked worktree is caught by the Vacuum's own look at .git.
        lie = self.sb.row(clone, branch="main")
        self.assert_blocked(self.removable([lie]), "not a linked worktree (.git is not a file)", clone)

    def test_unregistered_lane_is_refused(self) -> None:
        row = self.sb.row(self.lane, registered=False)
        self.assert_blocked(self.removable([row]), "not registered")

    def test_locations_that_are_not_lanes_are_refused_even_when_listed(self) -> None:
        for klass in ("FORBIDDEN_TMP", "FORBIDDEN_CODE_TOPLEVEL", "UNSANCTIONED", "INTEGRATION_TREE", "SOMETHING_NEW", None):
            scan = self.removable([self.sb.row(self.lane, location_class=klass)])
            self.assertEqual(scan.choices, [], klass)
            self.assertIn("not a lane location", refused_reason(scan, self.lane))
        self.assertTrue(self.lane.exists())

    def test_every_lane_like_class_is_accepted(self) -> None:
        for klass in ("LANE_NESTED", "LANE_FLAT_LEGACY", "LANE_FLAT", "REVIEW", "MANAGED"):
            scan = self.removable([self.sb.row(self.lane, location_class=klass)])
            self.assertEqual(len(scan.choices), 1, (klass, scan.refused))

    def test_path_outside_home_is_refused_even_with_a_lane_class(self) -> None:
        outside = Path(os.path.realpath(tempfile.mkdtemp(prefix="hhoutside-")))
        self.addCleanup(shutil.rmtree, str(outside), True)
        path = outside / "claude-out"
        self.sb.git(self.sb.main, "worktree", "add", "-q", "-b", "claude/out", str(path))
        scan = self.removable([self.sb.row(path)])
        self.assertEqual(scan.choices, [])
        self.assertIn("outside the home directory", refused_reason(scan, path))

    def test_symlinked_path_is_refused(self) -> None:
        link = self.sb.lanes_root / "linked"
        link.symlink_to(self.lane)
        row = self.sb.row(self.lane, realpath=str(link), path=str(link))
        scan = self.removable([row])
        self.assertEqual(scan.choices, [])
        # The lane itself is a symlink, so it is not a plain directory.  The
        # guard that used to catch it (the path resolving elsewhere) now
        # compares the two resolved forms, and both point at the same place.
        self.assertIn("not a plain directory", refused_reason(scan, link))

    def test_lane_behind_a_symlinked_parent_is_not_refused(self) -> None:
        """The fleet keeps its lanes under a per-repository root in the home
        directory, behind a symlink, and the doctor reports that spelling without
        resolving it.  Such a lane must still be removable, or every lane on
        the external drive is stuck for good."""
        external = Path(os.path.realpath(tempfile.mkdtemp(prefix="hhexternal-")))
        self.addCleanup(shutil.rmtree, str(external), True)
        link = self.sb.lanes_root / "external"
        link.symlink_to(external)
        lane = link / "claude-external"
        self.sb.git(self.sb.main, "worktree", "add", "-q", "-b", "claude/external", str(lane))
        self.sb.push(lane)
        # The doctor reports the symlinked spelling, not the real one.
        row = self.sb.row(lane, realpath=str(lane), path=str(lane))
        scan = self.removable([row])
        self.assertEqual(len(scan.choices), 1, scan.refused)
        self.assertEqual(scan.choices[0].path, str(lane))

    def test_a_lane_that_moved_to_another_repository_is_still_refused(self) -> None:
        """The point of the guard: the lane must still belong to the repository
        the doctor saw, whatever a symlinked parent does."""
        row = self.sb.row(self.lane, parent_repo=str(self.sb.root / "some-other-repo"))
        scan = self.removable([row])
        self.assertEqual(scan.choices, [])
        self.assertIn("different repository", refused_reason(scan, self.lane))

    def test_a_case_only_difference_in_the_repository_is_the_same_repository(self) -> None:
        """The two spellings are recorded independently and the filesystem is
        case-insensitive, so a case-only difference is the same directory."""
        row = self.sb.row(self.lane, parent_repo=str(self.sb.main).swapcase())
        scan = self.removable([row])
        self.assertEqual(len(scan.choices), 1, scan.refused)

    def test_a_report_that_does_not_say_which_repository_refuses(self) -> None:
        """Without the parent repository there is nothing to confirm the lane
        against.  A lane whose own spelling resolves elsewhere cannot be
        confirmed and is refused, the way it was before this change; an
        ordinary lane stays retirable, so an older report cannot make
        retirement a no-op for everything."""
        row = self.sb.row(self.lane)
        del row["parent_repo"]
        scan = self.removable([row])
        self.assertEqual(len(scan.choices), 1, scan.refused)

        external = Path(os.path.realpath(tempfile.mkdtemp(prefix="hhexternal-")))
        self.addCleanup(shutil.rmtree, str(external), True)
        link = self.sb.lanes_root / "external"
        link.symlink_to(external)
        lane = link / "claude-external"
        self.sb.git(self.sb.main, "worktree", "add", "-q", "-b", "claude/external", str(lane))
        self.sb.push(lane)
        row = self.sb.row(lane, realpath=str(lane), path=str(lane))
        del row["parent_repo"]
        scan = self.removable([row])
        self.assertEqual(scan.choices, [], scan.refused)
        self.assertIn("which repository", refused_reason(scan, lane))

    def test_a_symlinked_parent_may_not_redirect_a_lane_into_a_never_touch_folder(self) -> None:
        """Allowing a symlinked parent must not reopen the path the removed
        realpath check used to close: a lane spelled inside the lane root that
        resolves under a protected home folder is still a never-touch location, and
        `git worktree remove` would follow the link and delete it there."""
        bait = self.sb.home / "Documents" / "hoghunter"
        bait.mkdir(parents=True)
        link = self.sb.lanes_root / "redirected"
        link.symlink_to(bait)
        lane = link / "claude-redirected"
        self.sb.git(self.sb.main, "worktree", "add", "-q", "-b", "claude/redirected", str(lane))
        self.sb.push(lane)
        # The doctor reports the lane-root spelling, so the resolved path is the only place the
        # never-touch folder shows up.
        row = self.sb.row(lane, realpath=str(lane), path=str(lane))
        scan = self.removable([row])
        self.assertEqual(scan.choices, [], scan.refused)
        self.assertIn("~/Documents", refused_reason(scan, lane))

    def test_dirty_report_facts_refuse(self) -> None:
        for over, needle in (
            ({"cwd_procs": [123]}, "process is using"),
            ({"cwd_procs": None}, "process is using"),
            ({"active": True}, "process is using"),
            ({"safety": "NEEDS-REVIEW"}, "safety"),
            ({"pr_state": "OPEN"}, "no merged-PR evidence"),
            ({"pr_state": "NONE"}, "no merged-PR evidence"),
            ({"pr_state": "BEYOND-MERGED"}, "no merged-PR evidence"),
            # Everything else about the row passes, as the doctor lists it:  exact head, clean, old, idle.
            ({"pr_state": "CLOSED"}, "PR #7 was closed without merging; held for the owner"),
            ({"pr_state": "CLOSED", "pr_number": None}, "the PR was closed without merging; held for the owner"),
            ({"idle_days": 1.0}, "idle_days"),
            ({"lane_age_days": 1.0}, "lane_age_days"),
            ({"idle_days": None}, "idle_days"),
            ({"read_errors": ["status: timeout"]}, "could not read"),
            ({"tool_cache": True}, "tool cache"),
            ({"head_sha": None}, "head sha"),
            ({"owner_repo": ""}, "owner repository"),
        ):
            scan = self.removable([self.sb.row(self.lane, **over)])
            self.assertEqual(scan.choices, [], over)
            self.assertIn(needle, refused_reason(scan, self.lane), over)

    def test_fresh_clean_zero_ahead_lane_is_not_safe(self) -> None:
        # A new lane that is clean and fully pushed, with no merged PR: the doctor would not list it, and
        # even if a report did, the Vacuum refuses without merged-PR evidence and the age floor.
        row = self.sb.row(self.lane, pr_state="NONE", lane_age_days=0.2, idle_days=0.1, safety="NEEDS-REVIEW")
        scan = self.removable([row])
        self.assertEqual(scan.choices, [])

    def test_process_in_the_lane_blocks(self) -> None:
        scan = self.removable(runner=Runner(lsof_paths=["/", str(self.lane / "src")]))
        self.assert_blocked(scan, "working directory")

    def test_lsof_failure_blocks_everything(self) -> None:
        for runner in (Runner(lsof_rc=2), Runner(lsof_paths=[], lsof_rc=0)):
            scan = self.removable(runner=runner)
            self.assert_blocked(scan, "process check failed")

    def test_pgrep_error_blocks(self) -> None:
        for rc in (2, 3):
            self.assert_blocked(self.removable(runner=Runner(pgrep_rc=rc)), "treated as busy")

    def test_pgrep_match_blocks(self) -> None:
        self.assert_blocked(self.removable(runner=Runner(pgrep_rc=0)), "running process")

    def test_branch_checked_out_in_another_worktree_blocks(self) -> None:
        other = self.sb.root / "second-copy"
        self.sb.git(self.sb.main, "worktree", "add", "-q", "--force", str(other), self.sb.branch(self.lane))
        self.assert_blocked(self.removable(), "also checked out")

    def test_locked_worktree_blocks(self) -> None:
        self.sb.git(self.sb.main, "worktree", "lock", str(self.lane))
        self.assert_blocked(self.removable(), "locked")

    def test_status_that_cannot_be_read_blocks(self) -> None:
        class BrokenStatus(Runner):
            def __call__(self, argv, **kwargs):
                if "status" in argv:
                    return subprocess.CompletedProcess(argv, 128, "", "fatal")
                return super().__call__(argv, **kwargs)

        self.assert_blocked(self.removable(runner=BrokenStatus()), "status")

    def test_timeout_in_any_git_call_blocks(self) -> None:
        class Slow(Runner):
            def __call__(self, argv, **kwargs):
                if "rev-list" in argv:
                    raise subprocess.TimeoutExpired(argv, 1)
                return super().__call__(argv, **kwargs)

        self.assert_blocked(self.removable(runner=Slow()), "timed out")

    def test_duplicate_candidates_are_planned_once(self) -> None:
        row = self.sb.row(self.lane)
        scan = self.removable([row], candidates=[row["realpath"], row["realpath"]])
        self.assertEqual(len(scan.choices), 1)


# --------------------------------------------------------------------------- removal (janitor)


class TestRetire(unittest.TestCase):
    def setUp(self) -> None:
        self.sb = Sandbox(self)
        self.cfg = self.sb.cfg()

    def doctor(self, rows, **top):
        return doctor_returning(self.sb.report(rows, **top))

    def retire(self, rows, runner=None, dry_run=False, **top):
        runner = runner or Runner()
        outcome = retire_worktrees(
            self.cfg,
            self.sb.home,
            runner,
            dry_run=dry_run,
            doctor_runner=self.doctor(rows, **top),
            data_dir=Path(self.cfg["data_dir"]),
        )
        return outcome, runner

    def test_nested_lane_is_removed_with_git_worktree_remove_and_never_force(self) -> None:
        lane = self.sb.lane("claude-nested")
        (lane / "node_modules").mkdir()
        (lane / "node_modules" / "pkg.js").write_text("x\n", encoding="utf-8")
        outcome, runner = self.retire([self.sb.row(lane)])
        self.assertEqual(outcome.retired, 1, outcome.detail)
        self.assertFalse(lane.exists())
        self.assertNotIn(str(lane), self.sb.git(self.sb.main, "worktree", "list", "--porcelain"))
        self.assertEqual(runner.removals(), [["git", "-C", str(self.sb.main), "worktree", "remove", str(lane)]])
        for argv in runner.calls:
            if argv[0] != "git":
                continue
            self.assertNotIn("--force", argv)
            self.assertNotIn("-f", argv)
            self.assertFalse(any(part.startswith("-") and not part.startswith("--") and "f" in part[1:] for part in argv), argv)
        self.assertGreater(outcome.bytes_freed, 0)
        self.assertIn(shlex.join(["git", "-C", str(self.sb.main), "worktree", "remove", str(lane)]), outcome.detail)

    def test_lane_with_unpushed_commits_on_its_merged_branch_is_removed_and_the_branch_keeps_them(self) -> None:
        lane = self.sb.lane("claude-squashed")
        self.sb.commit(lane)  # not under any remote ref, like a squash-merged branch whose remote ref was pruned
        head, branch = self.sb.head(lane), self.sb.branch(lane)
        outcome, runner = self.retire([self.sb.row(lane)])
        self.assertEqual(outcome.retired, 1, outcome.detail)
        self.assertFalse(lane.exists())
        self.assertEqual(runner.removals(), [["git", "-C", str(self.sb.main), "worktree", "remove", str(lane)]])
        # The proof the commits survive: the branch ref still names the removed lane's HEAD.
        self.assertEqual(self.sb.git(self.sb.main, "rev-parse", f"refs/heads/{branch}"), head)
        entry = json.loads((Path(self.cfg["data_dir"]) / lanes.ACTION_LOG_NAME).read_text(encoding="utf-8").splitlines()[-1])
        self.assertIn(f"1 unpushed, kept by branch {branch} and PR #7 head", entry["reasons"])

    def test_action_log_records_size_and_exact_command(self) -> None:
        lane = self.sb.lane("claude-logged")
        self.retire([self.sb.row(lane)])
        lines = (Path(self.cfg["data_dir"]) / lanes.ACTION_LOG_NAME).read_text(encoding="utf-8").splitlines()
        entry = json.loads(lines[-1])
        self.assertEqual(entry["action"], "retired")
        self.assertEqual(entry["path"], str(lane))
        self.assertGreater(entry["size_bytes"], 0)
        self.assertEqual(entry["command"], shlex.join(["git", "-C", str(self.sb.main), "worktree", "remove", str(lane)]))
        self.assertEqual(entry["step_id"], "janitor_worktree_retire")

    def test_dry_run_removes_nothing_and_prints_a_plan(self) -> None:
        lane = self.sb.lane("claude-dry")
        outcome, runner = self.retire([self.sb.row(lane)], dry_run=True)
        self.assertTrue(lane.exists())
        self.assertEqual(outcome.retired, 0)
        self.assertEqual(runner.removals(), [])
        self.assertFalse((Path(self.cfg["data_dir"]) / lanes.ACTION_LOG_NAME).exists())
        self.assertEqual([a["action"] for a in outcome.actions], ["would-retire"])
        action = outcome.actions[0]
        self.assertEqual(action["path"], str(lane))
        self.assertGreater(action["size_bytes"], 0)
        self.assertIn("worktree remove", action["command"])
        self.assertNotIn("--force", action["command"])
        self.assertIn("would-retire", outcome.detail)

    def test_plan_function_never_removes_and_reports_refusals(self) -> None:
        good = self.sb.lane("claude-good")
        bad = self.sb.lane("claude-bad")
        (bad / ".env").write_text("LOCAL_ONLY=1\n", encoding="utf-8")
        plan = plan_retire_worktrees(
            self.cfg, self.sb.home, Runner(), doctor_runner=self.doctor([self.sb.row(good), self.sb.row(bad)]), dry_run=True
        )
        self.assertTrue(plan.ok)
        self.assertTrue(plan.dry_run)
        self.assertEqual([c.path for c in plan.choices], [str(good)])
        self.assertEqual([r["path"] for r in plan.refused], [str(bad)])
        self.assertTrue(good.exists() and bad.exists())
        self.assertEqual(json.loads(json.dumps(plan.as_dict()))["candidates"][0]["path"], str(good))

    def test_every_run_names_the_lanes_held_for_the_owner(self) -> None:
        closed = self.sb.lane("claude-closed")
        held = f"{closed}: PR #7 was closed without merging; held for the owner to decide"
        rows = [self.sb.row(closed, pr_state="CLOSED")]
        outcome, _ = self.retire(rows)
        self.assertEqual((outcome.retired, outcome.detail), (0, f"no lanes eligible (1 refused); {held}"))
        merged = self.sb.lane("claude-merged")
        outcome, _ = self.retire(rows + [self.sb.row(merged)])
        self.assertEqual(outcome.retired, 1, outcome.detail)
        self.assertTrue(outcome.detail.startswith(f"retired {merged}"), outcome.detail)
        self.assertTrue(outcome.detail.endswith(held), outcome.detail)
        self.assertTrue(closed.exists())

    def test_held_lanes_past_the_third_are_counted_and_other_refusals_are_not_named(self) -> None:
        refused = [{"path": f"/lanes/{i}", "reason": f"PR #{i} was closed without merging; {lanes.HELD_FOR_OWNER}", "held": True} for i in range(5)]
        note = janitor._held_note(refused + [{"path": "/lanes/other", "reason": "a process is using it"}])
        self.assertTrue(note.endswith("; and 2 more"), note)
        self.assertIn("/lanes/2: PR #2", note)
        self.assertNotIn("/lanes/3", note)
        self.assertNotIn("other", note)
        self.assertEqual(janitor._held_note([{"path": "/lanes/other", "reason": "a process is using it"}]), "")

    def test_a_refusal_that_only_quotes_the_held_words_is_not_named_as_held(self) -> None:
        # Another refusal can carry a path, and a path can hold any words (PR 497 review).
        closed, outer = self.sb.lane("claude-closed"), self.sb.lane("claude-outer")
        inner = outer / f"x; {lanes.HELD_FOR_OWNER}"
        inner.mkdir()
        rows = [self.sb.row(closed, pr_state="CLOSED"), self.sb.row(outer), self.sb.row(inner)]
        text = self.sb.report(rows, candidates=[str(closed), str(outer)])
        rep = lanes.load_report(self.sb.settings(), self.sb.home, doctor_returning(text, 0, None), time.time)
        scan = lanes.removable_lanes(rep, self.sb.ctx())
        self.assertEqual({r["path"]: r.get("held") for r in scan.refused}, {str(closed): True, str(outer): None})
        self.assertIn(lanes.HELD_FOR_OWNER, next(r["reason"] for r in scan.refused if r["path"] == str(outer)))
        self.assertNotIn("claude-outer", janitor._held_note(scan.refused))

    def test_long_held_paths_do_not_push_the_reason_past_its_limit(self) -> None:
        why = f"PR #7 was closed without merging; {lanes.HELD_FOR_OWNER}"
        refused = [{"path": f"/lanes/{i}" + "x" * 150, "reason": why, "held": True} for i in range(3)]
        note = janitor._held_note(refused)
        self.assertLessEqual(len(note), janitor.DETAIL_LIMIT // 2 + len("; and 2 more"))
        self.assertTrue(note.startswith(refused[0]["path"]) and note.endswith("; and 2 more"), note)
        parts = [f"retired /lanes/done-{i} (1.0 MB) via git worktree remove" for i in range(20)]
        detail = f"{janitor._clip(parts, janitor.DETAIL_LIMIT - len(note))}; {note}"
        self.assertLessEqual(len(detail), janitor.DETAIL_LIMIT + len("; ... (+20 more, see )") + len(lanes.ACTION_LOG_NAME))
        self.assertIn(f"more, see {lanes.ACTION_LOG_NAME})", detail)

    def test_failed_removal_is_logged_and_the_run_carries_on(self) -> None:
        first = self.sb.lane("claude-first")
        second = self.sb.lane("claude-second")
        runner = Runner(fail_remove={str(first)})
        outcome, _ = self.retire([self.sb.row(first), self.sb.row(second)], runner=runner)
        self.assertEqual(outcome.retired, 1, outcome.detail)
        self.assertTrue(first.exists())
        self.assertFalse(second.exists())
        self.assertIn(f"failed {first}", outcome.detail)
        self.assertEqual([a["action"] for a in outcome.actions], ["failed", "retired"])

    def test_apply_holds_a_reset_commit_even_when_head_matches_the_plan(self) -> None:
        lane = self.sb.lane("claude-reset")
        head = self.sb.head(lane)
        plan = plan_retire_worktrees(self.cfg, self.sb.home, Runner(), doctor_runner=self.doctor([self.sb.row(lane)]))
        self.assertEqual(len(plan.choices), 1)
        self.sb.commit(lane, "new-work.txt")
        self.sb.git(lane, "reset", "--hard", head)
        runner = Runner()
        outcome = apply_retire_worktrees(plan, self.cfg, self.sb.home, runner, data_dir=Path(self.cfg["data_dir"]))
        self.assertEqual(outcome.retired, 0)
        self.assertEqual(runner.removals(), [])
        self.assertTrue(lane.exists())
        self.assertIn("HEAD reflog contains work", outcome.detail)
        self.assertNotIn("new-work.txt", outcome.detail)

    def test_lane_that_became_dirty_after_planning_is_skipped(self) -> None:
        lane = self.sb.lane("claude-late")
        plan = plan_retire_worktrees(self.cfg, self.sb.home, Runner(), doctor_runner=self.doctor([self.sb.row(lane)]))
        self.assertEqual(len(plan.choices), 1)
        (lane / ".env").write_text("LOCAL_ONLY=1\n", encoding="utf-8")
        runner = Runner()
        outcome = apply_retire_worktrees(plan, self.cfg, self.sb.home, runner, data_dir=Path(self.cfg["data_dir"]))
        self.assertEqual(outcome.retired, 0)
        self.assertTrue(lane.exists())
        self.assertEqual(runner.removals(), [])
        self.assertIn("skipped", outcome.detail)
        self.assertIn("ignored local state", outcome.detail)

    def test_unusable_doctor_removes_nothing(self) -> None:
        lane = self.sb.lane("claude-nodoc")
        outcome, runner = self.retire([self.sb.row(lane)], schema=1)
        self.assertEqual(outcome.retired, 0)
        self.assertTrue(lane.exists())
        self.assertEqual(runner.removals(), [])
        self.assertIn("lane doctor unusable", outcome.detail)

    def test_retirement_can_be_switched_off(self) -> None:
        lane = self.sb.lane("claude-off")
        self.cfg["janitor"]["reap_worktrees"] = False
        outcome, runner = self.retire([self.sb.row(lane)])
        self.assertEqual(outcome.detail, "worktree retirement disabled")
        self.assertTrue(lane.exists())

    def test_long_detail_never_cuts_a_note_in_half(self) -> None:
        from vacuum import janitor

        first = "retired /a (1.0 MB) via " + "x" * 700
        notes = [first] + [f"retired /lane-{i} (1.0 MB) via git worktree remove /lane-{i}" for i in range(40)]
        text = janitor._clip(notes)
        self.assertTrue(text.startswith(first))
        self.assertIn("more, see " + lanes.ACTION_LOG_NAME, text)
        self.assertLess(len(text), len(first) + 100)
        self.assertEqual(janitor._clip(["a", "b", "c"]), "a; b; c")

    def test_force_is_refused_by_the_argv_builder(self) -> None:
        for bad in (["git", "worktree", "remove", "--force", "x"], ["git", "worktree", "remove", "-f", "x"], ["git", "-fC", "x"]):
            with self.assertRaises(ValueError):
                lanes.assert_no_force(bad)
        self.assertEqual(
            lanes.removal_argv("/r", "/r/lane"), ["git", "-C", "/r", "worktree", "remove", "/r/lane"]
        )

    def test_invalid_keep_regex_raises_for_the_engine_to_record(self) -> None:
        self.cfg["keep_worktree_regex"] = "[invalid"
        with self.assertRaises(re.error):
            plan_retire_worktrees(self.cfg, self.sb.home, Runner(), doctor_runner=self.doctor([]))


# --------------------------------------------------------------------------- status parsing


class TestParseStatus(unittest.TestCase):
    def parse(self, *entries: str):
        return lanes.parse_status("\0".join(entries) + "\0")

    def test_regenerable_ignored_dirs(self) -> None:
        scan = self.parse("!! node_modules/", "!! packages/web/.next/", "!! .pytest_cache/", "!! DerivedData/")
        self.assertEqual(scan.removal_blocker(), "")
        self.assertEqual(scan.regen_ignored, ["node_modules", "packages/web/.next", ".pytest_cache", "DerivedData"])

    def test_anything_else_blocks(self) -> None:
        # "!! foo.pyc" used to be on this list; the doctor calls *.pyc regenerable, so it no longer blocks
        # removal (see test_removal_only_entries).  "!! build" with no slash is a FILE or a link, not a folder.
        for entry in (
            "!! .env",
            "!! data/",
            "!! build",
            "!! app.db",
            "!! secrets/",
            "!! ../x/",
            "!! /abs/dist/",
            "!! ../x.pyc",
            "!! .DS_Store/",
            "!! venv-data/",
            "!! build/app.db",
        ):
            self.assertNotEqual(self.parse(entry).removal_blocker(), "", entry)

    def test_removal_only_entries(self) -> None:
        entries = (
            "!! .DS_Store",
            "!! pkg/.DS_Store",
            "!! mod.pyc",
            "!! tsconfig.tsbuildinfo",
            "!! .build/",
            "!! venv/",
            "!! .mypy_cache/",
            "!! .ruff_cache/",
            "!! dist-electron/",
        )
        scan = self.parse(*entries)
        self.assertEqual(scan.removal_blocker(), "")
        self.assertEqual(scan.removal_only_dirs, [".build", "venv", ".mypy_cache", ".ruff_cache", "dist-electron"])
        self.assertEqual(scan.removal_only_files, [".DS_Store", "pkg/.DS_Store", "mod.pyc", "tsconfig.tsbuildinfo"])
        # Never deletable by the dependency step.
        self.assertEqual(scan.regen_ignored, [])
        self.assertEqual(scan.removal_walk_dirs(), [".build", "venv", ".mypy_cache", ".ruff_cache", "dist-electron"])

    def test_link_candidates_pass_only_when_verified(self) -> None:
        scan = self.parse("!! node_modules", "!! build")
        self.assertEqual(scan.link_candidates, ["node_modules", "build"])
        self.assertIn("node_modules", scan.removal_blocker())
        self.assertIn("build", scan.removal_blocker(["node_modules"]))
        self.assertEqual(scan.removal_blocker(["node_modules", "build"]), "")

    def test_untracked_and_tracked_changes_block(self) -> None:
        self.assertIn("untracked", self.parse("?? notes.txt").removal_blocker())
        self.assertIn("tracked changes", self.parse(" M README.md").removal_blocker())
        self.assertIn("tracked changes", self.parse("A  new.txt").removal_blocker())
        self.assertIn("tracked changes", self.parse("UU conflict.txt").removal_blocker())

    def test_rename_consumes_its_origin_path(self) -> None:
        scan = self.parse("R  new.txt", "old.txt", "!! node_modules/")
        self.assertEqual(len(scan.tracked_dirty), 1)
        self.assertEqual(scan.regen_ignored, ["node_modules"])

    def test_garbage_blocks(self) -> None:
        self.assertNotEqual(self.parse("x").removal_blocker(), "")

    def test_untracked_dependency_folders_are_deletable_only_for_the_narrow_list(self) -> None:
        scan = self.parse("?? node_modules/", "?? dist/", "?? build/")
        self.assertEqual(scan.regen_untracked, ["node_modules"])
        self.assertEqual(scan.regen_ignored, [])


# --------------------------------------------------------------------------- what git hides (review findings)


class TestNestedRepositories(unittest.TestCase):
    """A clone inside an ignored folder (.venv/src/<pkg> from pip install -e git+..., or one under build/) shows in
    git status only as `!! .venv/`, and git worktree remove or rmtree would take its local-only commits."""

    FOLDERS = (".venv/src/mypkg", "build/vendor-clone")

    def setUp(self) -> None:
        self.sb = Sandbox(self)
        self.sb.ignore(".venv/", "build/", ".build/")
        self.cfg = self.sb.cfg()

    def test_retire_refuses_a_lane_with_a_nested_clone_in_an_ignored_folder(self) -> None:
        for folder in self.FOLDERS:
            lane = self.sb.lane("claude-nest-" + folder.split("/")[0].strip("."))
            nested = nested_clone(lane / folder)
            self.assertEqual(self.sb.git(lane, "status", "--porcelain", "--ignored"), "!! " + folder.split("/")[0] + "/")
            runner = Runner()
            doctor = doctor_returning(self.sb.report([self.sb.row(lane)]))
            plan = plan_retire_worktrees(self.cfg, self.sb.home, runner, doctor_runner=doctor)
            self.assertEqual(plan.choices, [], folder)
            self.assertIn("nested git repository", refused_reason(plan, lane), folder)
            outcome = retire_worktrees(self.cfg, self.sb.home, runner, doctor_runner=doctor)
            self.assertEqual(outcome.retired, 0, folder)
            self.assertEqual(runner.removals(), [], folder)
            self.assertTrue((nested / ".git").is_dir(), folder)

    def test_swiftpm_checkouts_keep_a_lane(self) -> None:
        lane = self.sb.lane("claude-spm")
        nested_clone(lane / ".build" / "checkouts" / "swift-argument-parser")
        plan = plan_retire_worktrees(
            self.cfg, self.sb.home, Runner(), doctor_runner=doctor_returning(self.sb.report([self.sb.row(lane)]))
        )
        self.assertIn("nested git repository", refused_reason(plan, lane))

    def test_another_reported_checkout_inside_the_lane_refuses(self) -> None:
        lane = self.sb.lane("claude-outer")
        inner = lane / "build" / "inner"
        nested_clone(inner)
        rows = [self.sb.row(lane), {"path": str(inner), "realpath": str(inner), "kind": "FULL-CLONE"}]
        report = lanes.validate_report(self.sb.report(rows, candidates=[str(lane)]), self.sb.settings(), self.sb.home)
        scan = lanes.removable_lanes(report, self.sb.ctx())
        self.assertEqual(scan.choices, [])
        self.assertIn("another checkout lives inside it", refused_reason(scan, lane))

    def test_dependency_step_keeps_a_folder_holding_a_nested_clone(self) -> None:
        lane = self.sb.lane("claude-nest-deps")
        nested = [nested_clone(lane / folder) for folder in self.FOLDERS]
        (lane / "node_modules").mkdir()
        (lane / "node_modules" / "pkg.js").write_text("x\n", encoding="utf-8")
        now = time.time() + 3 * 86400
        row = self.sb.row(lane, pr_state="NONE", safety="NEEDS-REVIEW", idle_days=2.0, lane_age_days=2.0)
        report = self.sb.report([row], now=now, candidates=[])

        def engine() -> VacuumEngine:
            return VacuumEngine(self.cfg, self.sb.home, runner=Runner(), doctor_runner=doctor_returning(report), clock=lambda: now)

        dry = engine()
        dry._pressure_apps_deps(dry_run=True)
        refusals = {a["path"]: a["reason"] for a in dry.plan if a["action"] == "refused"}
        for folder in (".venv", "build"):
            self.assertIn("nested git repository", refusals.get(str(lane / folder), ""), (folder, dry.plan))
        self.assertEqual([a["path"] for a in dry.plan if a["action"] == "would-remove-folder"], [str(lane / "node_modules")])

        _freed, reason, status = engine()._pressure_apps_deps(dry_run=False)
        self.assertEqual(status, StepStatus.RAN, reason)
        self.assertFalse((lane / "node_modules").exists())
        for clone in nested:
            self.assertTrue((clone / ".git").is_dir(), clone)
            self.assertTrue((clone / "work.py").exists(), clone)


class TestDerivedDataContents(unittest.TestCase):
    """HH-300: a DerivedData folder that also held a patch, a bundle and screenshots was deleted by its name."""

    def setUp(self) -> None:
        self.sb = Sandbox(self)
        self.sb.ignore("DerivedData/", "node_modules/")
        self.cfg = self.sb.cfg()

    @staticmethod
    def put(folder: Path, *names: str) -> None:
        for name in names:
            path = folder / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("x\n", encoding="utf-8")

    def test_only_what_xcode_writes_may_go(self) -> None:
        root = self.sb.home / "DerivedData"
        self.put(root, "ModuleCache.noindex/m.pcm", "App-abc/Build/Products/a.o", "App-abc/Logs/Test/T.xcresult/Data/d", "App-abc/info.plist")
        self.assertEqual(lanes.derived_data_blocker(str(root)), "")
        for name in ("notes.txt", "FL-90/fl-91.patch", "FL-90/iOS/Build/a.o", "FL-90/TestResults/T.xcresult/Data/d",
                     "FL-90/qa.xcresult/Data/d"):
            self.put(root, name)
            self.assertIn("which is not Xcode's own output", lanes.derived_data_blocker(str(root)), name)
            shutil.rmtree(root / "FL-90", ignore_errors=True)
            (root / "notes.txt").unlink(missing_ok=True)
        self.assertEqual(lanes.derived_data_blocker(str(root)), "")
        (root / "link").symlink_to(self.sb.home)
        self.assertIn("holds link", lanes.derived_data_blocker(str(root)))
        self.assertEqual(lanes.derived_data_blocker(str(root / "App-abc")), "", "only a folder of that name is judged")
        self.assertEqual(lanes.derived_data_blocker(str(self.sb.home / "gone" / "DerivedData")), "")

    def test_what_sits_inside_xcodes_own_folders_is_not_protected(self) -> None:
        """The known limit of the check, written down so nobody relies on more.  HH-301 is to change it."""
        for name in ("App-abc/Logs/Test/T.xcresult/Data/d", "App-abc/Build/qa.xcresult/Data/d", "Build/fix.patch"):
            root = self.sb.home / name.replace("/", "-") / "DerivedData"
            self.put(root, name)
            self.assertEqual(lanes.derived_data_blocker(str(root)), "", name)

    @unittest.skipIf(os.geteuid() == 0, "root reads everything")
    def test_an_unreadable_folder_is_kept(self) -> None:
        root = self.sb.home / "DerivedData"
        self.put(root, "App-abc/Build/a.o")
        (root / "App-abc").chmod(0)
        self.addCleanup((root / "App-abc").chmod, 0o755)
        self.assertIn("what it holds is unknown", lanes.derived_data_blocker(str(root)))

    def test_a_project_folder_that_vanishes_mid_scan_keeps_the_rest(self) -> None:
        """Only a missing DerivedData folder means there is nothing to lose.  One that changes while it is read was
        never fully examined."""
        root = self.sb.home / "DerivedData"
        self.put(root, "App-abc/Build/a.o")
        with patch.object(lanes.os, "listdir", side_effect=FileNotFoundError("gone")):
            why = lanes.derived_data_blocker(str(root))
        self.assertIn("what it holds is unknown", why)

    def test_the_pressure_step_clears_xcode_output_and_keeps_evidence(self) -> None:
        plain, mixed = self.sb.lane("claude-plain"), self.sb.lane("claude-mixed")
        self.put(plain, "DerivedData/App-abc/Build/a.o", "DerivedData/App-abc/info.plist")
        # The tree as it was: the build and its package clones one folder down, the evidence beside them.
        evidence = ("DerivedData/FL-90/fl-91.patch", "DerivedData/FL-90/relay.bundle", "DerivedData/FL-90/sim/final.png",
                    "DerivedData/FL-90/qa.xcresult/Data/d")
        self.put(mixed, "DerivedData/FL-90/iOS/Build/a.o", "DerivedData/FL-90/iOS/info.plist", "node_modules/pkg.js", *evidence)
        nested_clone(mixed / "DerivedData/FL-90/iOS/SourcePackages/checkouts/Sparkle")
        self.assertIn("nested git repository", lanes.deletable_target(str(mixed), "DerivedData")[1])
        shutil.rmtree(mixed / "DerivedData/FL-90/iOS/SourcePackages")  # what the cleanup that day removed
        now = time.time() + 3 * 86400
        rows = [self.sb.row(x, pr_state="NONE", safety="NEEDS-REVIEW", idle_days=2.0, lane_age_days=2.0) for x in (plain, mixed)]
        report = self.sb.report(rows, now=now, candidates=[])

        def engine() -> VacuumEngine:
            return VacuumEngine(self.cfg, self.sb.home, runner=Runner(), doctor_runner=doctor_returning(report), clock=lambda: now)

        dry = engine()
        dry._pressure_apps_deps(dry_run=True)
        refusals = {a["path"]: a["reason"] for a in dry.plan if a["action"] == "refused"}
        self.assertIn("which is not Xcode's own output", refusals.get(str(mixed / "DerivedData"), ""), dry.plan)
        _freed, reason, status = engine()._pressure_apps_deps(dry_run=False)
        self.assertEqual(status, StepStatus.RAN, reason)
        self.assertFalse((plain / "DerivedData").exists())
        self.assertFalse((mixed / "node_modules").exists())
        for name in evidence:
            self.assertTrue((mixed / name).is_file(), name)

    def test_a_merged_lane_with_evidence_in_derived_data_is_not_removed(self) -> None:
        plain, patch, results = (self.sb.lane("claude-" + x) for x in ("plain", "patch", "results"))
        self.put(plain, "DerivedData/App-abc/Build/a.o")
        self.put(patch, "DerivedData/FL-90/fl-91.patch")
        self.put(results, "DerivedData/App-abc/Build/a.o", "DerivedData/App-abc/qa.xcresult/Data/d")
        doctor = doctor_returning(self.sb.report([self.sb.row(x) for x in (plain, patch, results)]))
        plan = plan_retire_worktrees(self.cfg, self.sb.home, Runner(), doctor_runner=doctor)
        self.assertEqual([c.path for c in plan.choices], [str(plain)], plan.refused)
        self.assertIn("FL-90/fl-91.patch, which is not Xcode's own output", refused_reason(plan, patch))
        self.assertIn("App-abc/qa.xcresult, which is not Xcode's own output", refused_reason(plan, results))
        outcome = retire_worktrees(self.cfg, self.sb.home, Runner(), doctor_runner=doctor)
        self.assertEqual((outcome.retired, plain.exists()), (1, False), outcome.detail)
        self.assertTrue((patch / "DerivedData/FL-90/fl-91.patch").is_file())
        self.assertTrue((results / "DerivedData/App-abc/qa.xcresult/Data/d").is_file())


class TestNestedRepoWalker(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(os.path.realpath(tempfile.mkdtemp(prefix="hhwalk-")))
        self.addCleanup(shutil.rmtree, str(self.root), True)

    def test_a_gitfile_or_git_folder_anywhere_below_refuses(self) -> None:
        (self.root / "a" / "b").mkdir(parents=True)
        self.assertEqual(lanes.nested_repo_blocker(str(self.root)), "")
        (self.root / "a" / "b" / ".git").write_text("gitdir: /elsewhere\n", encoding="utf-8")
        self.assertIn("nested git repository", lanes.nested_repo_blocker(str(self.root)))

    def test_symlinks_are_not_followed(self) -> None:
        outside = nested_clone(self.root / "outside")
        inside = self.root / "inside"
        inside.mkdir()
        (inside / "link").symlink_to(outside)
        self.assertEqual(lanes.nested_repo_blocker(str(inside)), "")
        self.assertEqual(lanes.nested_repo_blocker(str(inside / "link")), "")  # a link itself is removed, not entered

    def test_the_cap_refuses(self) -> None:
        for i in range(5):
            (self.root / f"f{i}").write_text("x", encoding="utf-8")
        self.assertIn("more than 3 entries", lanes.nested_repo_blocker(str(self.root), cap=3))
        self.assertEqual(lanes.nested_repo_blocker(str(self.root), cap=10), "")

    def test_missing_folder_has_nothing_to_hide(self) -> None:
        self.assertEqual(lanes.nested_repo_blocker(str(self.root / "gone")), "")

    @unittest.skipIf(hasattr(os, "geteuid") and os.geteuid() == 0, "root reads any folder")
    def test_unreadable_folder_refuses_and_is_never_called_idle(self) -> None:
        locked = self.root / "locked"
        locked.mkdir()
        (locked / "x").write_text("x", encoding="utf-8")
        backdate(self.root, 86400)
        os.chmod(locked, 0)
        self.addCleanup(os.chmod, locked, 0o755)
        self.assertIn("cannot read", lanes.nested_repo_blocker(str(self.root)))
        # The idle check used to skip unreadable folders silently and call the tree idle.
        self.assertTrue(lanes.recently_modified(str(self.root), 3600))
        os.chmod(locked, 0o755)
        self.assertFalse(lanes.recently_modified(str(self.root), 3600))


class TestHiddenIndexFlags(unittest.TestCase):
    """A tracked file marked --skip-worktree or --assume-unchanged can hold edits that git status never shows."""

    def test_hidden_edits_block_removal(self) -> None:
        for flag, tag in (("--skip-worktree", "S"), ("--assume-unchanged", "h")):
            with self.subTest(flag=flag):
                sb = Sandbox(self)
                cfg = sb.cfg()
                lane = sb.lane("claude-hidden")
                (lane / "settings.json").write_text('{"theme": "light"}\n', encoding="utf-8")
                sb.git(lane, "add", "settings.json")
                sb.git(lane, "commit", "-q", "-m", "template")
                sb.push(lane)
                sb.git(lane, "update-index", flag, "settings.json")
                (lane / "settings.json").write_text('{"theme": "dark"}\n', encoding="utf-8")
                self.assertEqual(sb.git(lane, "status", "--porcelain", "--ignored"), "")
                doctor = doctor_returning(sb.report([sb.row(lane)]))
                plan = plan_retire_worktrees(cfg, sb.home, Runner(), doctor_runner=doctor)
                self.assertIn("index flags", refused_reason(plan, lane))
                self.assertIn(f"{tag} settings.json", refused_reason(plan, lane))
                runner = Runner()
                outcome = retire_worktrees(cfg, sb.home, runner, doctor_runner=doctor)
                self.assertEqual((outcome.retired, runner.removals()), (0, []))
                self.assertIn("dark", (lane / "settings.json").read_text(encoding="utf-8"))


class TestProcessPathMatching(unittest.TestCase):
    """pgrep -f takes an extended regular expression, so a lane path with + ( ) $ ? [ { | did not match itself."""

    ODD = ("/h/a+b", "/h/v(2)", "/h/x$y", "/h/q?m", "/h/s[1]", "/h/c{2}", "/h/p|q", "/h/d.e", "/h/^h", "/h/back\\slash", "/h/b]r}")

    def test_escaped_pattern_matches_only_the_literal_path(self) -> None:
        for text in self.ODD:
            pattern = lanes.ere_escape(text)
            self.assertTrue(re.fullmatch(pattern, text), text)
            self.assertIsNone(re.fullmatch(pattern, text + "x"), text)

    def test_control_characters_read_as_busy_without_running_pgrep(self) -> None:
        runner = Runner()
        busy, reason = lanes.path_process_state(runner, "/h/new\nline")
        self.assertTrue(busy)
        self.assertIn("control characters", reason)
        self.assertEqual(runner.calls, [])

    @unittest.skipUnless(shutil.which("pgrep"), "pgrep not installed")
    def test_a_process_naming_a_file_in_an_oddly_named_lane_blocks_removal(self) -> None:
        sb = Sandbox(self)
        for name in ("claude-a+b", "claude-v(2)", "claude-plain"):
            lane = sb.lane(name)
            # cwd elsewhere, so only the command-line search can see it (lsof is scripted to "/").
            proc = subprocess.Popen(
                [sys.executable, "-c", "import time; time.sleep(120)", str(lane / "server.log")],
                cwd="/",
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            self.addCleanup(proc.wait)
            self.addCleanup(proc.kill)
            report = lanes.validate_report(sb.report([sb.row(lane)]), sb.settings(), sb.home)
            runner = PgrepPassthrough()
            scan = lanes.removable_lanes(report, sb.ctx(runner=runner))
            self.assertEqual(scan.choices, [], name)
            self.assertIn("running process mentions this path", refused_reason(scan, lane), name)
            proc.kill()
            proc.wait()
            scan = lanes.removable_lanes(report, sb.ctx(runner=PgrepPassthrough()))
            self.assertEqual([c.path for c in scan.choices], [str(lane)], (name, scan.refused))


class TestDoctorAgreement(unittest.TestCase):
    """The doctor calls more ignored entries regenerable than the dependency step may delete.  Those must not
    block removal (git worktree remove takes them), and the dependency step must still leave them alone."""

    def setUp(self) -> None:
        self.sb = Sandbox(self)
        self.sb.ignore(".DS_Store", ".build/", "venv/", ".mypy_cache/", ".ruff_cache/", "*.pyc", "*.tsbuildinfo", "dist-*/")
        self.cfg = self.sb.cfg()

    def plan(self, lane):
        return plan_retire_worktrees(
            self.cfg, self.sb.home, Runner(), doctor_runner=doctor_returning(self.sb.report([self.sb.row(lane)]))
        )

    def fill(self, lane: Path) -> None:
        (lane / ".DS_Store").write_bytes(b"\0")
        (lane / "mod.pyc").write_bytes(b"\0")
        (lane / "tsconfig.tsbuildinfo").write_text("{}\n", encoding="utf-8")
        for folder in (".build/debug", "venv/lib", ".mypy_cache", ".ruff_cache", "dist-electron"):
            (lane / folder).mkdir(parents=True)
            (lane / folder / "blob").write_text("x\n", encoding="utf-8")

    def test_doctor_regenerable_entries_do_not_block_removal(self) -> None:
        lane = self.sb.lane("claude-regen")
        self.fill(lane)
        plan = self.plan(lane)
        self.assertEqual([c.path for c in plan.choices], [str(lane)], plan.refused)
        outcome = apply_retire_worktrees(plan, self.cfg, self.sb.home, Runner())
        self.assertEqual(outcome.retired, 1, outcome.detail)
        self.assertFalse(lane.exists())

    def test_node_modules_symlink_does_not_block_and_its_target_survives(self) -> None:
        self.sb.ignore("node_modules")  # without the slash, so git ignores the link as well as a folder
        shared = self.sb.root / "shared-node-modules"
        shared.mkdir()
        (shared / "keep.js").write_text("x\n", encoding="utf-8")
        lane = self.sb.lane("claude-link")
        (lane / "node_modules").symlink_to(shared)
        plan = self.plan(lane)
        self.assertEqual(len(plan.choices), 1, plan.refused)
        self.assertEqual(apply_retire_worktrees(plan, self.cfg, self.sb.home, Runner()).retired, 1)
        self.assertTrue((shared / "keep.js").exists())

    def test_an_ignored_plain_file_named_like_a_folder_still_blocks(self) -> None:
        self.sb.ignore("build")
        lane = self.sb.lane("claude-buildfile")
        (lane / "build").write_text("a hand-built binary\n", encoding="utf-8")
        self.assertIn("ignored local state: build", refused_reason(self.plan(lane), lane))

    def test_dependency_step_never_deletes_the_removal_only_entries(self) -> None:
        lane = self.sb.lane("claude-regen-deps")
        self.fill(lane)
        (lane / "node_modules").mkdir()
        (lane / "node_modules" / "pkg.js").write_text("x\n", encoding="utf-8")
        now = time.time() + 3 * 86400
        row = self.sb.row(lane, pr_state="NONE", safety="NEEDS-REVIEW", idle_days=2.0, lane_age_days=2.0)
        engine = VacuumEngine(
            self.cfg,
            self.sb.home,
            runner=Runner(),
            doctor_runner=doctor_returning(self.sb.report([row], now=now, candidates=[])),
            clock=lambda: now,
        )
        _freed, reason, status = engine._pressure_apps_deps(dry_run=False)
        self.assertEqual(status, StepStatus.RAN, reason)
        self.assertFalse((lane / "node_modules").exists())
        for name in (".DS_Store", "mod.pyc", "tsconfig.tsbuildinfo", ".build", "venv", ".mypy_cache", ".ruff_cache", "dist-electron"):
            self.assertTrue((lane / name).exists(), name)


class TestHarnessWorktrees(unittest.TestCase):
    """The dependency step leaves harness-managed worktrees alone, and nothing touches ~/.grok/worktrees."""

    def setUp(self) -> None:
        self.sb = Sandbox(self)
        self.cfg = self.sb.cfg()
        self.now = time.time() + 3 * 86400

    def worktree(self, rel: str) -> Path:
        path = self.sb.home / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        self.sb.git(self.sb.main, "worktree", "add", "-q", "-b", "harness/" + path.name, str(path))
        self.sb.git(path, "commit", "-q", "--allow-empty", "-m", "work")
        self.sb.push(path)
        (path / "node_modules" / "pkg").mkdir(parents=True)
        (path / "node_modules" / "pkg" / "i.js").write_text("x\n", encoding="utf-8")
        return path

    def deps(self, row, dry_run: bool) -> VacuumEngine:
        engine = VacuumEngine(
            self.cfg,
            self.sb.home,
            runner=Runner(),
            doctor_runner=doctor_returning(self.sb.report([row], now=self.now, candidates=[])),
            clock=lambda: self.now,
        )
        engine._pressure_apps_deps(dry_run=dry_run)
        return engine

    def deps_row(self, path: Path, klass: str) -> dict:
        return self.sb.row(path, location_class=klass, pr_state="NONE", safety="NEEDS-REVIEW", idle_days=2.0, lane_age_days=2.0)

    def test_managed_worktrees_are_left_to_their_harness(self) -> None:
        for rel in (".grok/worktrees/session-1", ".codex/worktrees/abc"):
            path = self.worktree(rel)
            row = self.deps_row(path, "MANAGED")
            self.assertEqual([a for a in self.deps(row, True).plan if a["action"] == "would-remove-folder"], [], rel)
            self.deps(row, False)
            self.assertTrue((path / "node_modules" / "pkg" / "i.js").exists(), rel)

    def test_never_touch_folders_refuse_even_with_a_lane_class(self) -> None:
        path = self.worktree(".grok/worktrees/session-2")
        row = self.deps_row(path, "LANE_NESTED")
        refusals = [a["reason"] for a in self.deps(row, True).plan if a["action"] == "refused"]
        self.assertTrue(any("~/.grok/worktrees" in r for r in refusals), refusals)
        self.deps(row, False)
        self.assertTrue((path / "node_modules" / "pkg" / "i.js").exists())
        plan = plan_retire_worktrees(
            self.cfg, self.sb.home, Runner(), doctor_runner=doctor_returning(self.sb.report([self.sb.row(path)]))
        )
        self.assertIn("~/.grok/worktrees", refused_reason(plan, path))


# --------------------------------------------------------------------------- engine steps


def only_step(cfg: dict, step_id: str) -> None:
    for sid in list(cfg["steps"]):
        cfg["steps"][sid] = {"enabled": sid == step_id}


class TestEngineProcessChecks(unittest.TestCase):
    """pgrep and lsof failures read as busy: the step is skipped, with the reason."""

    def engine(self, runner):
        return VacuumEngine(load_config(home=Path(tempfile.gettempdir())), Path(tempfile.gettempdir()), runner=runner)

    def test_pgrep_exit_codes(self) -> None:
        self.assertFalse(self.engine(Runner(pgrep_rc=1))._install_running("npm install"))
        self.assertTrue(self.engine(Runner(pgrep_rc=0))._install_running("npm install"))
        for rc in (2, 3, 127):
            engine = self.engine(Runner(pgrep_rc=rc))
            self.assertTrue(engine._install_running("npm install"), rc)
            self.assertTrue(engine._pgrep_f("/some/path"), rc)
            self.assertIn("treated as busy", engine._busy_reason)

    def test_pgrep_that_cannot_run_is_busy(self) -> None:
        def boom(argv, **kwargs):
            raise FileNotFoundError("pgrep")

        def slow(argv, **kwargs):
            raise subprocess.TimeoutExpired(argv, 3)

        for runner in (boom, slow):
            engine = self.engine(runner)
            self.assertTrue(engine._install_running("npm install"))
            self.assertTrue(engine._pgrep_f("/some/path"))
            self.assertIn("treated as busy", engine._busy_reason)

    def test_install_steps_skip_when_pgrep_errors(self) -> None:
        engine = self.engine(Runner(pgrep_rc=2))
        with patch("vacuum.engine.shutil.which", return_value="/usr/bin/true"), patch(
            "vacuum.engine.work.run_process"
        ) as ran:
            for step in (engine._npm_cache, engine._pnpm_store, engine._brew_cleanup):
                freed, reason, status = step()
                self.assertEqual(status, StepStatus.SKIPPED)
                self.assertIn("pgrep exited 2", reason)
                self.assertEqual(freed, 0)
        ran.assert_not_called()

    def test_install_steps_run_when_pgrep_is_clear(self) -> None:
        engine = self.engine(Runner(pgrep_rc=1))
        with patch("vacuum.engine.shutil.which", return_value="/usr/bin/true"), patch(
            "vacuum.engine.work.run_process"
        ) as ran, patch("vacuum.engine.shutil.rmtree"):
            _freed, _reason, status = engine._pnpm_store()
        self.assertEqual(status, StepStatus.RAN)
        ran.assert_called()

    def test_install_step_reports_a_real_match_plainly(self) -> None:
        engine = self.engine(Runner(pgrep_rc=0))
        with patch("vacuum.engine.shutil.which", return_value="/usr/bin/true"):
            _freed, reason, status = engine._npm_cache()
        self.assertEqual((status, reason), (StepStatus.SKIPPED, "npm install in progress"))


class OnlyMatching(Runner):
    """pgrep reports a match only when its pattern contains `needle`."""

    def __init__(self, needle: str) -> None:
        super().__init__()
        self.needle = needle

    def __call__(self, argv, **kwargs):
        if argv[0] == "pgrep":
            self.calls.append(list(argv))
            return subprocess.CompletedProcess(argv, 0 if self.needle in argv[-1] else 1, "", "")
        return super().__call__(argv, **kwargs)


class ExecutableOnly(Runner):
    """Exact executable matches, independent of command-line text."""

    def __init__(self, names=(), argv_text=(), pgrep_rc=1):
        super().__init__(pgrep_rc=pgrep_rc)
        self.names = set(names)
        self.argv_text = tuple(argv_text)

    def __call__(self, argv, **kwargs):
        if argv[0] == "pgrep":
            self.calls.append(list(argv))
            if len(argv) > 2 and argv[1] == "-x":
                rc = 0 if argv[2] in self.names else self.pgrep_rc
            elif len(argv) > 2 and argv[1] == "-f":
                rc = 0 if any(text in argv[2] for text in self.argv_text) else self.pgrep_rc
            else:
                rc = self.pgrep_rc
            return subprocess.CompletedProcess(argv, rc, "123\n" if rc == 0 else "", "")
        return super().__call__(argv, **kwargs)


class TestLegacyFullSteps(unittest.TestCase):
    """The older `full` steps follow config/reclaim-policy.json: no Xcode cleanup while a build runs, idle gates
    per folder, never `simctl delete unavailable` (it deletes CoreSimulator/Devices), and brew --prune=all."""

    def setUp(self) -> None:
        td = tempfile.mkdtemp(prefix="hhlegacy-")
        self.addCleanup(shutil.rmtree, td, True)
        self.home = Path(os.path.realpath(td))
        self.cfg = load_config(path=self.home / "none.json", home=self.home)
        self.dd = self.home / "Library/Developer/Xcode/DerivedData"
        self.ds = self.home / "Library/Developer/Xcode/iOS DeviceSupport"

    def engine(self, runner=None) -> VacuumEngine:
        return VacuumEngine(self.cfg, self.home, runner=runner or Runner())

    @staticmethod
    def folder(root: Path, name: str, age_seconds: float) -> Path:
        path = root / name
        (path / "sub").mkdir(parents=True)
        (path / "sub" / "x.bin").write_bytes(b"1" * 100)
        if age_seconds:
            backdate(path, age_seconds)
        return path

    def test_derived_data_keeps_a_project_written_recently_and_clears_an_idle_one(self) -> None:
        live = self.folder(self.dd, "Live-abc", 0)
        idle = self.folder(self.dd, "Idle-def", 3 * 3600)
        with patch("vacuum.engine.work.run_process", return_value=ABSENT_XCODE_SETTING):
            freed, reason, status = self.engine()._xcode_derived_data()
        self.assertEqual(status, StepStatus.RAN, reason)
        self.assertTrue(live.exists())
        self.assertFalse(idle.exists())
        self.assertEqual(freed, 100)
        self.assertIn("cleared 1 DerivedData project folder, kept 1", reason)

    def test_derived_data_is_left_alone_while_a_build_runs_or_the_check_fails(self) -> None:
        idle = self.folder(self.dd, "Idle-def", 3 * 3600)
        for runner, needle in (
            (OnlyMatching("xcodebuild"), "xcodebuild is running"),
            (OnlyMatching("clang"), "clang is running"),
            (OnlyMatching("swift-frontend"), "swift-frontend is running"),
            (Runner(pgrep_rc=2), "treated as busy"),
        ):
            with patch("vacuum.engine.work.run_process", return_value=ABSENT_XCODE_SETTING):
                freed, reason, status = self.engine(runner)._xcode_derived_data()
            self.assertEqual((freed, status), (0, StepStatus.SKIPPED), needle)
            self.assertIn(needle, reason)
            self.assertTrue(idle.exists(), needle)

    def test_no_lane_step_touches_any_simulator_folder(self) -> None:
        """Owner directive of Dec 25, 2026 (HH-303): devices were already kept; caches, runtime images and anything
        else under CoreSimulator are the owner's too."""
        home = str(self.home)
        kept = (
            "Library/Developer/CoreSimulator",
            "Library/Developer/CoreSimulator/Devices/Example",
            "Library/Developer/CoreSimulator/Caches/dyld",
            "Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 22.simruntime",
        )
        for rel in kept:
            reason = lanes.never_touch_reason(os.path.join(home, rel), home)
            self.assertIn("under ~/Library/Developer/CoreSimulator", reason, rel)
        self.assertEqual(lanes.never_touch_reason(os.path.join(home, "Library/Developer/Xcode"), home), "")

    def test_the_simulator_cache_step_never_deletes(self) -> None:
        """Owner directive of Dec 25, 2026 (HH-303): Hog Hunter does not delete iOS simulators, caches included.
        The step that emptied CoreSimulator/Caches stays in the catalog and only says why it did nothing."""
        caches = self.home / "Library/Developer/CoreSimulator/Caches/dyld"
        caches.mkdir(parents=True)
        (caches / "sharedCache").write_bytes(b"x" * 16)
        freed, reason, status = self.engine()._core_simulator_caches()
        self.assertEqual((freed, status), (0, StepStatus.SKIPPED), reason)
        self.assertIn("iOS simulator content is never deleted", reason)
        self.assertTrue((caches / "sharedCache").exists())

    def test_the_simulator_steps_are_off_unless_the_owner_turns_one_on(self) -> None:
        """A fresh configuration runs neither simulator step (owner, Dec 25, 2026); either still switches on."""
        self.assertFalse(step_enabled({"steps": {}}, "core_simulator_caches"))
        self.assertFalse(step_enabled({"steps": {}}, "shutdown_simulators"))
        self.assertTrue(step_enabled({"steps": {}}, "npm_cache"), "a step with no simulator in it keeps its default")
        for step_id in ("core_simulator_caches", "shutdown_simulators"):
            self.assertTrue(step_enabled({"steps": {step_id: {"enabled": True}}}, step_id), step_id)

    def test_build_gate_uses_executable_name_not_command_line_arguments(self) -> None:
        fake_helper_args = ExecutableOnly(argv_text=("xcodebuild",))
        engine = self.engine(fake_helper_args)
        self.assertEqual(engine._build_running(), "")
        self.assertTrue(fake_helper_args.calls)
        self.assertEqual(fake_helper_args.calls[0], ["pgrep", "-x", "xcodebuild"])
        self.assertEqual(fake_helper_args.calls[1:], [
            ["pgrep", "-f", "swift-frontend"],
            ["pgrep", "-f", "clang"],
        ])

        running_builder = self.engine(ExecutableOnly(names=("xcodebuild",)))
        self.assertEqual(running_builder._build_running(), "xcodebuild is running")

        failed_check = self.engine(ExecutableOnly(pgrep_rc=2))
        self.assertIn("treated as busy", failed_check._build_running())

    def test_derived_data_keeps_marked_and_linked_folders(self) -> None:
        """The default folder is cleared with the host's own Xcode setting kept out of it, like its sibling tests."""
        kept = self.folder(self.dd, "Kept", 0)
        (kept / ".janitor-keep").write_text("", encoding="utf-8")
        backdate(kept, 3 * 3600)
        outside = self.folder(self.home, "outside", 3 * 3600)
        (self.dd / "Link").symlink_to(outside)
        with patch("vacuum.engine.work.run_process", return_value=ABSENT_XCODE_SETTING):
            self.engine()._xcode_derived_data()
        self.assertTrue(kept.exists())
        self.assertTrue((outside / "sub" / "x.bin").exists())
        self.assertTrue((self.dd / "Link").is_symlink())

    def test_configured_derived_data_path_must_be_a_derived_data_folder(self) -> None:
        """Settings > Maintenance takes a typed path, and the step deletes every idle child of it, so a path
        that is the home folder, a parent of it, or any folder not named DerivedData is refused with the
        reason, and the default folder is not cleaned in its place."""
        idle_in_home = self.folder(self.home, "Projects-idle", 3 * 3600)
        idle_default = self.folder(self.dd, "Idle-def", 3 * 3600)
        documents = self.home / "Documents"
        idle_doc = self.folder(documents, "Old", 3 * 3600)
        for typed in (str(self.home), "~", str(self.home.parent), str(documents), "relative/DerivedData"):
            self.cfg["xcode_derived_data_path"] = typed
            freed, reason, status = self.engine()._xcode_derived_data()
            self.assertEqual((freed, status), (0, StepStatus.SKIPPED), typed)
            self.assertIn("configured DerivedData path refused", reason, typed)
        self.assertTrue(idle_in_home.exists())
        self.assertTrue(idle_default.exists())
        self.assertTrue(idle_doc.exists())

    def test_configured_derived_data_folder_is_cleaned(self) -> None:
        """A path typed in Settings > Maintenance is the owner's own choice of another folder, made for this step,
        and it keeps the step's behavior from before HH-285 while Xcode's setting is known to name another folder,
        or known to name none.  The folder Xcode's setting names is reported."""
        custom = self.home / "Volumes" / "Fast" / "DerivedData"
        default_idle = self.folder(self.dd, "Idle-def", 3 * 3600)
        xcodes = self.home / "Volumes" / "External" / "Excluded" / "Xcode" / "DerivedData"
        xcodes.mkdir(parents=True)
        self.cfg["xcode_derived_data_path"] = str(custom)
        for reported in (
            subprocess.CompletedProcess([], 0, stdout=str(xcodes) + "\n", stderr=""),
            subprocess.CompletedProcess(
                [],
                1,
                stdout="",
                stderr="defaults[1:2] The domain/default pair of (com.apple.dt.Xcode, "
                "IDECustomDerivedDataLocation) does not exist",
            ),
            subprocess.CompletedProcess([], 0, stdout="\n", stderr=""),
        ):
            idle = self.folder(custom, "Idle-ghi", 3 * 3600)
            with patch("vacuum.engine.work.run_process", return_value=reported):
                _freed, reason, status = self.engine()._xcode_derived_data()
            self.assertEqual(status, StepStatus.RAN, reason)
            self.assertFalse(idle.exists(), reported)
        self.assertTrue(default_idle.exists())
        self.assertTrue(xcodes.exists())

    def test_the_setting_folder_is_reported_even_when_it_is_typed_in_settings(self) -> None:
        """The path of the folder Xcode's setting names is the first thing a person would type in Settings >
        Maintenance, and typing it must not switch this step's deleting back on in that folder.  The two are one
        folder on the disk, whatever the spelling (HH-285)."""
        custom = self.home / "Volumes" / "External" / "Excluded" / "Xcode" / "DerivedData"
        idle = self.folder(custom, "App-abc", 3 * 3600)
        parked = self.folder(custom, "Someone-parked-this-here", 3 * 3600)
        self.cfg["xcode_derived_data_path"] = str(custom) + "/../DerivedData"
        reported = subprocess.CompletedProcess([], 0, stdout=str(custom) + "\n", stderr="")
        with patch("vacuum.engine.work.run_process", return_value=reported) as ask:
            freed, reason, status = self.engine()._xcode_derived_data()
        self.assertEqual((freed, status), (0, StepStatus.SKIPPED), reason)
        self.assertIn("left 2 idle of 2 child folders in the folder Xcode's setting names", reason)
        self.assertEqual(ask.call_count, 1)
        for kept in (idle, parked):
            self.assertTrue(kept.exists(), str(kept))

    @staticmethod
    def _look(answer):
        """A patch of the engine's process runner that answers one look at Xcode's setting."""
        if isinstance(answer, subprocess.CompletedProcess):
            return patch("vacuum.engine.work.run_process", return_value=answer)
        return patch("vacuum.engine.work.run_process", side_effect=answer)

    def test_a_typed_folder_is_cleared_only_while_xcodes_setting_is_known(self) -> None:
        """A typed path is cleared by age alone, so it may be cleared only once the step knows it is not the folder
        Xcode's setting names.  A look at the setting that fails or times out, a failure that is not the setting's
        absence, and a setting that is no folder this step may compare with are all unknown, and unknown reports.
        This used to clear, which put the deleting back within reach of that folder for one failed `defaults read`
        (HH-285; Jet's review of the follow-up)."""
        custom = self.home / "Volumes" / "Fast" / "DerivedData"
        custom.mkdir(parents=True)
        alias = self.home / "Volumes" / "Alias"
        alias.symlink_to(custom, target_is_directory=True)
        other_name = self.home / "BuildCache"
        other_name.mkdir()
        self.cfg["xcode_derived_data_path"] = str(custom)
        idle = self.folder(custom, "Idle-abc", 3 * 3600)
        for answer in (
            OSError("defaults is missing"),
            subprocess.TimeoutExpired(["defaults"], 5),
            subprocess.CompletedProcess([], 1, stdout="", stderr=""),
            subprocess.CompletedProcess([], 1, stdout="", stderr="defaults[1:2] some other failure"),
            subprocess.CompletedProcess([], 124, stdout="", stderr=""),
            subprocess.CompletedProcess([], 0, stdout=str(self.home) + "\n", stderr=""),  # the home folder
            subprocess.CompletedProcess([], 0, stdout=str(alias) + "\n", stderr=""),  # this folder, through a link
            subprocess.CompletedProcess([], 0, stdout="relative/DerivedData\n", stderr=""),  # not absolute
            subprocess.CompletedProcess([], 0, stdout=str(other_name) + "\n", stderr=""),  # not named DerivedData
        ):
            with self._look(answer):
                freed, reason, status = self.engine()._xcode_derived_data()
            self.assertEqual((freed, status), (0, StepStatus.SKIPPED), f"{answer!r}: {reason}")
            self.assertIn("Xcode's setting for DerivedData could not be read", reason)
            self.assertTrue(idle.exists(), repr(answer))
        self.assertEqual([child.name for child in custom.iterdir()], ["Idle-abc"])

    def test_a_typed_default_folder_is_cleared_whatever_xcodes_setting_names(self) -> None:
        """The default folder keeps the step's older behavior when its own path is typed in Settings > Maintenance:
        Xcode's setting naming that same folder does not switch the clearing off, and naming another folder leaves
        the default folder the target and that other folder alone.  A look at the setting that fails still reports
        (HH-285; Kody's review of the follow-up)."""
        other = self.home / "Volumes" / "External" / "Excluded" / "Xcode" / "DerivedData"
        parked = self.folder(other, "Someone-parked-this-here", 3 * 3600)
        self.cfg["xcode_derived_data_path"] = str(self.dd)
        for reported in (
            subprocess.CompletedProcess([], 0, stdout=str(self.dd) + "\n", stderr=""),  # the setting names the default
            subprocess.CompletedProcess([], 0, stdout=str(other) + "\n", stderr=""),  # the setting names another folder
        ):
            idle = self.folder(self.dd, "Idle-abc", 3 * 3600)
            with patch("vacuum.engine.work.run_process", return_value=reported):
                _freed, reason, status = self.engine()._xcode_derived_data()
            self.assertEqual((status, idle.exists()), (StepStatus.RAN, False), reason)
            self.assertTrue(parked.exists(), reported.stdout)
        with self._look(OSError("defaults is missing")):
            idle = self.folder(self.dd, "Idle-abc", 3 * 3600)
            freed, reason, status = self.engine()._xcode_derived_data()
        self.assertEqual((freed, status), (0, StepStatus.SKIPPED), reason)
        self.assertIn("Xcode's setting for DerivedData could not be read", reason)
        self.assertTrue(idle.exists())
        self.assertTrue(parked.exists())

    def test_the_setting_folder_stays_reported_when_a_later_look_at_the_setting_fails(self) -> None:
        """The first look says the typed folder is the one Xcode's setting names, so a child someone parked there
        stays.  The next run's look fails, or the two folders cannot be compared: the child has to stay then too,
        because nothing says the folder changed (HH-285; Jet's review of the follow-up)."""
        custom = self.home / "Volumes" / "External" / "Excluded" / "Xcode" / "DerivedData"
        parked = self.folder(custom, "Someone-parked-this-here", 3 * 3600)
        idle = self.folder(custom, "App-abc", 3 * 3600)
        self.cfg["xcode_derived_data_path"] = str(custom)
        known = subprocess.CompletedProcess([], 0, stdout=str(custom) + "\n", stderr="")
        looks = [known, OSError("defaults is missing"), subprocess.TimeoutExpired(["defaults"], 5), known]
        with patch("vacuum.engine.work.run_process", side_effect=looks) as ask:
            for run, answer in enumerate(looks):
                freed, reason, status = self.engine()._xcode_derived_data()
                self.assertEqual((freed, status), (0, StepStatus.SKIPPED), f"run {run}: {reason}")
                self.assertIn("this step clears none there", reason)
                self.assertTrue(parked.exists(), f"run {run}, {answer!r}")
                self.assertTrue(idle.exists(), f"run {run}, {answer!r}")
        self.assertEqual(ask.call_count, len(looks))
        with self._look(known), patch.object(Path, "samefile", side_effect=OSError("cannot tell")):
            freed, reason, status = self.engine()._xcode_derived_data()
        self.assertEqual((freed, status), (0, StepStatus.SKIPPED), reason)
        self.assertIn("could not be compared with the folder Xcode's setting names", reason)
        self.assertTrue(parked.exists())
        self.assertTrue(idle.exists())

    def test_in_a_full_run_the_step_after_a_refusing_reclaim_keeps_what_it_refused(self) -> None:
        """A full run clears through the reclaim step first and this step second.  When the `xcode-artifacts` rule
        refuses a child and this step's look at Xcode's setting then fails, the child is still there at the end:
        the order sequences the two steps and must not hand the second one what the first refused (HH-285; Jet's
        review of the follow-up)."""
        custom = self.home / "Volumes" / "External" / "Excluded" / "Xcode" / "DerivedData"
        parked = self.folder(custom, "Someone-parked-this-here", 3 * 3600)
        idle = self.folder(custom, "App-abc", 3 * 3600)
        self.cfg["xcode_derived_data_path"] = str(custom)
        order = [s for s in steps_for_trigger(self.cfg, "full") if s in ("hoghunter_reclaim", "xcode_derived_data")]
        self.assertEqual(order, ["hoghunter_reclaim", "xcode_derived_data"])
        engine = self.engine()
        refusal = (0, "band=cheap: removed 0 of 1 items, 1 refused by a safety check", StepStatus.RAN)
        results = {}
        with patch.object(engine, "_hoghunter_reclaim", return_value=refusal) as reclaim, self._look(
            OSError("defaults is missing")
        ), patch("vacuum.engine.sys.platform", "darwin"):
            for step_id in order:
                results[step_id] = engine._run_step(step_id, False, "cheap", {}, "normal", False)
        reclaim.assert_called_once()
        self.assertEqual(results["hoghunter_reclaim"].reason, refusal[1])
        self.assertEqual(results["xcode_derived_data"].status, StepStatus.SKIPPED)
        self.assertIn("could not be read", results["xcode_derived_data"].reason)
        self.assertTrue(parked.exists())
        self.assertTrue(idle.exists())

    def test_xcode_reported_location_must_be_a_derived_data_folder(self) -> None:
        idle_in_home = self.folder(self.home, "Projects-idle", 3 * 3600)
        reported = subprocess.CompletedProcess([], 0, stdout=str(self.home) + "\n", stderr="")
        with patch("vacuum.engine.work.run_process", return_value=reported):
            freed, reason, status = self.engine()._xcode_derived_data()
        self.assertEqual((freed, status), (0, StepStatus.SKIPPED))
        self.assertIn("DerivedData path missing", reason)
        self.assertTrue(idle_in_home.exists())

    def test_xcodes_setting_is_not_hidden_by_an_empty_default_folder(self) -> None:
        """Xcode leaves the default folder in place, empty, when its setting names another one, so a default that
        exists must not win.  On the owner's Mac the step answered "cleared 0, kept 0" on every full run while
        24.6 GB sat in the folder Xcode's setting names (HH-285).  The step reports that folder now; it is the
        Hog Hunter disk reclaim step's to clear."""
        self.dd.mkdir(parents=True)
        stale_default = self.folder(self.dd, "Idle-old", 3 * 3600)
        custom = self.home / "Volumes" / "External" / "Excluded" / "Xcode" / "DerivedData"
        idle = self.folder(custom, "App-abc", 3 * 3600)
        live = self.folder(custom, "Live-def", 0)
        reported = subprocess.CompletedProcess([], 0, stdout=str(custom) + "\n", stderr="")
        with patch("vacuum.engine.work.run_process", return_value=reported) as ask:
            freed, reason, status = self.engine()._xcode_derived_data()
        self.assertEqual((freed, status), (0, StepStatus.SKIPPED), reason)
        self.assertIn("left 1 idle of 2 child folders in the folder Xcode's setting names", reason)
        self.assertIn("kept 1 in use or changed recently", reason)
        self.assertTrue(idle.exists(), "this step clears nothing in the folder Xcode's setting names")
        self.assertTrue(live.exists())
        self.assertTrue(stale_default.exists(), "only the folder Xcode uses is this step's; the reclaim step reads the default")
        self.assertEqual(ask.call_count, 1)

    def test_the_folder_xcodes_setting_names_is_reported_and_never_cleared_here(self) -> None:
        """This step clears a folder by age alone.  The folder Xcode's setting names is wherever the setting says,
        on the disk that carries the fleet's working copies, so it is left to the `xcode-artifacts` rule, which
        identifies each candidate, checks for an open handle and asks again at the delete.  A child that rule
        refuses must not go from here (HH-285; Jet's read of the Dec 17, 2026 full run)."""
        custom = self.home / "Volumes" / "External" / "Excluded" / "Xcode" / "DerivedData"
        idle = self.folder(custom, "App-abc", 3 * 3600)
        parked = self.folder(custom, "Someone-parked-this-here", 3 * 3600)
        marked = self.folder(custom, "Marked", 3 * 3600)
        (marked / ".janitor-keep").write_text("", encoding="utf-8")
        outside = self.folder(self.home, "outside", 3 * 3600)
        (custom / "Link").symlink_to(outside)
        (custom / "loose-file").write_bytes(b"1")
        reported = subprocess.CompletedProcess([], 0, stdout=str(custom) + "\n", stderr="")
        with patch("vacuum.engine.work.run_process", return_value=reported):
            freed, reason, status = self.engine()._xcode_derived_data()
        self.assertEqual((freed, status), (0, StepStatus.SKIPPED), reason)
        self.assertIn("left 2 idle of 3 child folders", reason)
        self.assertIn("this step clears none there", reason)
        for kept in (idle, parked, marked, outside / "sub" / "x.bin", custom / "loose-file"):
            self.assertTrue(kept.exists(), str(kept))
        self.assertTrue((custom / "Link").is_symlink())

    def test_the_default_folder_is_used_when_xcode_names_no_usable_other_folder(self) -> None:
        self.dd.mkdir(parents=True)
        for reported in (
            subprocess.CompletedProcess([], 1, stdout="", stderr=""),  # no setting
            subprocess.CompletedProcess([], 0, stdout=str(self.home) + "\n", stderr=""),  # not a DerivedData folder
            subprocess.CompletedProcess([], 0, stdout="relative/DerivedData\n", stderr=""),  # not absolute
            subprocess.CompletedProcess([], 0, stdout=str(self.dd) + "\n", stderr=""),  # the setting names the default itself
        ):
            idle = self.folder(self.dd, "Idle-def", 3 * 3600)
            with patch("vacuum.engine.work.run_process", return_value=reported):
                _freed, reason, status = self.engine()._xcode_derived_data()
            self.assertEqual((status, idle.exists()), (StepStatus.RAN, False), reported.stdout)
        with patch("vacuum.engine.work.run_process", side_effect=OSError("defaults is missing")):
            idle = self.folder(self.dd, "Idle-def", 3 * 3600)
            _freed, _reason, status = self.engine()._xcode_derived_data()
        self.assertEqual((status, idle.exists()), (StepStatus.RAN, False), "a failed look at Xcode's setting")

    def test_device_support_is_off_by_default_and_keeps_versions_used_within_seven_days(self) -> None:
        self.assertFalse(step_enabled(self.cfg, "xcode_device_support"))
        self.assertNotIn("xcode_device_support", steps_for_trigger(self.cfg, "full"))
        recent = self.folder(self.ds, "18.0 (22A3354)", 2 * 86400)
        old = self.folder(self.ds, "17.5 (21F79)", 8 * 86400)
        _freed, reason, status = self.engine()._xcode_device_support()
        self.assertEqual(status, StepStatus.RAN, reason)
        self.assertTrue(recent.exists())
        self.assertFalse(old.exists())

    def test_simctl_delete_unavailable_never_deletes(self) -> None:
        with patch("vacuum.engine.shutil.which", return_value="/usr/bin/xcrun"), patch("vacuum.engine.work.run_process") as ran:
            freed, reason, status = self.engine()._simctl_delete_unavailable()
        self.assertEqual((freed, status), (0, StepStatus.SKIPPED))
        self.assertIn("CoreSimulator/Devices", reason)
        ran.assert_not_called()

    def test_shutdown_simulators_respects_build_and_bitrig_gates(self) -> None:
        booted_payload = json.dumps({
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-18-0": [
                    {"udid": "U-1", "name": "iPhone 16", "state": "Booted"},
                    {"udid": "U-2", "name": "iPhone 16 Pro", "state": "Booted"},
                ]
            }
        })
        shut: list[str] = []
        pgrep_calls: list[list[str]] = []

        def fake_runner(cmd: list[str], **kwargs: Any) -> subprocess.CompletedProcess[str]:
            if cmd[0] == "pgrep":
                pgrep_calls.append(list(cmd))
                return subprocess.CompletedProcess(cmd, 1, "", "")
            if cmd[:4] == ["xcrun", "simctl", "list", "devices"]:
                return subprocess.CompletedProcess(cmd, 0, booted_payload, "")
            if cmd[:3] == ["xcrun", "simctl", "shutdown"]:
                shut.append(cmd[3])
                return subprocess.CompletedProcess(cmd, 0, "", "")
            return subprocess.CompletedProcess(cmd, 0, "", "")

        with patch("vacuum.engine.shutil.which", return_value="/usr/bin/xcrun"):
            _freed, reason, status = self.engine(fake_runner)._shutdown_simulators()
        self.assertEqual((status, reason), (StepStatus.RAN, "shut down 2 booted simulators"))
        self.assertEqual(shut, ["U-1", "U-2"])
        self.assertEqual(pgrep_calls[:3], [
            ["pgrep", "-x", "xcodebuild"],
            ["pgrep", "-f", "xctest"],
            ["pgrep", "-f", r"Simulator\.app"],
        ])

        # Bitrig running -> exempts 1 simulator and shuts down the extra one
        shut.clear()

        def bitrig_runner(cmd: list[str], **kwargs: Any) -> subprocess.CompletedProcess[str]:
            if cmd[0] == "pgrep":
                rc = 0 if cmd[-1] in ("Bitrig", "[Bb]itrig") else 1
                return subprocess.CompletedProcess(cmd, rc, "123\n" if rc == 0 else "", "")
            return fake_runner(cmd, **kwargs)

        with patch("vacuum.engine.shutil.which", return_value="/usr/bin/xcrun"):
            _freed, reason, status = self.engine(bitrig_runner)._shutdown_simulators()
        self.assertEqual((status, reason), (StepStatus.RAN, "shut down 1 booted simulator, kept 1 for Bitrig"))
        self.assertEqual(shut, ["U-2"])

        # When U-2 is more recently used, keep U-2 and shut down U-1
        shut.clear()
        reaper_dir = self.home / "Library" / "Application Support" / "sim-idle-reaper"
        reaper_dir.mkdir(parents=True, exist_ok=True)
        (reaper_dir / "state.json").write_text(json.dumps({"U-1": 100.0, "U-2": 500.0}))

        with patch("vacuum.engine.shutil.which", return_value="/usr/bin/xcrun"):
            _freed, reason, status = self.engine(bitrig_runner)._shutdown_simulators()
        self.assertEqual((status, reason), (StepStatus.RAN, "shut down 1 booted simulator, kept 1 for Bitrig"))
        self.assertEqual(shut, ["U-1"])

        # Simulator.app running -> skipped
        def sim_app_runner(cmd: list[str], **kwargs: Any) -> subprocess.CompletedProcess[str]:
            if cmd[0] == "pgrep":
                rc = 0 if "Simulator\\.app" in cmd or "Simulator" in cmd[-1] else 1
                return subprocess.CompletedProcess(cmd, rc, "123\n" if rc == 0 else "", "")
            return fake_runner(cmd, **kwargs)

        with patch("vacuum.engine.shutil.which", return_value="/usr/bin/xcrun"):
            _freed, reason, status = self.engine(sim_app_runner)._shutdown_simulators()
        self.assertEqual((status, reason), (StepStatus.SKIPPED, "skipped: Simulator.app is open"))

    def test_brew_cleanup_uses_prune_all_and_waits_for_node_gyp(self) -> None:
        with patch("vacuum.engine.shutil.which", return_value="/usr/bin/true"), patch("vacuum.engine.work.run_process") as ran:
            ran.return_value = subprocess.CompletedProcess(["brew"], 0)
            _freed, _reason, status = self.engine(Runner(pgrep_rc=1))._brew_cleanup()
        self.assertEqual(status, StepStatus.RAN)
        self.assertEqual(ran.call_args[0][0], ["brew", "cleanup", "--prune=all"])
        with patch("vacuum.engine.shutil.which", return_value="/usr/bin/true"), patch("vacuum.engine.work.run_process") as ran:
            _freed, reason, status = self.engine(OnlyMatching("node-gyp"))._brew_cleanup()
        self.assertEqual((status, reason), (StepStatus.SKIPPED, "node-gyp build in progress"))
        ran.assert_not_called()

    def test_package_caches_run_during_a_build_but_not_during_their_own_install(self) -> None:
        """A build does not read the npm/pnpm/yarn caches; the install gates do
        the protecting.  The build gate made the steps permanent no-ops on a
        host that builds all day (live skips 2026-11-27)."""
        engine = self.engine(OnlyMatching("xcodebuild"))
        with patch("vacuum.engine.shutil.which", return_value="/usr/bin/true"), patch("vacuum.engine.work.run_process") as ran:
            for step in (engine._npm_cache, engine._pnpm_store, engine._yarn_cache):
                _freed, reason, status = step()
                self.assertEqual(status, StepStatus.RAN, (step, reason))
        self.assertEqual(ran.call_count, 3)
        engine = self.engine(OnlyMatching("npm (install"))
        with patch("vacuum.engine.shutil.which", return_value="/usr/bin/true"), patch("vacuum.engine.work.run_process") as ran:
            _freed, reason, status = engine._npm_cache()
            self.assertEqual((status, reason), (StepStatus.SKIPPED, "npm install in progress"))
        ran.assert_not_called()

    def test_npx_folder_is_kept_while_a_process_runs_from_it(self) -> None:
        npx = self.home / ".npm" / "_npx" / "abc"
        npx.mkdir(parents=True)
        (npx / "server.js").write_text("x\n", encoding="utf-8")
        with patch("vacuum.engine.shutil.which", return_value="/usr/bin/true"), patch("vacuum.engine.work.run_process"):
            _freed, reason, status = self.engine(OnlyMatching("_npx"))._npm_cache()
        self.assertEqual((status, reason), (StepStatus.RAN, "npm cache cleaned; npx folder kept"))
        self.assertTrue((npx / "server.js").exists())


class TestShutdownSimulatorsStep(TestLegacyFullSteps):
    """Targeted runner for simulator shutdown tests."""
    pass


class TestEngineDependencies(unittest.TestCase):
    """pressure_apps_deps: regenerable folders only, from idle lanes the doctor lists, merged or not."""

    def setUp(self) -> None:
        self.sb = Sandbox(self)
        self.cfg = self.sb.cfg()
        self.now = time.time() + 3 * 86400  # the lanes' files were written "three days ago"
        self.lane = self.sb.lane("claude-deps")
        for name in ("node_modules", ".next", "dist"):
            (self.lane / name).mkdir()
            (self.lane / name / "blob.js").write_text("x" * 2048, encoding="utf-8")
        (self.lane / ".env").write_text("LOCAL_ONLY=1\n", encoding="utf-8")

    def engine(self, rows, runner=None, **top) -> VacuumEngine:
        report = self.sb.report(rows, now=self.now, **top)
        return VacuumEngine(
            self.cfg,
            self.sb.home,
            runner=runner or Runner(),
            doctor_runner=doctor_returning(report),
            clock=lambda: self.now,
        )

    def row(self, **over) -> dict:
        over.setdefault("pr_state", "NONE")  # a lane need not be merged
        over.setdefault("safety", "NEEDS-REVIEW")
        over.setdefault("idle_days", 2.0)
        over.setdefault("lane_age_days", 2.0)
        return self.sb.row(self.lane, **over)

    def test_removes_only_regenerable_folders_from_an_unmerged_nested_lane(self) -> None:
        engine = self.engine([self.row()])
        freed, reason, status = engine._pressure_apps_deps(dry_run=False)
        self.assertEqual(status, StepStatus.RAN, reason)
        for name in ("node_modules", ".next", "dist"):
            self.assertFalse((self.lane / name).exists(), name)
        self.assertTrue((self.lane / ".env").exists())
        self.assertTrue((self.lane / "README.md").exists())
        self.assertGreater(freed, 0)
        removed = [a for a in engine.plan if a["action"] == "removed-folder"]
        self.assertEqual(len(removed), 3)
        for item in removed:
            self.assertTrue(item["command"].startswith("bounded dependency cleanup "))
            self.assertGreater(item["size_bytes"], 0)
        log = (Path(self.cfg["data_dir"]) / lanes.ACTION_LOG_NAME).read_text(encoding="utf-8")
        self.assertEqual(len(log.splitlines()), 3)

    def test_dry_run_changes_nothing_and_itemizes(self) -> None:
        engine = self.engine([self.row()])
        freed, reason, status = engine._pressure_apps_deps(dry_run=True)
        self.assertEqual((freed, status), (0, StepStatus.RAN))
        self.assertIn("would clear 3 folders", reason)
        for name in ("node_modules", ".next", "dist"):
            self.assertTrue((self.lane / name).exists(), name)
        self.assertEqual(sorted(a["action"] for a in engine.plan), ["would-remove-folder"] * 3)
        self.assertFalse((Path(self.cfg["data_dir"]) / lanes.ACTION_LOG_NAME).exists())

    def test_clears_a_lane_behind_a_symlinked_parent(self) -> None:
        """The fleet keeps its lanes under a per-repository root behind a symlink, so the lane's
        resolved path never matches its spelling.  Containment is decided on the resolved paths, and
        the folders there must still be clearable rather than refused as 'not a plain folder inside
        the lane' one by one."""
        external = Path(os.path.realpath(tempfile.mkdtemp(prefix="hhexternal-")))
        self.addCleanup(shutil.rmtree, str(external), True)
        link = self.sb.lanes_root / "external"
        link.symlink_to(external)
        lane = link / "claude-external"
        self.sb.git(self.sb.main, "worktree", "add", "-q", "-b", "claude/external", str(lane))
        (lane / "node_modules").mkdir()
        (lane / "node_modules" / "blob.js").write_text("x" * 2048, encoding="utf-8")
        old = time.time() - 3 * 86400
        for target in (lane, lane / "node_modules", lane / "node_modules" / "blob.js"):
            os.utime(target, (old, old))
        # The doctor reports the symlinked spelling, not the real one.
        row = self.sb.row(lane, pr_state="NONE", safety="NEEDS-REVIEW", idle_days=2.0, lane_age_days=2.0)
        engine = self.engine([row])
        freed, reason, status = engine._pressure_apps_deps(dry_run=False)
        self.assertEqual(status, StepStatus.RAN, reason)
        self.assertFalse((lane / "node_modules").exists())
        self.assertGreater(freed, 0)

    def test_a_lane_that_now_belongs_to_another_repository_is_not_cleared(self) -> None:
        """Clearing regenerable folders deletes inside the lane, so it makes the same repository
        check retirement makes: a lane whose live common dir names another repository is left alone."""
        engine = self.engine([self.row(parent_repo=str(self.sb.root / "some-other-repo"))])
        self.assert_untouched(engine, "different repository")

    def assert_untouched(self, engine, needle: str = "") -> None:
        _freed, reason, status = engine._pressure_apps_deps(dry_run=False)
        self.assertEqual(status, StepStatus.SKIPPED, reason)
        for name in ("node_modules", ".next", "dist"):
            self.assertTrue((self.lane / name).exists(), name)
        if not needle:
            return
        engine.plan.clear()
        engine._pressure_apps_deps(dry_run=True)
        refusals = [a for a in engine.plan if a["action"] == "refused" and a["path"] == str(self.lane)]
        self.assertTrue(any(needle in r["reason"] for r in refusals), (needle, refusals))

    def test_report_gates_protect_lanes(self) -> None:
        for over, needle in (
            ({"idle_days": 0.5}, "idle_days"),
            ({"lane_age_days": 0.5}, "lane_age_days"),
            ({"cwd_procs": [4242]}, "process is using"),
            ({"cwd_procs": None}, "process is using"),
            ({"janitor_keep": True}, "keep marker"),
            ({"dirty_tracked": 2}, "tracked tree"),
            ({"dirty_tracked": None}, "tracked tree"),
            ({"location_class": "FORBIDDEN_TMP"}, ""),  # not lane-like: ignored, never even listed
            ({"location_class": "UNSANCTIONED"}, ""),
            ({"location_class": "INTEGRATION_TREE"}, ""),
            ({"location_class": None}, ""),
            ({"kind": "FULL-CLONE"}, "not a linked worktree"),
            ({"read_errors": ["x"]}, "could not read"),
        ):
            engine = self.engine([self.row(**over)])
            self.assert_untouched(engine, needle)

    def test_lsof_not_ok_skips_the_whole_step(self) -> None:
        engine = self.engine([self.row()], lsof="unavailable")
        _freed, reason, status = engine._pressure_apps_deps(dry_run=False)
        self.assertEqual(status, StepStatus.SKIPPED)
        self.assertIn("lane doctor unusable", reason)
        self.assertTrue((self.lane / "node_modules").exists())

    def test_gh_failure_does_not_block_dependency_cleanup(self) -> None:
        engine = self.engine([self.row()], gh="failed")
        _freed, reason, status = engine._pressure_apps_deps(dry_run=False)
        self.assertEqual(status, StepStatus.RAN, reason)
        self.assertFalse((self.lane / "node_modules").exists())

    def test_live_checks_protect_lanes(self) -> None:
        (self.lane / "README.md").write_text("edited\n", encoding="utf-8")
        self.assert_untouched(self.engine([self.row()]), "tracked changes")

    def test_keep_marker_on_disk_protects_a_lane(self) -> None:
        (self.lane / ".janitor-keep").write_text("", encoding="utf-8")
        self.assert_untouched(self.engine([self.row()]), "keep marker")

    def test_keep_regex_protects_a_lane(self) -> None:
        self.cfg["keep_worktree_regex"] = re.escape(str(self.lane)) + "$"
        self.assert_untouched(self.engine([self.row()]), "keep list")

    def test_process_in_the_lane_protects_it(self) -> None:
        self.assert_untouched(self.engine([self.row()], runner=Runner(lsof_paths=["/", str(self.lane)])), "working directory")

    def test_pgrep_error_skips_the_lane(self) -> None:
        self.assert_untouched(self.engine([self.row()], runner=Runner(pgrep_rc=2)), "treated as busy")

    def test_recently_changed_files_protect_a_lane(self) -> None:
        engine = VacuumEngine(
            self.cfg,
            self.sb.home,
            runner=Runner(),
            doctor_runner=doctor_returning(self.sb.report([self.row()], now=time.time())),
            clock=time.time,  # the clock says "now", and the files were just written
        )
        self.assert_untouched(engine, "files changed within")

    def test_tracked_dist_folder_is_never_deleted(self) -> None:
        (self.lane / "dist").rename(self.lane / "dist-old")
        (self.lane / "dist").mkdir()
        (self.lane / "dist" / "tracked.txt").write_text("keep me\n", encoding="utf-8")
        self.sb.git(self.lane, "add", "-f", "dist/tracked.txt")
        self.sb.git(self.lane, "commit", "-q", "-m", "track dist")
        engine = self.engine([self.row(head_sha=self.sb.head(self.lane))])
        engine._pressure_apps_deps(dry_run=False)
        self.assertTrue((self.lane / "dist" / "tracked.txt").exists())
        self.assertFalse((self.lane / "node_modules").exists())

    def test_untracked_unignored_dist_is_not_deleted_but_node_modules_is(self) -> None:
        sb = self.sb
        sb.exclude.write_text(".env\ndata/\nnode_modules/\n", encoding="utf-8")  # dist is no longer ignored
        for name in ("node_modules", "dist"):
            (self.lane / name).mkdir(exist_ok=True)
            (self.lane / name / "f.js").write_text("x\n", encoding="utf-8")
        self.engine([self.row()])._pressure_apps_deps(dry_run=False)
        self.assertFalse((self.lane / "node_modules").exists())
        self.assertTrue((self.lane / "dist" / "f.js").exists())

    def test_lane_with_nothing_to_clean_is_not_listed_as_refused(self) -> None:
        for name in ("node_modules", ".next", "dist"):
            shutil.rmtree(self.lane / name)
        engine = self.engine([self.row()])
        _freed, reason, status = engine._pressure_apps_deps(dry_run=True)
        self.assertEqual(status, StepStatus.SKIPPED)
        self.assertEqual([a for a in engine.plan if a["action"] == "refused"], [])
        self.assertIn("0 lanes refused", reason)

    def test_symlinked_folder_is_not_followed(self) -> None:
        elsewhere = self.sb.root / "precious"
        elsewhere.mkdir()
        (elsewhere / "keep.txt").write_text("x\n", encoding="utf-8")
        shutil.rmtree(self.lane / "node_modules")
        (self.lane / "node_modules").symlink_to(elsewhere)
        engine = self.engine([self.row()])
        engine._pressure_apps_deps(dry_run=False)
        self.assertTrue((elsewhere / "keep.txt").exists())

    def test_nested_regenerable_folders_in_a_monorepo_are_found(self) -> None:
        pkg = self.lane / "packages" / "web"
        pkg.mkdir(parents=True)
        (pkg / "package.json").write_text("{}\n", encoding="utf-8")
        self.sb.git(self.lane, "add", "packages/web/package.json")
        self.sb.git(self.lane, "commit", "-q", "-m", "add package")
        (pkg / "node_modules").mkdir()
        (pkg / "node_modules" / "x.js").write_text("x\n", encoding="utf-8")
        engine = self.engine([self.row()])
        engine._pressure_apps_deps(dry_run=False)
        self.assertFalse((pkg / "node_modules").exists())


class TestEngineRun(unittest.TestCase):
    """The engine wiring: planning once per run, hard-load skip, platform skip, dry run."""

    def setUp(self) -> None:
        self.sb = Sandbox(self)
        self.cfg = self.sb.cfg()
        only_step(self.cfg, "janitor_worktree_retire")
        self.lane = self.sb.lane("claude-run")
        self.calls = 0

        report = self.sb.report([self.sb.row(self.lane)])
        base = doctor_returning(report)

        def counting(argv, timeout):
            self.calls += 1
            return base(argv, timeout)

        self.doctor = counting

    def run_engine(self, trigger=TriggerKind.JANITOR, dry_run=False, mode="normal", platform="darwin", runner=None, pressure=False):
        engine = VacuumEngine(self.cfg, self.sb.home, runner=runner or Runner(), doctor_runner=self.doctor)
        sample = {"disk_free_gb": 100.0, "swap_used_pct": 0.0, "swap_used_gb": 0.0, "load1": 0.0}
        with patch("vacuum.engine.sample_mac", return_value=sample), patch(
            "vacuum.engine.janitor_pressure_mode", return_value=mode
        ), patch.object(sys, "platform", platform):
            record = engine.run(trigger, pressure=pressure, dry_run=dry_run)
        return engine, record

    def test_dry_run_plans_and_removes_nothing(self) -> None:
        engine, record = self.run_engine(dry_run=True)
        step = next(s for s in record.steps if s.step_id == "janitor_worktree_retire")
        self.assertEqual(step.status, StepStatus.RAN, step.reason)
        self.assertTrue(self.lane.exists())
        plan = [a for a in engine.plan if a["action"] == "would-retire"]
        self.assertEqual([a["path"] for a in plan], [str(self.lane)])
        self.assertIn("worktree remove", plan[0]["command"])
        self.assertGreater(plan[0]["size_bytes"], 0)
        self.assertEqual(step.bytes_freed, 0)
        json.dumps(engine.plan)  # JSON-ready

    def test_real_run_retires_and_reports_bytes_freed(self) -> None:
        _engine, record = self.run_engine()
        step = next(s for s in record.steps if s.step_id == "janitor_worktree_retire")
        self.assertEqual(step.status, StepStatus.RAN, step.reason)
        self.assertFalse(self.lane.exists())
        self.assertGreater(step.bytes_freed, 0)
        self.assertIn("worktree remove", step.reason)

    def test_a_real_run_leaves_a_closed_lane_alone_and_its_history_names_it(self) -> None:
        head = self.sb.head(self.lane)
        for number, name in ((7, "PR #7"), (None, "the PR")):
            with self.subTest(pr_number=number):
                self.doctor = doctor_returning(self.sb.report([self.sb.row(self.lane, pr_state="CLOSED", pr_number=number)]))
                runner = Runner()
                _engine, record = self.run_engine(runner=runner)
                store = VacuumStore(self.cfg, home=self.sb.home)
                store.append_run(record)
                saved = next(s for s in store.load_history()[-1]["steps"] if s["step_id"] == "janitor_worktree_retire")
                self.assertIn(f"{self.lane}: {name} was closed without merging; held for the owner to decide", saved["reason"])
                self.assertNotIn("None", saved["reason"])
                self.assertEqual(saved["bytes_freed"], 0)
                self.assertEqual(runner.removals(), [])
                self.assertEqual(self.sb.head(self.lane), head)
                self.assertEqual(self.sb.git(self.lane, "status", "--porcelain"), "")

    def test_unusable_doctor_skips_the_step_with_the_reason(self) -> None:
        self.doctor = doctor_returning({}, rc=2)
        _engine, record = self.run_engine()
        step = next(s for s in record.steps if s.step_id == "janitor_worktree_retire")
        self.assertEqual(step.status, StepStatus.SKIPPED)
        self.assertIn("lane doctor unusable", step.reason)
        self.assertTrue(self.lane.exists())

    def test_extreme_load_skips_lane_steps_without_calling_the_doctor(self) -> None:
        _engine, record = self.run_engine(mode="hard")
        step = next(s for s in record.steps if s.step_id == "janitor_worktree_retire")
        self.assertEqual(step.status, StepStatus.SKIPPED)
        self.assertEqual(self.calls, 0)
        self.assertTrue(self.lane.exists())

    def test_one_doctor_run_serves_both_lane_steps(self) -> None:
        only_step(self.cfg, "janitor_worktree_retire")
        self.cfg["steps"]["pressure_apps_deps"] = {"enabled": True}
        self.run_engine(trigger=TriggerKind.PRESSURE, pressure=True, dry_run=True)
        self.assertEqual(self.calls, 1)

    def test_disabled_retirement_never_runs_the_doctor(self) -> None:
        self.cfg["janitor"]["reap_worktrees"] = False
        engine, record = self.run_engine()
        step = next(s for s in record.steps if s.step_id == "janitor_worktree_retire")
        self.assertEqual(step.status, StepStatus.SKIPPED)
        self.assertEqual(step.reason, "worktree retirement disabled")
        self.assertEqual(self.calls, 0)
        self.assertTrue(self.lane.exists())

    def test_invalid_keep_regex_fails_the_step_before_the_doctor_runs(self) -> None:
        self.cfg["keep_worktree_regex"] = "[invalid"
        _engine, record = self.run_engine()
        step = next(s for s in record.steps if s.step_id == "janitor_worktree_retire")
        self.assertEqual(step.status, StepStatus.FAILED)
        self.assertEqual(self.calls, 0)

    def test_run_watch_tick_passes_dry_run_down(self) -> None:
        self.cfg["steps"]["pressure_apps_deps"] = {"enabled": True}
        engine = VacuumEngine(self.cfg, self.sb.home, runner=Runner(), doctor_runner=self.doctor)
        sample = {"disk_free_gb": 1.0, "swap_used_pct": 0.0, "swap_used_gb": 0.0, "load1": 0.0}
        with patch("vacuum.engine.sample_mac", return_value=sample), patch(
            "vacuum.engine.janitor_pressure_mode", return_value="normal"
        ), patch.object(sys, "platform", "darwin"):
            _record, hits, cleaned = engine.run_watch_tick({}, None, dry_run=True)
        self.assertTrue(hits)
        self.assertTrue(cleaned)
        self.assertTrue(self.lane.exists())
        self.assertTrue(all(a["action"] != "retired" for a in engine.plan))


class TestLaneStepShares(unittest.TestCase):
    """HH-285: one lane step may not take the run's whole work budget, and a slow lane doctor may not take the step's.

    On 2026-12-16 the Mac sat at load 215.  The lane doctor over 308 checkouts ran for everything the tick
    had left, the dependency step ended "maintenance work budget exhausted", and lane retirement behind it
    was recorded "step not started", on every tick of the day."""

    WORK_BUDGET = 780.0  # what a 900 s tick leaves its steps (engine: watchdog minus the reserve)

    def setUp(self) -> None:
        self.sb = Sandbox(self)
        self.cfg = self.sb.cfg()
        self.lane = self.sb.lane("claude-merged")
        self.ticks = [0.0]
        self.doctor_waits: list = []

    def enable_only(self, *step_ids: str) -> None:
        for sid in list(self.cfg["steps"]):
            self.cfg["steps"][sid] = {"enabled": sid in step_ids}

    def doctor(self, rows=None, **top):
        rows = [self.sb.row(self.lane)] if rows is None else rows
        return doctor_returning(self.sb.report(rows, **top))

    def slow_doctor(self):
        """A doctor slower than any wait it is given: it uses the whole wait, then is stopped."""
        def run(argv, timeout):
            self.doctor_waits.append(timeout)
            self.ticks[0] += timeout
            raise subprocess.TimeoutExpired(argv, timeout)

        return run

    def seed_cache(self, last_doctor_seconds=None) -> Path:
        """The last good report on disk, as a finished doctor run leaves it, with its recorded duration."""
        cache = Path(self.cfg["data_dir"]) / lanes.DOCTOR_CACHE_NAME
        cache.parent.mkdir(parents=True, exist_ok=True)
        cache.write_text(json.dumps(self.sb.report([self.sb.row(self.lane)])), encoding="utf-8")
        if last_doctor_seconds is not None:
            lanes.record_doctor_duration(cache, last_doctor_seconds)
        return cache

    def run_full(self, doctor) -> RunRecord:
        """A full run under pressure: the one cadence that has a step behind the dependency step."""
        sample = {"disk_free_gb": 100.0, "swap_used_pct": 0.0, "swap_used_gb": 0.0, "load1": 0.0}
        engine = VacuumEngine(self.cfg, self.sb.home, runner=Runner(), doctor_runner=doctor,
                              monotonic=lambda: self.ticks[0], work_budget_seconds=self.WORK_BUDGET)
        with patch("vacuum.engine.sample_mac", return_value=sample), patch(
            "vacuum.engine.janitor_pressure_mode", return_value="normal"
        ), patch.object(sys, "platform", "darwin"):
            return engine.run(TriggerKind.FULL, pressure=True)

    @staticmethod
    def step(record: RunRecord, step_id: str) -> StepResult:
        return next(s for s in record.steps if s.step_id == step_id)

    def test_retirement_runs_first(self) -> None:
        cfg = load_config()
        pressure = steps_for_trigger(cfg, "pressure", pressure=True)
        self.assertLess(pressure.index("janitor_worktree_retire"), pressure.index("pressure_apps_deps"))
        janitor = steps_for_trigger(cfg, "janitor")
        self.assertLess(janitor.index("janitor_worktree_retire"), janitor.index("janitor_cache_reclaim"))

    def test_the_doctor_wait_is_capped_and_the_cap_is_all_a_slower_doctor_gets(self) -> None:
        cache = self.seed_cache()
        rep = lanes.load_report(self.sb.settings(), self.sb.home, self.slow_doctor(), cache_file=cache, max_seconds=30)
        self.assertEqual(self.doctor_waits, [30])
        self.assertTrue(rep.ok, rep.reason)
        self.assertTrue(rep.cached)
        # The cap shortens the adaptive wait and never lengthens it: with no slow last run on record that is 420 s.
        self.doctor_waits.clear()
        rep = lanes.load_report(self.sb.settings(), self.sb.home, self.slow_doctor(), cache_file=cache, max_seconds=9000)
        self.assertEqual(self.doctor_waits, [420])
        self.assertTrue(rep.cached)

    def test_a_capped_doctor_without_a_cache_fails_closed(self) -> None:
        rep = lanes.load_report(self.sb.settings(), self.sb.home, self.slow_doctor(), max_seconds=30)
        self.assertFalse(rep.ok)
        self.assertIn("timed out after 30s", rep.reason)
        self.assertEqual(lanes.removable_lanes(rep, self.sb.ctx()).choices, [])

    def test_a_doctor_slower_than_the_whole_run_no_longer_takes_it(self) -> None:
        self.enable_only("janitor_worktree_retire", "pressure_apps_deps", "coolify_remote")
        # The day's state: a last doctor run slow enough that the adaptive wait is its 900 s maximum,
        # more than the whole work budget, and a last good report an hour old.
        self.seed_cache(last_doctor_seconds=700)
        record = self.run_full(self.slow_doctor())
        # Half of the run for the retirement step, half of that for its doctor.
        self.assertEqual(self.doctor_waits, [self.WORK_BUDGET / 4])
        retire = self.step(record, "janitor_worktree_retire")
        self.assertEqual(retire.status, StepStatus.RAN, retire.reason)
        self.assertGreater(retire.bytes_freed, 0)
        self.assertFalse(self.lane.exists())
        self.assertIn("doctor report from cache", retire.reason)
        deps = self.step(record, "pressure_apps_deps")
        self.assertEqual(deps.status, StepStatus.SKIPPED, deps.reason)
        self.assertIn("doctor report from cache", deps.reason)
        after = self.step(record, "coolify_remote")
        self.assertEqual(after.reason, "No remote servers are set up")  # started, not "step not started"
        self.assertLess(self.ticks[0], self.WORK_BUDGET)

    def test_a_dependency_sweep_that_never_finishes_leaves_time_for_the_steps_after_it(self) -> None:
        merged = self.lane
        open_lanes = [self.sb.lane(f"claude-open-{n}") for n in range(8)]
        rows = [self.sb.row(merged)] + [self.sb.row(l, pr_state="NONE", safety="NEEDS-REVIEW") for l in open_lanes]
        self.enable_only("janitor_worktree_retire", "pressure_apps_deps", "coolify_remote")
        checked: list = []

        def slow_evaluate(path, co, ctx):
            # Each lane's live check takes 150 s on the loaded host and finds nothing to clear.
            self.ticks[0] += 150
            checked.append(path)
            return None, ""

        with patch("vacuum.lanes.evaluate_dependency_lane", side_effect=slow_evaluate):
            record = self.run_full(self.doctor(rows))
        retire = self.step(record, "janitor_worktree_retire")
        self.assertEqual(retire.status, StepStatus.RAN, retire.reason)
        self.assertFalse(merged.exists())
        deps = self.step(record, "pressure_apps_deps")
        self.assertEqual(deps.status, StepStatus.RAN, deps.reason)
        self.assertTrue(deps.incomplete)
        self.assertEqual(len(checked), 3)  # half the run is 390 s, and each lane took 150 s
        self.assertIn(f"checked {len(checked)} of {len(rows)} lanes", deps.reason)
        self.assertIn("stopped at its share of the time so the steps after it can run", deps.reason)
        self.assertLess(len(checked), len(rows))  # the sweep was stopped, and says so
        after = self.step(record, "coolify_remote")
        self.assertEqual(after.reason, "No remote servers are set up")
        self.assertFalse(any(s.status == StepStatus.FAILED for s in record.steps),
                         [s.reason for s in record.steps if s.status == StepStatus.FAILED])
        self.assertLess(self.ticks[0], self.WORK_BUDGET)
        self.assertTrue(all(lane.exists() for lane in open_lanes))

    def test_a_step_that_spends_the_runs_own_budget_still_fails(self) -> None:
        self.enable_only("janitor_worktree_retire", "pressure_apps_deps")
        other = self.sb.lane("claude-other")
        doctor = self.doctor([self.sb.row(self.lane), self.sb.row(other)])
        checked: list = []

        def advance(path, co, ctx):
            self.ticks[0] += 20
            checked.append(path)
            return None, ""

        with budget.scope(budget.WorkBudget(10, lambda: self.ticks[0])), patch(
            "vacuum.lanes.evaluate_dependency_lane", side_effect=advance
        ), patch.object(sys, "platform", "darwin"):
            engine = VacuumEngine(self.cfg, self.sb.home, runner=Runner(), doctor_runner=doctor,
                                  monotonic=lambda: self.ticks[0])
            result = engine._run_step("pressure_apps_deps", True, "cheap", {}, "normal", False, time_share=0.5)
        self.assertEqual(len(checked), 1)  # the second lane's check is where the run's own budget is seen as spent
        self.assertEqual(result.status, StepStatus.FAILED)
        self.assertEqual(result.reason, "maintenance work budget exhausted")
        self.assertFalse(result.incomplete)

    def test_a_removal_is_not_started_with_less_than_its_whole_wait_left(self) -> None:
        lane = self.sb.lane("claude-wait")
        plan = plan_retire_worktrees(self.cfg, self.sb.home, Runner(), doctor_runner=self.doctor([self.sb.row(lane)]))
        self.assertEqual([c.path for c in plan.choices], [str(lane)])
        with budget.scope(budget.WorkBudget(100, lambda: self.ticks[0])):
            runner = Runner()
            outcome = apply_retire_worktrees(plan, self.cfg, self.sb.home, runner)
        self.assertEqual((outcome.retired, outcome.incomplete), (0, True))
        self.assertIn("1 lane left for the next run", outcome.detail)
        self.assertIn("less than the 120s a removal may take", outcome.detail)
        self.assertEqual(runner.removals(), [])
        self.assertEqual([a["action"] for a in outcome.actions], ["deferred"])
        self.assertTrue(lane.exists())
        # With the whole wait to spend, the same plan retires the lane.
        with budget.scope(budget.WorkBudget(121, lambda: self.ticks[0])):
            outcome = apply_retire_worktrees(plan, self.cfg, self.sb.home, Runner())
        self.assertEqual((outcome.retired, outcome.incomplete), (1, False))
        self.assertFalse(lane.exists())

    def test_a_retirement_the_budget_stops_midway_keeps_the_lanes_it_had_retired(self) -> None:
        first = self.sb.lane("claude-one")
        second = self.sb.lane("claude-two")
        self.enable_only("janitor_worktree_retire")
        real_recheck = lanes.recheck_for_removal
        calls: list = []

        def recheck(path, co, ctx, notes=None):
            # The fourth check is the second lane's, right before its removal.
            if len(calls) == 3:
                self.ticks[0] += 900
            calls.append(path)
            return real_recheck(path, co, ctx, notes)

        with budget.scope(budget.WorkBudget(self.WORK_BUDGET, lambda: self.ticks[0])), patch(
            "vacuum.lanes.recheck_for_removal", side_effect=recheck
        ), patch.object(sys, "platform", "darwin"):
            engine = VacuumEngine(self.cfg, self.sb.home, runner=Runner(),
                                  doctor_runner=self.doctor([self.sb.row(first), self.sb.row(second)]),
                                  monotonic=lambda: self.ticks[0])
            result = engine._run_step("janitor_worktree_retire", True, "cheap", {}, "normal", False)
        self.assertEqual(calls, [str(first), str(second), str(first), str(second)])
        self.assertEqual(result.status, StepStatus.FAILED)
        self.assertEqual(result.reason, "maintenance work budget exhausted")
        self.assertGreater(result.bytes_freed, 0)  # the first lane's bytes, kept
        self.assertFalse(first.exists())
        self.assertTrue(second.exists())


class TestInactiveRetirement(unittest.TestCase):
    """HH-286: a lane with no merged PR retires after retire_inactive_days, and nothing in it can be lost.

    The doctor never lists such a lane in cleaner_candidates, so every report here lists none."""

    def setUp(self) -> None:
        self.sb = Sandbox(self)
        self.cfg = self.sb.cfg()
        self.now = time.time() + 8 * 86400  # the lanes' files were written eight days ago
        self.lane = self.sb.lane("claude-idle")

    def row(self, lane=None, **over) -> dict:
        over.setdefault("pr_state", "NONE")
        over.setdefault("pr_number", None)
        return self.sb.row(lane or self.lane, **over)

    def doctor(self, rows, **top):
        return doctor_returning(self.sb.report(rows, now=self.now, candidates=[], **top))

    def plan(self, rows=None, runner=None, **top):
        return plan_retire_worktrees(self.cfg, self.sb.home, runner or Runner(), clock=lambda: self.now,
                                     doctor_runner=self.doctor(rows or [self.row()], **top))

    def assert_kept(self, needle: str, plan=None, lane=None) -> None:
        plan = plan or self.plan()
        self.assertEqual(plan.choices, [])
        self.assertIn(needle, refused_reason(plan, lane or self.lane))

    def test_it_retires_and_the_record_can_restore_it(self) -> None:
        head, branch = self.sb.head(self.lane), self.sb.branch(self.lane)
        runner = Runner()
        outcome = retire_worktrees(self.cfg, self.sb.home, runner, clock=lambda: self.now,
                                   doctor_runner=self.doctor([self.row()]), data_dir=Path(self.cfg["data_dir"]))
        self.assertEqual(outcome.retired, 1, outcome.detail)
        self.assertFalse(self.lane.exists())
        self.assertEqual(runner.removals(), [["git", "-C", str(self.sb.main), "worktree", "remove", str(self.lane)]])
        entry = json.loads((Path(self.cfg["data_dir"]) / lanes.ACTION_LOG_NAME).read_text(encoding="utf-8"))
        self.assertEqual((entry["action"], entry["branch"], entry["head_sha"], entry["store"]),
                         ("retired", branch, head, str(self.sb.main)))
        self.assertIn("inactive for 7 days or more", entry["reasons"])
        self.assertIn(f"HEAD kept by refs/remotes/origin/{branch} and refs/heads/{branch}", entry["reasons"])
        self.sb.git(entry["store"], "worktree", "add", "-q", entry["path"], entry["branch"])
        self.assertEqual(self.sb.head(self.lane), head)

    def test_the_age_is_the_configured_one_and_a_younger_lane_is_not_a_refusal(self) -> None:
        for days, idle, age, count in ((7, 7.0, 7.0, 1), (7, 6.9, 30.0, 0), (7, 30.0, 6.9, 0), (7, None, 30.0, 0),
                                       (20, 19.9, 30.0, 0)):
            self.cfg["lanes"]["retire_inactive_days"] = days
            plan = self.plan([self.row(idle_days=idle, lane_age_days=age)])
            self.assertEqual((len(plan.choices), plan.refused), (count, []), (days, idle, age))

    def test_pr_states(self) -> None:
        review = {"safety": "NEEDS-REVIEW", "pr_number": 7}
        for over in (
            {"pr_state": "N/A", "pr_basis": "default branch"},
            {"pr_state": "OPEN", "safety_reasons": ["open PR #7"], **review},
            {"pr_state": "BEYOND-MERGED", "safety_reasons": ["commits beyond merged PR #7 (1 commit)"], **review},
        ):
            self.assertEqual(len(self.plan([self.row(**over)]).choices), 1, over)
        for over, needle in (
            ({"pr_state": "UNKNOWN"}, "PR state is 'UNKNOWN'"),
            ({"pr_state": None}, "PR state is None"),
            ({"pr_state": "N/A", "pr_basis": "not a fleet GitHub repo"}, "no PR lookup was made"),
            ({"pr_state": "N/A"}, "no PR lookup was made"),
            ({"pr_state": "OPEN", "safety_reasons": ["open PR #7", "dirty: 1 tracked-modified, 0 untracked"], **review},
             "dirty"),
            ({"pr_state": "OPEN", "safety_reasons": [], **review}, "safety is 'NEEDS-REVIEW'"),
            ({"safety": "NEEDS-REVIEW"}, "safety is 'NEEDS-REVIEW'"),
            ({"safety": "UNKNOWN", "safety_reasons": ["open PR #7"]}, "safety is 'UNKNOWN'"),
            ({"head_sha": None}, "head sha"),
            ({"janitor_keep": True}, "keep marker"),
            ({"active": True}, "process is using"),
        ):
            self.assert_kept(needle, self.plan([self.row(**over)]))
        self.assert_kept("gh lookup", self.plan(gh_repos={REPO_SLUG: "failed"}))
        # A merged lane the doctor did not list belongs to the merged path and its own retention.
        plan = self.plan([self.row(pr_state="MERGED")])
        self.assertEqual((plan.choices, plan.refused), ([], []))

    def test_a_closed_pr_is_held_for_the_owner(self) -> None:
        plan = self.plan([self.row(pr_state="CLOSED", pr_number=7)])
        self.assert_kept("PR #7 was closed without merging; held for the owner to decide", plan)
        self.assertTrue(plan.refused[0]["held"])

    def test_head_must_be_on_origin_and_on_a_local_branch(self) -> None:
        branch = self.sb.branch(self.lane)
        # Another remote holds the commit; origin does not.
        self.sb.git(self.lane, "update-ref", f"refs/remotes/fork/{branch}", "HEAD")
        self.sb.git(self.lane, "update-ref", "-d", f"refs/remotes/origin/{branch}")
        self.assert_kept("HEAD is not reachable from a branch of origin")
        self.sb.git(self.lane, "update-ref", "-d", f"refs/remotes/fork/{branch}")
        self.assert_kept("unpushed commits: 1")
        # Origin holds it, and no local branch does.
        self.sb.git(self.lane, "update-ref", f"refs/remotes/origin/{branch}", "HEAD")
        self.sb.git(self.lane, "checkout", "-q", "--detach")
        self.sb.git(self.sb.main, "branch", "-q", "-D", branch)
        self.assert_kept("HEAD is not reachable from a local branch", self.plan([self.row(branch=None)]))
        self.sb.git(self.sb.main, "branch", "-q", "keeper", self.sb.head(self.lane))
        self.assertEqual(len(self.plan([self.row(branch=None)]).choices), 1)

    def test_an_unreadable_ref_listing_keeps_the_lane(self) -> None:
        class Broken(Runner):
            def __call__(self, argv, **kwargs):
                if "for-each-ref" in argv:
                    return subprocess.CompletedProcess(argv, 128, "", "fatal")
                return super().__call__(argv, **kwargs)

        self.assert_kept("for-each-ref: git exited 128", self.plan(runner=Broken()))

    def test_the_live_refusals_still_apply(self) -> None:
        for name, needle in ((".env", "ignored local state"), ("notes.txt", "untracked files"), (".janitor-keep", "keep marker")):
            (self.lane / name).write_text("x\n", encoding="utf-8")
            self.assert_kept(needle)
            (self.lane / name).unlink()
        self.assert_kept("working directory", self.plan(runner=Runner(lsof_paths=["/", str(self.lane)])))
        self.assert_kept("process check failed", self.plan(runner=Runner(lsof_rc=2)))
        self.assert_kept("treated as busy", self.plan(runner=Runner(pgrep_rc=2)))
        os.utime(self.lane / "README.md", (self.now - 86400, self.now - 86400))
        self.assert_kept("files changed within 7 days")
        os.utime(self.lane / "README.md", (self.now - 8 * 86400,) * 2)
        self.sb.git(self.lane, "update-index", "--skip-worktree", "README.md")
        self.assert_kept("index flags")
        self.sb.git(self.lane, "update-index", "--no-skip-worktree", "README.md")
        self.sb.git(self.sb.main, "worktree", "lock", str(self.lane))
        self.assert_kept("locked")

    def test_other_seats_live_work_is_never_retired(self) -> None:
        for rel in ("Code/App/.muse/worktrees/one", "apps/botfleet-two"):
            path = self.sb.home / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            self.sb.git(self.sb.main, "worktree", "add", "-q", "-b", "peer/" + path.name, str(path))
            self.sb.push(path)
            self.assert_kept("another seat's live work", self.plan([self.row(path)]), path)

    def test_the_inactive_rules_are_asked_again_at_the_removal(self) -> None:
        plan = self.plan()
        self.assertEqual(len(plan.choices), 1)
        branch = self.sb.branch(self.lane)
        self.sb.git(self.lane, "update-ref", f"refs/remotes/fork/{branch}", "HEAD")
        self.sb.git(self.lane, "update-ref", "-d", f"refs/remotes/origin/{branch}")
        outcome = apply_retire_worktrees(plan, self.cfg, self.sb.home, Runner(), clock=lambda: self.now)
        self.assertEqual(outcome.retired, 0)
        self.assertIn("not reachable from a branch of origin", outcome.detail)
        self.assertTrue(self.lane.exists())

    def test_planning_inactive_lanes_leaves_time_to_retire(self) -> None:
        """The sweep may not spend the whole step: merged lanes and the inactive ones it reached still go."""
        merged = self.sb.lane("claude-merged")
        more = [self.sb.lane(f"claude-idle-{n}") for n in range(5)]
        rows = [self.sb.row(merged)] + [self.row(lane) for lane in (self.lane, *more)]
        ticks = [0.0]
        real = lanes.recheck_for_removal

        def slow(path, co, ctx, notes=None, inactive=False):
            if notes is not None and inactive:
                ticks[0] += 60  # each inactive lane's planning takes a minute
            return real(path, co, ctx, notes, inactive)

        with budget.scope(budget.WorkBudget(390, lambda: ticks[0])), patch("vacuum.lanes.recheck_for_removal", side_effect=slow):
            outcome = retire_worktrees(
                self.cfg, self.sb.home, Runner(), clock=lambda: self.now,
                doctor_runner=doctor_returning(self.sb.report(rows, now=self.now, candidates=[str(merged)])))
        # Half of 390 s is 195 s: three lanes planned, the fourth cut off, and three never checked.
        self.assertEqual((outcome.retired, outcome.incomplete), (4, True), outcome.detail)
        self.assertFalse(merged.exists())
        self.assertIn("3 inactive lanes not checked for lack of time", outcome.detail)
        # Too little time to plan and still remove: nothing is started, and the step does not fail.
        with budget.scope(budget.WorkBudget(140, lambda: ticks[0])):
            plan = self.plan([self.row(lane) for lane in (self.lane, *more) if lane.exists()])
        self.assertEqual((plan.ok, plan.choices, plan.deferred), (True, [], 3))


class TestXcodeOutput(unittest.TestCase):
    """HH-286: Xcode build output goes from a lane idle for retire_inactive_days, unsaved edits or not."""

    def setUp(self) -> None:
        self.sb = Sandbox(self)
        self.cfg = self.sb.cfg()
        self.now = time.time() + 8 * 86400
        self.lane = self.sb.lane("claude-xcode")
        (self.lane / "README.md").write_text("unsaved edit\n", encoding="utf-8")

    def build(self, rel: str, *extra: str) -> Path:
        root = self.lane / rel
        TestDerivedDataContents.put(root, "Build/Intermediates.noindex/a.o", "ModuleCache.noindex/m.pcm", "info.plist", *extra)
        return root

    def row(self, **over) -> dict:
        over = {"pr_state": "OPEN", "safety": "NEEDS-REVIEW", "dirty_tracked": 1, **over}
        return self.sb.row(self.lane, **over)

    def run_step(self, runner=None, dry_run=False, now=None, **over):
        now = now or self.now
        engine = VacuumEngine(self.cfg, self.sb.home, runner=runner or Runner(), clock=lambda: now,
                              doctor_runner=doctor_returning(self.sb.report([self.row(**over)], now=now, candidates=[])))
        return engine, engine._pressure_apps_deps(dry_run=dry_run)

    def assert_kept(self, root: Path, needle: str, **kwargs) -> None:
        engine, _ = self.run_step(dry_run=True, **kwargs)
        reasons = [a["reason"] for a in engine.plan if a["action"] == "refused"]
        self.assertTrue(any(needle in r for r in reasons), (needle, reasons))
        self.run_step(**kwargs)
        self.assertTrue((root / "Build/Intermediates.noindex/a.o").is_file(), needle)

    def test_it_goes_whatever_it_is_called_and_the_edits_stay(self) -> None:
        roots = [self.build(rel) for rel in (".verification/DerivedData", "ios/.derived-data-mac", ".clutch-verification/iphone", "a/b/c")]
        deep = self.build("a/b/x/d")
        (self.lane / "node_modules").mkdir()
        (self.lane / "node_modules" / "pkg.js").write_text("x\n", encoding="utf-8")
        (self.lane / ".verification" / "shot.png").write_text("proof\n", encoding="utf-8")
        _engine, (freed, reason, status) = self.run_step()
        self.assertEqual(status, StepStatus.RAN, reason)
        self.assertGreater(freed, 0)
        self.assertEqual([r for r in roots if r.exists()], [])
        self.assertTrue(deep.exists(), "four folders down is past the search")
        self.assertEqual((self.lane / "README.md").read_text(encoding="utf-8"), "unsaved edit\n")
        self.assertTrue((self.lane / ".verification" / "shot.png").exists())
        self.assertTrue((self.lane / "node_modules" / "pkg.js").exists(), "node_modules still needs a clean tree")
        rows = (Path(self.cfg["data_dir"]) / lanes.ACTION_LOG_NAME).read_text(encoding="utf-8").splitlines()
        self.assertEqual({json.loads(r)["path"] for r in rows}, {str(r) for r in roots})

    def test_a_clean_lane_loses_both_kinds(self) -> None:
        self.sb.git(self.lane, "checkout", "-q", "README.md")
        root = self.build("ios/.dd")
        (self.lane / "node_modules").mkdir()
        (self.lane / "node_modules" / "pkg.js").write_text("x\n", encoding="utf-8")
        self.run_step(dirty_tracked=0)
        self.assertFalse(root.exists())
        self.assertFalse((self.lane / "node_modules").exists())

    def test_report_facts_keep_it(self) -> None:
        root = self.build("dd")
        for over, needle in (
            # A lane too young for this is judged by the dependency rule alone, which names its own reason.
            ({"idle_days": 6.9}, "tracked tree is not known clean"),
            ({"lane_age_days": 6.9}, "tracked tree is not known clean"),
            ({"locked": True}, "tracked tree is not known clean"),
            ({"location_class": "MANAGED"}, ""),
            ({"janitor_keep": True}, "keep marker"),
            ({"cwd_procs": [1]}, "process is using"),
            ({"head_sha": SHA_A}, "HEAD moved"),
        ):
            if needle:
                self.assert_kept(root, needle, **over)
            else:  # a harness worktree is not even listed
                self.run_step(**over)
                self.assertTrue(root.exists(), over)

    def test_contents_that_are_not_xcodes_keep_it(self) -> None:
        for name, needle in (("proof/shot.png", "not Xcode's own output"), ("notes.txt", "not Xcode's own output"),
                             ("Build/.janitor-keep", "keep marker")):
            root = self.build("shots", name)
            self.assert_kept(root, needle)
            shutil.rmtree(root)
        root = self.build("spm")
        nested_clone(root / "SourcePackages" / "checkouts" / "Pkg")
        self.assert_kept(root, "nested git repository")

    def test_a_folder_that_only_looks_the_part_is_not_a_target(self) -> None:
        real = self.sb.root / "elsewhere"
        TestDerivedDataContents.put(real, "ModuleCache.noindex/m.pcm")
        (self.lane / "linked").symlink_to(real)
        TestDerivedDataContents.put(self.lane / "DerivedData", "Build/Products/app")
        (self.lane / "half").mkdir()
        (self.lane / "half" / "ModuleCache.noindex").symlink_to(real / "ModuleCache.noindex")
        self.assertEqual(lanes.find_xcode_output(str(self.lane)), [])
        nested_clone(self.lane / "clone")
        TestDerivedDataContents.put(self.lane / "clone" / "dd", "ModuleCache.noindex/m.pcm")
        self.assertEqual(lanes.find_xcode_output(str(self.lane)), [])

    def test_a_tracked_file_inside_keeps_it(self) -> None:
        root = self.build("dd")
        self.sb.git(self.lane, "add", "dd/info.plist")
        self.sb.git(self.lane, "commit", "-q", "-m", "track one")
        self.assert_kept(root, "git tracks files in it")

    def test_a_keep_marker_above_it_keeps_it(self) -> None:
        root = self.build(".verification/dd")
        (self.lane / ".verification" / ".janitor-keep").write_text("", encoding="utf-8")
        self.assert_kept(root, "keep marker in")

    def test_a_recent_change_inside_or_in_the_source_keeps_it(self) -> None:
        root = self.build("dd")
        recent = (self.now - 86400, self.now - 86400)
        os.utime(root / "Build/Intermediates.noindex/a.o", recent)
        self.assert_kept(root, "build output changed within 7 days")
        os.utime(root / "Build/Intermediates.noindex/a.o", (self.now - 8 * 86400,) * 2)
        os.utime(self.lane / "README.md", recent)
        self.assert_kept(root, "files changed within 7 days")
        os.utime(self.lane / "README.md", (self.now - 8 * 86400,) * 2)
        self.run_step()
        self.assertFalse(root.exists())

    def test_open_files_and_failed_looks_keep_it(self) -> None:
        root = self.build("dd")

        class Open(Runner):
            """The working-directory look answers; the system-wide listing gives what the test says."""

            def __init__(self, rc=0, paths=("/bin/sh",)):
                super().__init__()
                self.rc, self.paths = rc, paths

            def __call__(self, argv, **kwargs):
                if argv == ["lsof", "-F", "pfn"]:
                    if self.rc is None:
                        raise subprocess.TimeoutExpired(argv, 1)
                    return subprocess.CompletedProcess(argv, self.rc, "p1\n" + "".join(f"f3\nn{p}\n" for p in self.paths), "")
                return super().__call__(argv, **kwargs)

        for runner, needle in (
            (Open(paths=("/bin/sh", str(root / "info.plist"))), "has a file open in the lane"),
            (Open(paths=(str(self.lane / "tool"),)), "has a file open in the lane"),
            (Open(rc=1), "open-file check failed: lsof exited 1"),
            (Open(rc=None), "open-file check failed"),
            (Open(paths=()), "open-file check failed: lsof listed no open files"),
        ):
            self.assert_kept(root, needle, runner=runner)
        for runner in (Runner(pgrep_rc=0), Runner(pgrep_rc=2), Runner(lsof_rc=2), Runner(lsof_paths=[str(self.lane)])):
            self.run_step(runner=runner)
            self.assertTrue(root.exists())
        self.run_step(runner=Open(paths=(str(self.lane) + "-other/file",)))
        self.assertFalse(root.exists())

    def test_a_relative_open_name_is_read_against_its_process_folder(self) -> None:
        names = lanes._open_names("p1\nfcwd\nn/Top\nf3\nnlanes/x/dd/a.o\nf4\nnlocalhost:80\np2\nf3\nn./b\nf4\nn/abs\n")
        self.assertEqual(names, ["/top", "/top/lanes/x/dd/a.o", "/top/localhost:80", "/abs"])

    def test_open_file_look_refuses_without_a_usable_lsof_or_path(self) -> None:
        runner = Runner()
        with patch.object(lanes.budget, "_stuck_executables", {"lsof"}):
            self.assertIn("lsof is stuck", lanes._live_open_files(str(self.lane), self.sb.ctx(runner=runner)))
        self.assertEqual(runner.calls, [])
        self.assertIn("lsof escapes", lanes._live_open_files(str(self.lane) + "-\u00e9", self.sb.ctx(runner=runner)))
        self.assertEqual(runner.calls, [])

    def test_another_seats_live_work_keeps_it(self) -> None:
        path = self.sb.home / "apps" / "botfleet-one"
        self.sb.git(self.sb.main, "worktree", "add", "-q", "-b", "peer/one", str(path))
        self.lane = path
        self.assert_kept(self.build("dd"), "another seat's live work")


# --------------------------------------------------------------------------- CLI dry run


class TestCliDryRun(unittest.TestCase):
    """robotic-vacuum.py --dry-run in a subprocess with a fake HOME and a fake doctor: pure JSON, nothing written."""

    def setUp(self) -> None:
        self.sb = Sandbox(self)
        self.lane = self.sb.lane("claude-cli")
        self.report_path = self.sb.root / "report.json"
        self.report_path.write_text(json.dumps(self.sb.report([self.sb.row(self.lane)])), encoding="utf-8")
        script = self.sb.root / "fake-doctor.py"
        script.write_text(
            textwrap.dedent(
                """
                import datetime, json, sys
                data = json.load(open(sys.argv[1]))
                data["generated_at"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
                print(json.dumps(data))
                """
            ),
            encoding="utf-8",
        )
        self.data_dir = self.sb.home / "Library" / "Application Support" / "HogHunter" / "RoboticVacuum"
        self.data_dir.mkdir(parents=True)
        cfg = self.sb.cfg()
        only_step(cfg, "janitor_worktree_retire")
        (self.data_dir / "config.json").write_text(
            json.dumps(
                {
                    "steps": cfg["steps"],
                    "housekeeper_lock": str(self.sb.root / "lock"),
                    "janitor": {"max_swap_pct_hard": 101},  # swap above 98 percent would also read as "hard" load
                }
            ),
            encoding="utf-8",
        )
        self.env = dict(
            os.environ,
            HOME=str(self.sb.home),
            PYTHONDONTWRITEBYTECODE="1",
            JANITOR_MAX_LOAD="1000000",  # a busy host must not turn the retire step into a "hard load" skip
        )
        self.env[lanes.DOCTOR_ENV_VAR] = f"{sys.executable} {script} {self.report_path}"

    def run_cli(self, *args: str):
        return subprocess.run(
            [sys.executable, str(REPO / "scripts" / "robotic-vacuum.py"), *args],
            capture_output=True,
            text=True,
            env=self.env,
            timeout=300,
        )

    def test_run_now_dry_run_prints_json_and_writes_nothing(self) -> None:
        res = self.run_cli("--run-now", "janitor", "--dry-run")
        self.assertEqual(res.returncode, 0, res.stderr)
        out = json.loads(res.stdout)
        self.assertTrue(out["dry_run"])
        self.assertEqual(len(out["records"]), 1)
        self.assertTrue(self.lane.exists())
        for name in ("history.json", "scheduler-state.json", "status.json", "alert-state.json", lanes.ACTION_LOG_NAME):
            self.assertFalse((self.data_dir / name).exists(), name)
        if sys.platform == "darwin":
            self.assertEqual([a["action"] for a in out["plan"] if a["step_id"] == "janitor_worktree_retire"][:1], ["would-retire"])

    def test_tick_dry_run_prints_json_and_writes_nothing(self) -> None:
        res = self.run_cli("--tick", "scheduler", "--dry-run")
        self.assertEqual(res.returncode, 0, res.stderr)
        out = json.loads(res.stdout)
        self.assertTrue(out["dry_run"])
        self.assertEqual(set(out["due"]), {"watch", "janitor", "full"})
        self.assertTrue(self.lane.exists())
        for name in ("history.json", "scheduler-state.json", "status.json", "alert-state.json"):
            self.assertFalse((self.data_dir / name).exists(), name)

    def test_bare_dry_run_means_the_whole_tick(self) -> None:
        res = self.run_cli("--dry-run")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("due", json.loads(res.stdout))

    def test_dry_run_does_not_combine_with_other_commands(self) -> None:
        for extra in (["--status"], ["--check-alerts"], ["--set-step", "npm_cache", "off"]):
            res = self.run_cli("--dry-run", *extra)
            self.assertEqual(res.returncode, 2, extra)
            self.assertEqual(res.stdout, "")
        self.assertFalse((self.data_dir / "history.json").exists())

    def test_dry_run_never_notifies_and_never_writes_alert_or_history_state(self) -> None:
        """The leak this guards: a dry run on a Mac once posted 'Robotic Vacuum is not loaded' for real.  The
        script runs in this process with every way to a banner patched, and an unloaded Vacuum, which is the
        state that makes evaluate_alerts want to notify."""
        cli = load_cli_module()
        runs = (["--dry-run"], ["--tick", "scheduler", "--dry-run"], ["--run-now", "janitor", "--dry-run"])
        for argv in runs:
            with contextlib.ExitStack() as stack:
                stack.enter_context(patch.dict(os.environ, self.env))
                notify = stack.enter_context(patch("vacuum.alerts.notify_macos"))
                cli_notify = stack.enter_context(patch.object(cli, "notify_macos"))
                evaluate = stack.enter_context(patch("vacuum.alerts.evaluate_alerts"))
                cli_evaluate = stack.enter_context(patch.object(cli, "evaluate_alerts"))
                stack.enter_context(patch("vacuum.alerts.launchd_loaded", return_value=False))
                out = stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
                self.assertEqual(cli.main(argv), 0, argv)
            self.assertTrue(json.loads(out.getvalue())["dry_run"], argv)
            for mock in (notify, cli_notify, evaluate, cli_evaluate):
                mock.assert_not_called()
            for name in ("alert-state.json", "history.json"):
                self.assertFalse((self.data_dir / name).exists(), (argv, name))

    def test_dry_run_switches_notifications_off_for_anything_it_starts(self) -> None:
        cli = load_cli_module()
        with patch.dict(os.environ, self.env):
            os.environ.pop(alerts.NO_NOTIFY_ENV, None)
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(cli.main(["--dry-run", "--run-now", "janitor"]), 0)
            self.assertTrue(alerts.notifications_suppressed())


def load_cli_module():
    """scripts/robotic-vacuum.py as a module, so main() runs in this process where notify_macos can be patched.
    It binds notify_macos at import, which is the leak guard installed above."""
    spec = importlib.util.spec_from_file_location("robotic_vacuum_cli", REPO / "scripts" / "robotic-vacuum.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# --------------------------------------------------------------------------- no identity, no real HOME


class TestGitIdentityIndependence(unittest.TestCase):
    """The Ubuntu runner has no global git identity.  user.useConfigOnly makes this machine behave the same
    way (git then refuses to guess a name and address), whatever the Mac's own ~/.gitconfig holds."""

    def bare_machine(self) -> dict:
        home = tempfile.mkdtemp(prefix="hhbare-")
        self.addCleanup(shutil.rmtree, home, True)
        env = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_AUTHOR", "GIT_COMMITTER", "GIT_CONFIG"))}
        env.update(
            HOME=home,
            GIT_CONFIG_NOSYSTEM="1",
            GIT_CONFIG_COUNT="1",
            GIT_CONFIG_KEY_0="user.useConfigOnly",
            GIT_CONFIG_VALUE_0="true",
        )
        return env

    def start_bare_machine(self) -> None:
        patcher = patch.dict(os.environ, self.bare_machine(), clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)  # before anything that starts a later patcher, so it unwinds last
        probe = Path(os.environ["HOME"]) / "probe"
        probe.mkdir()
        subprocess.run(["git", "-C", str(probe), "init", "-q"], check=True, capture_output=True)
        (probe / "f").write_text("x\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(probe), "add", "f"], check=True, capture_output=True)
        res = subprocess.run(["git", "-C", str(probe), "commit", "-q", "-m", "x"], capture_output=True, text=True)
        if res.returncode == 0:
            self.skipTest("this git guesses an identity even with user.useConfigOnly")

    def test_nested_clone_commits_without_any_machine_identity(self) -> None:
        self.start_bare_machine()
        root = Path(os.environ["HOME"])
        clone = nested_clone(root / "clone")
        log = subprocess.run(["git", "-C", str(clone), "log", "--format=%an"], capture_output=True, text=True, env=dict(os.environ, **git_identity_env()))
        self.assertEqual(log.stdout.strip(), "Vacuum Test")

    def test_sandbox_commits_without_any_machine_identity(self) -> None:
        self.start_bare_machine()
        sb = Sandbox(self)
        lane = sb.lane("claude-bare")
        sb.commit(lane)
        self.assertEqual(sb.git(lane, "log", "-1", "--format=%an"), "Vacuum Test")

    def test_the_run_itself_has_no_real_home_or_global_config(self) -> None:
        self.assertEqual(os.environ["HOME"], FAKE_HOME)
        self.assertEqual(Path.home(), Path(FAKE_HOME))
        self.assertEqual(os.environ["GIT_CONFIG_GLOBAL"], os.devnull)
        self.assertEqual(os.environ["GIT_CONFIG_NOSYSTEM"], "1")
        self.assertTrue(alerts.notifications_suppressed())
        for name in AMBIENT_ENV:
            self.assertNotIn(name, os.environ, name)


# --------------------------------------------------------------------------- keep regex from fleet-apps.json


class TestKeepRegex(unittest.TestCase):
    def home(self) -> Path:
        td = tempfile.mkdtemp(prefix="hhkeep-")
        self.addCleanup(shutil.rmtree, td, True)
        return Path(td)

    def registry(self, home: Path, text: str) -> None:
        path = home / "apps" / "lane-tools"
        path.mkdir(parents=True)
        (path / "fleet-apps.json").write_text(text, encoding="utf-8")

    def seats(self, home: Path) -> set:
        pattern = default_keep_worktree_regex(home, env={})
        inner = re.search(r"-\(([^)]*)\)\)\$$", pattern)
        self.assertIsNotNone(inner, pattern)
        return set(inner.group(1).split("|"))

    FULL = {"claude", "codex", "live", "antigravity", "cursor", "monet", "grok", "grok-build", "deepseek", "minimax", "mm"}

    def test_unreachable_file_keeps_the_whole_list(self) -> None:
        self.assertEqual(self.seats(self.home()), self.FULL)

    def test_retired_seats_leave_the_list_and_nothing_is_added(self) -> None:
        home = self.home()
        self.registry(
            home,
            json.dumps(
                {
                    "seats": [
                        {"tag": "CLAUDE", "worktreeSuffix": "claude"},
                        {"tag": "MONET", "worktreeSuffix": "monet", "retired": True},
                        {"tag": "DSH", "worktreeSuffix": "deepseek", "retired": True},
                        {"tag": "CLUTCH", "worktreeSuffix": "clutch"},
                        {"tag": "HARNESS", "worktreeSuffix": "harness", "retired": True},
                    ]
                }
            ),
        )
        seats = self.seats(home)
        self.assertEqual(seats, self.FULL - {"monet", "deepseek"})
        self.assertNotIn("clutch", seats)

    def test_a_suffix_shared_with_an_active_seat_stays(self) -> None:
        home = self.home()
        self.registry(
            home,
            json.dumps(
                {
                    "seats": [
                        {"tag": "A", "worktreeSuffix": "cursor", "retired": True},
                        {"tag": "B", "worktreeSuffix": "cursor"},
                    ]
                }
            ),
        )
        self.assertEqual(self.seats(home), self.FULL)

    def test_bad_files_change_nothing(self) -> None:
        for text in ("not json", "[]", '{"seats": 5}', '{"seats": [5, {"worktreeSuffix": 3}]}', ""):
            home = self.home()
            self.registry(home, text)
            self.assertEqual(self.seats(home), self.FULL, text)

    def test_env_path_is_used(self) -> None:
        home = self.home()
        elsewhere = home / "elsewhere.json"
        elsewhere.write_text(json.dumps({"seats": [{"worktreeSuffix": "mm", "retired": True}]}), encoding="utf-8")
        pattern = default_keep_worktree_regex(home, env={"FLEET_APPS_JSON": str(elsewhere)})
        self.assertNotIn("|mm)", pattern)



class TestBoundedWork(unittest.TestCase):
    """Deadline tests use temporary trees and injected time, never live cleaners."""

    def test_single_wide_directory_stops_enumerating_at_deadline(self):
        from vacuum import budget
        ticks = [0.0]
        visited = [0]
        class Entry:
            name = "file"
            path = "file"
            def is_dir(self, **kwargs):
                return False
        class Listing:
            def __enter__(self):
                return self
            def __exit__(self, *args):
                pass
            def __iter__(self):
                for _ in range(1000000):
                    ticks[0] += 1
                    visited[0] += 1
                    yield Entry()
        with budget.scope(budget.WorkBudget(20, lambda: ticks[0])):
            with patch("vacuum.lanes.os.scandir", return_value=Listing()):
                with self.assertRaises(budget.BudgetExceeded):
                    list(lanes._walk_dirs("fake", 1000000))
        self.assertLessEqual(visited[0], 20)

    def test_du_timeout_is_clamped_and_cannot_fall_back_to_unbounded_walk(self):
        from vacuum import budget
        ticks = [0.0]
        def runner(argv, **kwargs):
            self.assertEqual(kwargs["timeout"], 3)
            ticks[0] = 3
            raise subprocess.TimeoutExpired(argv, kwargs["timeout"])
        with budget.scope(budget.WorkBudget(3, lambda: ticks[0])):
            with self.assertRaises(budget.BudgetExceeded):
                lanes.dir_size_bytes("fake", runner)

    def test_delete_stops_between_entries_and_counts_completed_unlinks(self):
        from vacuum import budget
        with tempfile.TemporaryDirectory() as td:
            target = Path(td) / "node_modules"
            target.mkdir()
            for i in range(10):
                (target / str(i)).write_bytes(b"abc")
            ticks = [0.0]
            counts = []
            unlink = os.unlink
            def slow_unlink(*args, **kwargs):
                unlink(*args, **kwargs)
                ticks[0] += 1
            with budget.scope(budget.WorkBudget(2, lambda: ticks[0])):
                with patch("vacuum.lanes.os.unlink", side_effect=slow_unlink):
                    with self.assertRaises(budget.BudgetExceeded):
                        lanes.remove_dependency_tree(str(target), counts.append)
            self.assertEqual(counts, [3, 6])
            self.assertEqual(len(list(target.iterdir())), 8)

    def test_delete_never_follows_a_child_symlink(self):
        with tempfile.TemporaryDirectory() as td:
            outside = Path(td) / "outside"
            outside.mkdir()
            (outside / "history").write_text("keep")
            target = Path(td) / "node_modules"
            target.mkdir()
            (target / "link").symlink_to(outside)
            lanes.remove_dependency_tree(str(target))
            self.assertEqual((outside / "history").read_text(), "keep")

    def test_nested_calls_share_deadline_and_later_runs_get_fresh_budget(self):
        from vacuum import budget
        ticks = [0.0]
        class Host:
            _work_budget_seconds = 10
            _monotonic = staticmethod(lambda: ticks[0])
            @budget.bounded_run
            def outer(self):
                first = budget.current().deadline
                ticks[0] += 4
                return first, self.inner()
            @budget.bounded_run
            def inner(self):
                return budget.current().deadline
        host = Host()
        self.assertEqual(host.outer(), (10, 10))
        self.assertEqual(host.outer(), (14, 14))
        self.assertIsNone(budget.current())

    def test_completed_target_checkpoint_survives_next_target_budget_stop(self):
        from types import SimpleNamespace
        from vacuum import budget
        from vacuum.models import RunRecord
        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            one = home / "node_modules"
            two = home / ".next"
            one.mkdir()
            two.mkdir()
            (one / "blob").write_bytes(b"abc")
            (two / "blob").write_bytes(b"untouched")
            ticks = [0.0]
            snapshots = []
            engine = VacuumEngine({"housekeeper_lock": str(home / "lock"), "data_dir": str(home / "data")},
                                  home, on_step=lambda record: snapshots.append(record.as_dict()))
            engine._active_record = RunRecord("test", TriggerKind.MANUAL, 0)
            choice = SimpleNamespace(targets=[{"path": "node_modules"}, {"path": ".next"}])
            real_remove = lanes.remove_dependency_tree
            def remove(path, on_bytes):
                value = real_remove(path, on_bytes)
                ticks[0] = 2
                return value
            with budget.scope(budget.WorkBudget(1, lambda: ticks[0])):
                with patch("vacuum.engine.sys.platform", "darwin"), \
                     patch.object(engine, "_lane_report", return_value=SimpleNamespace(ok=True)), \
                     patch("vacuum.lanes.dependency_candidates", return_value=([(td, {})], [])), \
                     patch("vacuum.lanes.evaluate_dependency_lane", return_value=(choice, "")), \
                     patch("vacuum.lanes.deletable_target", side_effect=lambda lane, rel: (str(home / rel), "")), \
                     patch("vacuum.lanes.dir_size_bytes", return_value=1024), \
                     patch("vacuum.lanes.remove_dependency_tree", side_effect=remove):
                    result = engine._run_step("pressure_apps_deps", True, "cheap", {}, "normal", False)
            self.assertEqual(result.status, StepStatus.FAILED)
            self.assertIn("budget exhausted", result.reason)
            self.assertEqual(result.bytes_freed, 3)
            self.assertTrue(any(s["bytes_freed"] == 3 for s in snapshots))
            self.assertFalse(one.exists())
            self.assertTrue((two / "blob").exists())

    def test_drain_checkpoint_keeps_lock_and_finishes_after_children_stop(self):
        from vacuum import budget
        for worked, dry_run, expected in ((True, False, "partial"), (False, False, "failed"),
                                          (True, True, "partial")):
            with tempfile.TemporaryDirectory() as td:
                home = Path(td)
                lock = home / "lock"
                ticks = [0.0]
                snapshots = []
                cfg = {"housekeeper_lock": str(lock), "steps": {"pm2_logs": {"enabled": True}}}
                def checkpoint(record):
                    self.assertTrue(lock.is_dir())
                    self.assertEqual(record.ended_at, 0)
                    snapshots.append(record.as_dict())
                engine = VacuumEngine(cfg, home, monotonic=lambda: ticks[0], on_step=checkpoint)
                proc = unittest.mock.Mock(pid=4242)
                attempts = []
                def drain(_proc):
                    self.assertTrue(lock.is_dir())
                    self.assertEqual(engine._active_record.ended_at, 0)
                    attempts.append(_proc)
                    ticks[0] += 31
                    if len(attempts) == 1:
                        return False
                    budget._children.pop(proc.pid)
                    return True
                real_barrier = budget.child_barrier
                def barrier(**kwargs):
                    return real_barrier(sleep=lambda seconds: None, **kwargs)
                with patch.object(budget, "_children", {proc.pid: proc}), \
                     patch("vacuum.budget.kill_group", side_effect=drain), \
                     patch("vacuum.budget.child_barrier", side_effect=barrier), \
                     patch("vacuum.engine.sample_mac", return_value={"load1": 0, "swap_used_pct": 0}), \
                     patch.object(engine, "_dispatch", return_value=(0, "fixture", StepStatus.RAN if worked else StepStatus.SKIPPED)):
                    record = engine.run_single_step("pm2_logs", dry_run=dry_run)
                self.assertEqual(len(attempts), 2)
                self.assertFalse(lock.exists())
                self.assertGreater(record.ended_at, 0)
                self.assertEqual(record.outcome, expected)
                notices = [s for s in record.steps if s.step_id == "child_shutdown"]
                self.assertEqual(len(notices), 1)
                self.assertEqual(notices[0].status, StepStatus.FAILED)
                self.assertIn("lock retained", notices[0].reason)
                if dry_run:
                    self.assertEqual(snapshots, [])
                else:
                    self.assertEqual(snapshots[-1]["current_step"], "child_shutdown")
                    self.assertEqual(snapshots[-1]["ended_at"], 0)

    def test_drain_wait_notices_are_rate_limited(self):
        from vacuum import budget
        ticks = [0.0]
        notices = []
        moments = iter((31, 32, 61, 62, 63))
        def drain(proc):
            ticks[0] = next(moments)
            return ticks[0] == 63
        with patch.object(budget, "_children", {4242: object()}), \
             patch("vacuum.budget.kill_group", side_effect=drain):
            with budget.child_barrier(on_wait=notices.append, monotonic=lambda: ticks[0], sleep=lambda _: None):
                pass
        self.assertEqual(notices, [31, 61])

    def test_watchdog_shutdown_refuses_new_children(self):
        from vacuum import budget
        with patch.object(budget, "_shutdown", False), patch.object(budget, "_children", {}):
            self.assertTrue(budget.terminate_all())
            with patch("vacuum.budget.subprocess.Popen") as popen:
                with self.assertRaises(budget.BudgetExceeded):
                    budget.spawn(["never-start"])
                popen.assert_not_called()

    def test_unproven_group_or_unreaped_leader_retains_ownership(self):
        from vacuum import budget
        for wait_error in (None, subprocess.TimeoutExpired("owned leader", 5)):
            proc = unittest.mock.Mock()
            proc.pid = 4242
            if wait_error is not None:
                proc.wait.side_effect = wait_error
            with patch.object(budget, "_children", {proc.pid: proc}), \
                 patch("vacuum.budget.os.killpg"), \
                 patch("vacuum.budget.group_stopped", return_value=False):
                self.assertFalse(budget.kill_group(proc))
                self.assertIn(proc.pid, budget._children)
                proc.stdout.close.assert_not_called()
                proc.stderr.close.assert_not_called()

    def test_detached_grandchild_holding_pipes_cannot_wedge_group_cleanup(self):
        from vacuum import budget
        import signal
        # This fixture deliberately escapes containment.  The test owns and
        # kills that session explicitly; production group cleanup cannot claim
        # ownership of a descendant that has moved to a different session.
        with tempfile.TemporaryDirectory() as td:
            pid_file = Path(td) / "detached.pid"
            escaped = ("import os,pathlib,time; os.setsid(); "
                       "pathlib.Path(%r).write_text(str(os.getpid())); time.sleep(60)" % str(pid_file))
            child = ("import subprocess,sys,time; "
                     "subprocess.Popen([sys.executable,'-c',%r]); time.sleep(60)" % escaped)
            leader = ("import subprocess,sys,time; "
                      "subprocess.Popen([sys.executable,'-c',%r]); time.sleep(60)" % child)
            proc = budget.spawn([sys.executable, "-c", leader], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True)
            detached_pid = None
            try:
                # Three nested interpreter starts can take seconds on a loaded
                # Mac, and a longer wait only delays a real failure.
                deadline = time.monotonic() + 15
                while not pid_file.exists() and time.monotonic() < deadline:
                    time.sleep(.01)
                self.assertTrue(pid_file.exists(), "detached fixture never became ready")
                detached_pid = int(pid_file.read_text())
                with self.assertRaises(subprocess.TimeoutExpired):
                    proc.communicate(timeout=.05)
                # Retry as child_barrier does, since one ps snapshot can catch a
                # SIGKILLed member before it is a zombie.  One attempt takes at
                # most about 7 s (the 5 s leader wait and the 2 s ps), so retries
                # start no later than 8 s and the bound is 15 s: far below the
                # 60 s for which the escaped session holds the pipes.
                started = time.monotonic()
                stopped = budget.kill_group(proc)
                while not stopped and time.monotonic() - started < 8:
                    time.sleep(.1)
                    stopped = budget.kill_group(proc)
                elapsed = time.monotonic() - started
                self.assertTrue(stopped, "owned group was never proven stopped")
                self.assertLess(elapsed, 15)
                self.assertNotIn(proc.pid, budget._children)
                self.assertTrue(proc.stdout.closed)
                self.assertTrue(proc.stderr.closed)
                # The escaped session remains alive: pipe ownership is not a
                # claim that it belonged to the group we just stopped.
                os.kill(detached_pid, 0)
                with budget.child_barrier():
                    pass
            finally:
                budget.kill_group(proc)
                if detached_pid is None and pid_file.exists():
                    detached_pid = int(pid_file.read_text())
                if detached_pid is not None:
                    try:
                        os.killpg(detached_pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass

    def test_leader_exit_cleans_child_and_grandchild_group(self):
        from vacuum import budget
        # Both descendants close inherited pipes; leader exit alone therefore
        # returns communicate() immediately while the descendants still run.
        # The leader exits only once the grandchild runs, and the grandchild
        # writes its marker only after the test releases it, once run_process
        # has returned.  A marker therefore means group cleanup left the
        # grandchild running, however long ps took to answer.  The waits
        # are long but bounded: a grandchild that stops waiting writes no
        # marker and would hide a leak, and one run on a Mac at a load average
        # near 950 took 47 s.
        with tempfile.TemporaryDirectory() as td:
            ready = str(Path(td) / "ready")
            release = str(Path(td) / "release")
            marker = Path(td) / "unexpected"
            grandchild = ("import pathlib,time\n"
                          "pathlib.Path(%r).write_text('ready')\n"
                          "release = pathlib.Path(%r)\n"
                          "deadline = time.monotonic() + 60\n"
                          "while not release.exists() and time.monotonic() < deadline:\n"
                          "    time.sleep(.02)\n"
                          "if release.exists():\n"
                          "    pathlib.Path(%r).write_text('leaked')\n" % (ready, release, str(marker)))
            child = "import subprocess,sys,time; subprocess.Popen([sys.executable,'-c',%r],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL); time.sleep(30)" % grandchild
            leader = ("import pathlib,subprocess,sys,time\n"
                      "subprocess.Popen([sys.executable,'-c',%r],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)\n"
                      "ready = pathlib.Path(%r)\n"
                      "deadline = time.monotonic() + 30\n"
                      "while not ready.exists() and time.monotonic() < deadline:\n"
                      "    time.sleep(.02)\n" % (child, ready))
            try:
                try:
                    budget.run_process([sys.executable, "-c", leader], capture_output=True, text=True, timeout=40)
                except ChildProcessError:
                    # A zombie group still visible to kill(0) is fail-closed; it
                    # cannot be mistaken for proven shutdown and release a lock.
                    pass
                self.assertTrue(Path(ready).exists(), "grandchild never started")
                Path(release).write_text("release")
                time.sleep(1.5)
                self.assertFalse(marker.exists(), "group cleanup left the grandchild running")
            finally:
                budget.terminate_all()
                # This test's watchdog simulation must not poison other tests.
                budget._shutdown = False

    # HH-258.  2026-12-03 an lsof stuck in the kernel on a dead FSKit mount kept
    # its group "alive", and the tick's watchdog held the lock 13 hours for it.

    @staticmethod
    def _ps(rows: str):
        return subprocess.CompletedProcess(["ps"], 0, rows, "")

    def _stopped(self, rows: str) -> bool:
        from vacuum import budget
        with patch("vacuum.budget.os.killpg"), \
             patch("vacuum.budget.subprocess.run", return_value=self._ps(rows)) as ps:
            answer = budget.group_stopped(4242)
        # ucomm, the name the kernel took from the executed file, never comm:
        # on macOS comm is argv[0], which a process sets itself.
        self.assertEqual(ps.call_args.args[0], ["ps", "-axo", "pgid=,stat=,ucomm="])
        return answer

    def test_a_group_of_only_stuck_lsof_counts_as_stopped(self):
        self.assertTrue(self._stopped("4242 U lsof            \n4242 U+ lsof\n77 S zsh\n"))
        self.assertTrue(self._stopped("4242 S lsof\n"), "lsof cannot change the disk in any state")

    def test_stuck_lsof_beside_any_other_live_process_still_holds_the_lock(self):
        for other in ("4242 S python3", "4242 R rm", "4242 U rm", "4242 S", "4242 U lsof-helper"):
            self.assertFalse(self._stopped(f"4242 U lsof\n{other}\n"), other)

    def test_zombies_still_count_as_stopped(self):
        self.assertTrue(self._stopped("4242 Z (python3)\n4242 Z+ <defunct>\n"))
        self.assertTrue(self._stopped("4242 Z rm\n4242 U lsof\n"))

    def test_a_name_with_spaces_parses_and_only_lsof_itself_is_let_go(self):
        self.assertTrue(self._stopped("4242 U lsof\n42420 S zsh\n"))
        self.assertFalse(self._stopped("4242 S Some App Helper \n"))
        self.assertFalse(self._stopped("4242 S lsof Tools\n"))
        # What comm can show (argv[0] or a process title), never ucomm: a
        # field like these is not lsof's own name, so it keeps the lock.
        for spoof in ("/usr/sbin/lsof", "npm exec lsof", "/tmp/x/lsof"):
            self.assertFalse(self._stopped(f"4242 U {spoof}\n"), spoof)

    def _stuck_leader(self, executable: str):
        from vacuum import budget
        proc = unittest.mock.Mock()
        proc.pid = 4242
        proc.wait.side_effect = subprocess.TimeoutExpired(executable, 5)
        with patch.object(budget, "_children", {proc.pid: proc}), \
             patch("vacuum.budget.os.killpg"), \
             patch("vacuum.budget.subprocess.run", return_value=self._ps(f"4242 U {executable}\n")):
            released = budget.kill_group(proc)
            still_owned = proc.pid in budget._children
        return released, still_owned, proc

    def test_a_stuck_lsof_leader_is_let_go_once_sigkill_cannot_end_it(self):
        """The lane check's lsof is its own group's leader, and proc.wait timed
        out before group_stopped was ever asked, so the barrier looped forever."""
        released, still_owned, proc = self._stuck_leader("lsof")
        self.assertTrue(released)
        self.assertFalse(still_owned)
        proc.stdout.close.assert_called_once()

    def test_a_stuck_leader_that_could_delete_still_holds_the_lock(self):
        released, still_owned, proc = self._stuck_leader("rm")
        self.assertFalse(released)
        self.assertTrue(still_owned)
        proc.stdout.close.assert_not_called()

    def test_run_process_returns_and_remembers_a_child_sigkill_could_not_end(self):
        """run_process is bounded: the caller gets its TimeoutExpired after the
        kill and a 5 s wait whether or not the child went.  A child that did not
        go is remembered, so the next lane check does not start another."""
        from vacuum import budget
        for poll, expect_stuck in ((None, True), (-9, False)):
            proc = unittest.mock.Mock(spec=subprocess.Popen)
            proc.pid = 4242
            proc.stdout, proc.stderr = unittest.mock.Mock(), unittest.mock.Mock()
            proc.communicate.side_effect = subprocess.TimeoutExpired("lsof", 1)
            proc.wait.side_effect = subprocess.TimeoutExpired("lsof", 5)
            proc.poll.return_value = poll
            with patch.object(budget, "_stuck_executables", set()), \
                 patch.object(budget, "_children", {}), \
                 patch("vacuum.budget.spawn", return_value=proc), \
                 patch("vacuum.budget.os.killpg"), \
                 patch("vacuum.budget.subprocess.run", return_value=self._ps("4242 U lsof\n")):
                with self.assertRaises(subprocess.TimeoutExpired):
                    budget.run_process(["lsof", "-d", "cwd", "-Fn"], capture_output=True, text=True, timeout=1)
                self.assertEqual(budget.stuck("lsof"), expect_stuck, poll)

    def test_the_host_probe_counts_old_lsof_in_uninterruptible_wait(self):
        """Every tick used to leave one more lsof behind, and a new tick cannot
        see the last one's in its own memory.  ps can: names, states and ages
        only, never arguments."""
        from vacuum import budget
        rows = "\n".join((
            "  101 U    14:02:33 lsof            ",
            "  102 U+   1-02:00:00 lsof",
            "  103 U    09:59 lsof",
            "  104 S    20:00 lsof",
            "  105 U    30:00 Some App Helper ",
            "  106 D    10:00 lsof",
            "  107 U    25:00 lsof",
            "  108 Z    40:00 (lsof)",
            "  109 U    30:00 /usr/sbin/lsof",
            "  110 U    30:00 npm exec lsof",
            "garbage",
        )) + "\n"
        with patch.object(budget, "_stuck_on_host", {}), \
             patch("vacuum.budget.subprocess.run", return_value=self._ps(rows)) as ps:
            self.assertEqual(budget.stuck_on_host("lsof"), 4, "a path or argument text is not lsof's name")
            self.assertEqual(budget.stuck_on_host("lsof"), 4)
            self.assertEqual(ps.call_count, 1, "asked once per process")
            self.assertEqual(ps.call_args.args[0], ["ps", "-axo", "pid=,stat=,etime=,ucomm="])
        failures = (OSError("no ps"), subprocess.TimeoutExpired("ps", 2),
                    subprocess.CompletedProcess(["ps"], 1, rows, ""))
        for failure in failures:
            # Kody, PR 441: a failed probe is not "no pile" for the rest of the
            # tick.  It answers 0, is not remembered, and the next call asks ps again.
            first = {"side_effect": failure} if isinstance(failure, BaseException) else {"return_value": failure}
            with patch.object(budget, "_stuck_on_host", {}), \
                 patch("vacuum.budget.subprocess.run", **first):
                self.assertEqual(budget.stuck_on_host("lsof"), 0, "a failed probe is not a pile")
                self.assertNotIn("lsof", budget._stuck_on_host, f"a failed probe is not remembered: {failure!r}")
                with patch("vacuum.budget.subprocess.run", return_value=self._ps(rows)) as ps:
                    self.assertEqual(budget.stuck_on_host("lsof"), 4, "the next call asks again")
                    self.assertEqual(ps.call_count, 1)

    def test_three_stuck_on_the_host_mean_another_would_only_join_them(self):
        from vacuum import budget
        for seen, expected in ((3, True), (2, False), (0, False)):
            with patch.object(budget, "_stuck_on_host", {"lsof": seen}), \
                 patch.object(budget, "_stuck_executables", set()):
                self.assertEqual(budget.stuck("lsof"), expected, seen)


if __name__ == "__main__":
    unittest.main()
