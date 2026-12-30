"""Lane doctor integration for the Robotic Vacuum.

The fleet's lane doctor (installed as ~/apps/lane, subcommand ls) is a read-only inventory of every git
checkout on this Mac.  Its report names the checkouts a cleaner may remove (cleaner_candidates).  This
module turns that report into two answers and nothing else:

* removable lanes: linked worktrees that the doctor lists AND that pass the Vacuum's own re-check.
* dependency lanes: idle lanes whose regenerable build folders (node_modules and friends) may go.

Rules this module lives by:

* Never remove on a guess.  A missing, stale, malformed or partial fact means do nothing, and the reason
  string says why so the log can show it.  A walk that cannot read a folder, or hits its cap, refuses.
* A fresh, clean, 0-ahead lane is NOT safe.  Merged-PR evidence, from the doctor, makes a lane removable, and
  so does retire_inactive_days of inactivity with HEAD held by both origin and a local branch (HH-286).  Either
  way the Vacuum then re-checks the live tree itself.  A PR closed without merging is always held.
* What git hides still counts: ignored files other than regenerable build output, index flags that hide
  edits (skip-worktree, assume-unchanged), and nested git repositories inside ignored folders all refuse.
* Removal is `git worktree remove` WITHOUT force.  remove_argv refuses any argv that carries a force flag.
* Every function takes an injectable runner and clock so tests need no real processes except temp repos.
* The doctor takes minutes across hundreds of lanes on a USB drive and times
  out (300 s) on busy days.  A fresh report is always preferred, but when a
  run fails the last good report on disk is reused if it is under
  CACHED_REPORT_MAX_AGE_SECONDS old.  This stays safe because removal still
  re-checks HEAD, branch, tree state and processes live: cached merged-PR
  evidence only applies to the exact HEAD the re-check confirms.

Python 3.9 compatible on purpose: launchd runs this under /usr/bin/python3.
"""
from __future__ import annotations

import datetime as _dt
import fnmatch
import json
import math
import os
import re
import shlex
import signal
import stat
import subprocess
import tempfile
import time
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import Any, Callable, Mapping, Optional

from . import budget
from .config import DEFAULT_LANES, MAX_RETIRE_DAYS, MIN_RETIRE_DAYS, parse_retire_min_days

Runner = Callable[..., "subprocess.CompletedProcess[str]"]
DoctorRunner = Callable[[list, float], "subprocess.CompletedProcess[str]"]

KEEP_SENTINEL = ".janitor-keep"
DOCTOR_ENV_VAR = "HOGHUNTER_LANE_DOCTOR_COMMAND"

# The doctor's location classes where a lane may live.  Anything else (FORBIDDEN_*, UNSANCTIONED,
# INTEGRATION_TREE, a class this code has never heard of) is refused.
LANE_LIKE_CLASSES = frozenset({"LANE_NESTED", "LANE_FLAT_LEGACY", "LANE_FLAT", "REVIEW", "MANAGED"})
# The dependency step works only in lanes the fleet cut by hand.  MANAGED worktrees belong to a harness
# (~/.codex/worktrees, ~/.grok/worktrees, ~/Code/<App>/.claude/worktrees), and a closed but resumable session
# has no process in it, so its folders are left to that harness.
DEPENDENCY_LANE_CLASSES = frozenset({"LANE_NESTED", "LANE_FLAT_LEGACY", "LANE_FLAT", "REVIEW"})
# Folders under home that no lane step touches, whatever the report says.  Mirrors FORBIDDEN_PREFIXES in
# scripts/hoghunter-clean ("Never touch these, no matter what a scan finds").
NEVER_TOUCH_UNDER_HOME = (
    "Library/CloudStorage",
    "Documents",
    "Pictures",
    "Movies",
    "Desktop",
    # devices, runtimes and caches alike (HH-303, Dec 25, 2026)
    "Library/Developer/CoreSimulator",
    ".grok/worktrees",
)
# The one PR state that makes a lane retirable.  The doctor also counts a PR closed without merging when its
# head equals HEAD, because GitHub holds the commits.  That says the work can be recovered, not that anyone is
# done with it, so such a lane is held and reported, never retired (HH-249, decided Dec 2, 2026; HH-298).
MERGED_EVIDENCE_STATES = frozenset({"MERGED"})
# The PR states an inactive lane may have (HH-286).  A list of what may pass, so a state that is unknown or new
# keeps the lane.  MERGED is absent because the merged path and its own retention decide those, CLOSED because
# it is held.  N/A passes only for a lane on the default branch (pr_basis); its other uses mean nobody looked.
INACTIVE_PR_STATES = frozenset({"NONE", "N/A", "OPEN", "BEYOND-MERGED"})
# The doctor calls a lane with either of these NEEDS-REVIEW.  When it is the only reason, everything else about
# the lane read safe, and commits that are all on origin are not at risk from it.
INACTIVE_REVIEW_REASONS = ("open PR #", "commits beyond merged PR #")
# Ends the reason for a lane only the owner can decide about.  removable_lanes marks that refusal `held`, and
# every run names the marked lanes (janitor._held_note).
HELD_FOR_OWNER = "held for the owner to decide"
# The only ignored folders the dependency step may delete, and ignored folders that never block removal.
# A safety invariant, not a tunable: widening it is a code change, never a config value.
REGENERABLE_NAMES = frozenset(
    {
        "node_modules",
        ".next",
        ".turbo",
        "dist",
        "build",
        ".gradle",
        "DerivedData",
        "Pods",
        "__pycache__",
        ".venv",
        ".pytest_cache",
    }
)
# What `xcodebuild` writes by itself at the top of a DerivedData root.  The name of the folder proves nothing, so
# derived_data_blocker asks for these before a DerivedData folder may go (HH-300).  Shorter than hoghunter-clean's
# _DERIVED_DATA_ENTRIES: a TestResults folder, or a result bundle outside Logs, is there because somebody asked
# for it with -resultBundlePath, so it is kept as evidence.
XCODE_ROOT_NAMES = frozenset(
    {
        "Build",
        "CompilationCache.noindex",
        "Index.noindex",
        "Logs",
        "ModuleCache.noindex",
        "SDKExplicitPrecompiledModules",
        "SDKStatCaches.noindex",
        "SourcePackages",
        "info.plist",
        ".DS_Store",
    }
)
# Ignored entries the lane doctor also calls regenerable (doctor.py _REGENERABLE_NAMES and _REGENERABLE_GLOBS).
# They do not block REMOVAL, because `git worktree remove` takes them with the lane, but the dependency step
# never deletes them on its own.  Matched on the entry's own name only, never on a parent folder's name, so
# `build/app.db` inside a tracked build folder still blocks.
REMOVAL_ONLY_DIR_NAMES = frozenset({".build", "venv", ".mypy_cache", ".ruff_cache"})
REMOVAL_ONLY_DIR_GLOBS = ("dist-*",)
REMOVAL_ONLY_FILE_NAMES = frozenset({".DS_Store"})
REMOVAL_ONLY_FILE_GLOBS = ("*.pyc", "*.tsbuildinfo")
# Untracked (not ignored) folders the dependency step may still delete.  Narrower than REGENERABLE_NAMES:
# an untracked dist or build folder could be somebody's hand-made output, so those need git to say ignored.
UNTRACKED_REGENERABLE_NAMES = frozenset({"node_modules", ".next", ".turbo", "__pycache__", ".pytest_cache"})

# How many folders below a lane an Xcode build folder is looked for (<lane>/a/b/c), and the folders that search
# does not enter.
XCODE_SEARCH_DEPTH = 3
XCODE_SEARCH_SKIP = frozenset({".git", "node_modules", ".venv", "Pods"})

FUTURE_SKEW_SECONDS = 300.0
# Report and age limits.  Code constants, not knobs: config cannot loosen or tighten them (only the doctor
# command is configurable).  Changing one is a code change with a test.
REPORT_MAX_AGE_SECONDS = 900.0
# A cached doctor report may be reused this long after it was generated when a
# fresh run fails (timeout, non-zero exit, unreadable output).  The live
# re-check at removal time re-validates HEAD, branch, tree state and
# processes, so a cached report can only retire a lane that is still exactly
# what the doctor saw.  A code constant like the rest: changing it is a code
# change with a test.
CACHED_REPORT_MAX_AGE_SECONDS = 24 * 3600.0
DOCTOR_CACHE_NAME = "lane-doctor-report.json"
MIN_SCHEMA = 2
DOCTOR_TIMEOUT_SECONDS = 420.0
DOCTOR_TIMEOUT_MIN_SECONDS = 300.0
DOCTOR_TIMEOUT_MAX_SECONDS = 900.0
DOCTOR_TIMEOUT_MARGIN = 1.25
DOCTOR_TIMEOUT_PAD_SECONDS = 45.0
DOCTOR_LAST_RUN_NAME = "doctor-last-run.json"
# Hog Hunter's shipped retention.  It comes from the built-in lane settings so
# the two can never drift apart: the shipped policy and the code constant are
# the same number.  It is not the lane doctor's own default (AFC's
# scripts/fleet_lanes/doctor.py FRESH_DAYS, 7), so the configured retention
# always travels on the command line (HH-268).
DEFAULT_RETIRE_MIN_DAYS = int(DEFAULT_LANES["retire_min_days"])
DEFAULT_RETIRE_INACTIVE_DAYS = int(DEFAULT_LANES["retire_inactive_days"])
# Planning inactive lanes uses at most half of the step's remaining time and always leaves this much: a removal
# starts only with 120 s left (janitor.REMOVAL_SECONDS), after its own re-check.
INACTIVE_PLAN_SHARE = 0.5
INACTIVE_PLAN_RESERVE_SECONDS = 150.0
DOCTOR_RETIRE_DAYS_FLAG = "--cleaner-retention-days"
DEPS_MIN_HOURS = 24.0
LSOF_CACHE_SECONDS = 30.0
WALK_FILE_CAP = 200_000
# Entries a nested-repository walk may visit in one folder before it gives up and refuses.  Deleting the folder
# visits every entry anyway, so the walk costs no more than the delete it guards.
NESTED_WALK_CAP = 1_000_000
ACTION_LOG_NAME = "lane-actions.jsonl"
ACTION_LOG_MAX_BYTES = 1_048_576


# --------------------------------------------------------------------------- settings


@dataclass(frozen=True)
class LaneSettings:
    command: tuple
    max_report_age_seconds: float
    min_schema: int
    timeout_seconds: float
    retire_min_days: float
    deps_min_hours: float
    retire_inactive_days: float = float(DEFAULT_RETIRE_INACTIVE_DAYS)


def _expand_arg(arg: str, home: Path) -> str:
    if arg == "~":
        return str(home)
    if arg.startswith("~/"):
        return str(home) + arg[1:]
    return arg


def lane_settings(cfg: Mapping[str, Any], home: Path, env: Optional[Mapping[str, str]] = None) -> LaneSettings:
    """Read the doctor command from the `lanes` block of the Vacuum config (or HOGHUNTER_LANE_DOCTOR_COMMAND).
    Report age, schema, doctor timeout, and dependency idle time are code constants.  The merged-worktree
    retention is configurable from 1 to 90 whole days, falling back to DEFAULT_RETIRE_MIN_DAYS (3) when invalid.
    retire_inactive_days has the same range and falls back to DEFAULT_RETIRE_INACTIVE_DAYS (7)."""
    env = os.environ if env is None else env
    raw: dict = dict(DEFAULT_LANES)
    block = cfg.get("lanes")
    if isinstance(block, dict) and "doctor_command" in block:
        raw["doctor_command"] = block["doctor_command"]
    if isinstance(block, dict) and "retire_min_days" in block:
        raw["retire_min_days"] = block["retire_min_days"]
    if isinstance(block, dict) and "retire_inactive_days" in block:
        raw["retire_inactive_days"] = block["retire_inactive_days"]

    command: Any = raw.get("doctor_command")
    override = env.get(DOCTOR_ENV_VAR)
    if override and override.strip():
        try:
            command = shlex.split(override)
        except ValueError:
            command = []
    elif isinstance(command, str):
        try:
            command = shlex.split(command)
        except ValueError:
            command = []
    if not isinstance(command, (list, tuple)) or not all(isinstance(part, str) and part for part in command):
        command = []
    argv = tuple(_expand_arg(part, home) for part in command)
    retire_days = parse_retire_min_days(raw.get("retire_min_days", DEFAULT_RETIRE_MIN_DAYS))
    if retire_days is None:
        retire_days = DEFAULT_RETIRE_MIN_DAYS
    inactive_days = parse_retire_min_days(raw.get("retire_inactive_days"))
    if inactive_days is None:
        inactive_days = DEFAULT_RETIRE_INACTIVE_DAYS
    return LaneSettings(
        command=argv,
        max_report_age_seconds=REPORT_MAX_AGE_SECONDS,
        min_schema=MIN_SCHEMA,
        timeout_seconds=DOCTOR_TIMEOUT_SECONDS,
        retire_min_days=float(retire_days),
        deps_min_hours=DEPS_MIN_HOURS,
        retire_inactive_days=float(inactive_days),
    )


# --------------------------------------------------------------------------- running things


def git_env() -> dict:
    env = {k: v for k, v in os.environ.items() if k not in _STRIPPED_GIT_ENV}
    env["GIT_OPTIONAL_LOCKS"] = "0"
    env["GIT_TERMINAL_PROMPT"] = "0"
    # Check the objects the checkout actually has, without fetching or rewriting ancestry.
    env["GIT_NO_LAZY_FETCH"] = "1"
    env["GIT_NO_REPLACE_OBJECTS"] = "1"
    env["GIT_GRAFT_FILE"] = os.devnull
    env["LC_ALL"] = "C"
    return env


_STRIPPED_GIT_ENV = frozenset({"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"})


def _default_runner(argv: list, **kwargs: Any) -> "subprocess.CompletedProcess[str]":
    return budget.run_process(argv, **kwargs)


def call(runner: Runner, argv: list, timeout: float, env: Optional[dict] = None):
    """Run argv through the injected runner.  Returns (completed process or None, error text)."""
    timeout = budget.timeout(timeout)
    kwargs: dict = {"capture_output": True, "text": True, "timeout": timeout}
    if env is not None:
        kwargs["env"] = env
    try:
        res = runner(argv, **kwargs)
    except subprocess.TimeoutExpired:
        budget.check()
        return None, f"{argv[0]} timed out after {timeout:g}s"
    except (OSError, ValueError) as exc:  # missing binary, permission, undecodable output
        return None, f"{argv[0]} could not run ({type(exc).__name__})"
    budget.check()
    return res, ""


def _git(runner: Runner, path: str, args: list, timeout: float = 60.0):
    argv = ["git", "--no-optional-locks", "-c", "core.fsmonitor=false", "-C", path] + list(args)
    return call(runner, argv, timeout, env=git_env())


def run_doctor_process(argv: list, timeout: float) -> "subprocess.CompletedProcess[str]":
    """Default doctor runner: no shell, its own session so a timeout kills the whole process group."""
    return budget.run_process(argv, timeout=timeout, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True)


# --------------------------------------------------------------------------- the report


@dataclass
class LaneReport:
    """The doctor's report after the gates that apply to every use.  ok is False when ANY of them fails;
    gh_ok and gh_reason record whether EVERY repository's PR lookup came back.  They are facts about the
    report, not a gate: a candidate is judged on its own repository's lookup (report_gate_retire), so one
    failed lookup does not throw away the rest of the report.
    cached is True when this came from the on-disk cache after a fresh run failed; generated_at_text
    still names the report's own generation time, so the log shows how old the evidence is."""

    ok: bool
    reason: str = ""
    gh_ok: bool = False
    gh_reason: str = ""
    data: dict = field(default_factory=dict)
    by_real: dict = field(default_factory=dict)
    generated_at: Optional[float] = None
    generated_at_text: str = ""
    command: tuple = ()
    seconds: float = 0.0
    cached: bool = False


def _fail(reason: str, **extra: Any) -> LaneReport:
    return LaneReport(ok=False, reason=reason, **extra)


def parse_timestamp(value: Any) -> Optional[float]:
    """ISO-8601 with an explicit zone to epoch seconds, or None.  A naive time is unusable: its zone is a guess."""
    if not isinstance(value, str) or not value.strip():
        return None
    text = value.strip()
    if text[-1] in "Zz":
        text = text[:-1] + "+00:00"
    try:
        parsed = _dt.datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        return None
    return parsed.timestamp()


def _doctor_last_run_path(cache_file: Optional[Path]) -> Optional[Path]:
    if cache_file is None:
        return None
    return cache_file.parent / DOCTOR_LAST_RUN_NAME


def record_doctor_duration(cache_file: Optional[Path], seconds: float) -> None:
    path = _doctor_last_run_path(cache_file)
    if path is None or seconds <= 0:
        return
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({"seconds": round(seconds, 3)}), encoding="utf-8")
    except OSError:
        pass


def adaptive_doctor_timeout(settings: LaneSettings, cache_file: Optional[Path]) -> float:
    """Raise the wait when the last successful doctor run was slow, capped so a tick never exceeds 900 s."""
    base = float(settings.timeout_seconds)
    path = _doctor_last_run_path(cache_file)
    if path is None or not path.is_file():
        return base
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
        last = float(raw.get("seconds") or 0)
    except (OSError, ValueError, TypeError):
        return base
    if last <= 0:
        return base
    scaled = last * DOCTOR_TIMEOUT_MARGIN + DOCTOR_TIMEOUT_PAD_SECONDS
    return min(DOCTOR_TIMEOUT_MAX_SECONDS, max(base, scaled))


def doctor_cache_file(data_dir: Optional[Path]) -> Optional[Path]:
    """Where the last good doctor report lives, or None when no data dir is configured."""
    if data_dir is None:
        return None
    try:
        return Path(data_dir) / DOCTOR_CACHE_NAME
    except (TypeError, ValueError):
        return None


def _save_doctor_cache(cache_file: Path, payload: str) -> None:
    """Best-effort atomic save of a fresh doctor stdout.  Never raises."""
    tmp = None
    try:
        cache_file.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=cache_file.parent,
                                         prefix=f".{cache_file.name}.", delete=False) as handle:
            tmp = Path(handle.name)
            handle.write(payload)
        os.replace(tmp, cache_file)
    except (OSError, ValueError):
        pass
    finally:
        if tmp is not None:
            try:
                tmp.unlink(missing_ok=True)
            except OSError:
                pass


def _doctor_argv(settings: LaneSettings) -> tuple[list[str], str]:
    """Add the configured cleaner floor to the doctor command, every time.

    The doctor's own default (7 days) is not Hog Hunter's, so leaving the flag
    off for the default made the doctor apply its 7 days to an engine expecting 3, and
    validate_report refused every report (HH-268).  A custom command may already carry the
    flag.  Keep one exact match, but reject malformed, duplicate, or conflicting values rather
    than allowing two sources to disagree.  No command stays no command, so load_report still
    refuses it without trying to run the flag as a program and falling back to the cache.
    """
    argv = list(settings.command)
    if not argv:
        return argv, ""
    found: list[int] = []
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg == DOCTOR_RETIRE_DAYS_FLAG:
            if index + 1 >= len(argv) or not argv[index + 1].isdigit():
                return argv, f"doctor command has an invalid {DOCTOR_RETIRE_DAYS_FLAG} value"
            found.append(int(argv[index + 1]))
            index += 2
            continue
        prefix = DOCTOR_RETIRE_DAYS_FLAG + "="
        if arg.startswith(prefix):
            value = arg[len(prefix):]
            if not value.isdigit():
                return argv, f"doctor command has an invalid {DOCTOR_RETIRE_DAYS_FLAG} value"
            found.append(int(value))
        index += 1

    expected = int(settings.retire_min_days)
    if len(found) > 1:
        return argv, f"doctor command repeats {DOCTOR_RETIRE_DAYS_FLAG}"
    if found and found[0] != expected:
        return argv, f"doctor command {DOCTOR_RETIRE_DAYS_FLAG}={found[0]} conflicts with configured {expected} days"
    if not found:
        argv.extend((DOCTOR_RETIRE_DAYS_FLAG, str(expected)))
    return argv, ""


def _load_cached_report(
    cache_file: Path,
    settings: LaneSettings,
    home: Path,
    clock: Callable[[], float],
) -> LaneReport:
    """The last good report, validated with the relaxed cache age.  Anything
    unreadable, too old, or failing the other gates is a fail-closed report."""
    try:
        payload = cache_file.read_text(encoding="utf-8")
    except (OSError, ValueError):
        return _fail("doctor failed and no cached report is available")
    try:
        data = json.loads(payload or "")
    except ValueError:
        return _fail("doctor failed and the cached report is not valid JSON")
    if not isinstance(data, dict):
        return _fail("doctor failed and the cached report is not a JSON object")
    relaxed = replace(settings, max_report_age_seconds=CACHED_REPORT_MAX_AGE_SECONDS)
    report = validate_report(data, relaxed, home, clock)
    if not report.ok:
        return _fail(f"doctor failed and the cached report is unusable: {report.reason}")
    try:
        age = max(clock() - (report.generated_at or clock()), 0.0)
    except (TypeError, ValueError):
        age = 0.0
    report.cached = True
    report.reason = f"doctor report from cache ({age:.0f}s old)"
    return report


def load_report(
    settings: LaneSettings,
    home: Path,
    doctor_runner: Optional[DoctorRunner] = None,
    clock: Callable[[], float] = time.time,
    cache_file: Optional[Path] = None,
    cache_write: bool = True,
    max_seconds: Optional[float] = None,
) -> LaneReport:
    """Run the doctor and validate its report.  Never raises; any problem is a fail-closed LaneReport.
    When cache_file is given, a validated report is saved there on success, and a failed run falls back
    to the cached report when one is young enough (CACHED_REPORT_MAX_AGE_SECONDS).  Only a report that
    passes every gate may overwrite the cache, so a bad run can never poison it.  cache_write=False
    (dry runs) reads the cache but never writes it: planning persists no state.

    max_seconds (HH-285) caps the wait below what the adaptive timeout would give, so a caller can keep
    part of the run's time for the work that follows the doctor.  A doctor that overruns the cap is
    stopped like any other slow one and the cached report is used; only the run's own budget ending
    still raises, exactly as before."""
    argv, argv_error = _doctor_argv(settings)
    if argv_error:
        return _fail(argv_error, command=tuple(argv))
    if not argv:
        return _fail("no doctor command configured")
    exe = argv[0]
    if os.sep in exe and not os.path.exists(exe):
        return _fail(f"doctor command missing: {exe}", command=tuple(argv))
    if budget.stuck("lsof"):
        # HH-258.  The doctor runs its own `lsof -d cwd -Fpcn` in a session of
        # its own on every report, and walks away from it after a kill it
        # cannot deliver, so each doctor run during a wedge leaves one more
        # lsof stuck outside every group this tick owns.  Its report would say
        # lsof is unavailable and be refused below anyway, and the cached one
        # is no better: the live re-check of each lane needs lsof too.
        return _fail("lsof is stuck on a filesystem that is not answering; lane doctor not started",
                     command=tuple(argv))
    runner = doctor_runner or run_doctor_process
    started = clock()
    wanted = adaptive_doctor_timeout(settings, cache_file)
    if max_seconds is not None:
        wanted = min(wanted, max(0.0, float(max_seconds)))
    timeout = budget.timeout(wanted)
    try:
        res = runner(argv, timeout)
    except subprocess.TimeoutExpired:
        budget.check()
        seconds = max(clock() - started, 0.0)
        if cache_file is not None:
            cached = _load_cached_report(cache_file, settings, home, clock)
            if cached.ok:
                cached.command = tuple(argv)
                cached.seconds = seconds
                return cached
        return _fail(f"doctor timed out after {timeout:g}s", command=tuple(argv), seconds=seconds)
    except (OSError, ValueError) as exc:
        seconds = max(clock() - started, 0.0)
        if cache_file is not None:
            cached = _load_cached_report(cache_file, settings, home, clock)
            if cached.ok:
                cached.command = tuple(argv)
                cached.seconds = seconds
                return cached
        return _fail(f"doctor could not run ({type(exc).__name__})", command=tuple(argv), seconds=seconds)
    budget.check()
    seconds = max(clock() - started, 0.0)
    if res.returncode != 0:
        if cache_file is not None:
            cached = _load_cached_report(cache_file, settings, home, clock)
            if cached.ok:
                cached.command = tuple(argv)
                cached.seconds = seconds
                return cached
        tail = " ".join((res.stderr or "").split())[:160]
        return _fail(f"doctor exited {res.returncode}" + (f": {tail}" if tail else ""), command=tuple(argv), seconds=seconds)
    try:
        data = json.loads(res.stdout or "")
    except ValueError:
        if cache_file is not None:
            cached = _load_cached_report(cache_file, settings, home, clock)
            if cached.ok:
                cached.command = tuple(argv)
                cached.seconds = seconds
                return cached
        return _fail("doctor output is not valid JSON", command=tuple(argv), seconds=seconds)
    report = validate_report(data, settings, home, clock)
    report.command = tuple(argv)
    report.seconds = seconds
    if report.ok and cache_file is not None and cache_write and isinstance(data, dict):
        _save_doctor_cache(cache_file, res.stdout or "")
        record_doctor_duration(cache_file, seconds)
    return report


def validate_report(data: Any, settings: LaneSettings, home: Path, clock: Callable[[], float] = time.time) -> LaneReport:
    """The gates that empty the whole result.  Per-candidate gates live in the selectors below."""
    if not isinstance(data, dict):
        return _fail("doctor report is not a JSON object")
    schema = data.get("schema")
    if isinstance(schema, bool) or not isinstance(schema, int):
        return _fail("doctor report has no schema number")
    if schema < settings.min_schema:
        return _fail(f"doctor schema {schema} is below the required {settings.min_schema}")
    reported_retire_days = _num(data.get("cleaner_min_days"))
    if reported_retire_days is None:
        # Schema 2, the oldest accepted above, always carries the floor as a
        # number, and the engine always asks for one.  A report that does not
        # say which floor it applied proves nothing about it, so it is refused
        # whatever the configured retention (HH-268 review).
        return _fail("doctor report has no cleaner_min_days, so the floor it applied is unknown")
    if reported_retire_days != settings.retire_min_days:
        return _fail(
            f"doctor cleaner_min_days is {reported_retire_days:g}, expected {settings.retire_min_days:g}"
        )
    stamp = data.get("generated_at")
    generated = parse_timestamp(stamp)
    if generated is None:
        return _fail("doctor generated_at is missing or unparseable")
    now = clock()
    if generated > now + FUTURE_SKEW_SECONDS:
        return _fail(f"doctor generated_at is {generated - now:.0f}s in the future")
    age = now - generated
    if age > settings.max_report_age_seconds:
        return _fail(f"doctor report is stale ({age:.0f}s old, limit {settings.max_report_age_seconds:g}s)")
    if data.get("lsof") != "ok":
        return _fail(f"doctor lsof status is {data.get('lsof')!r}, not 'ok'; process cwd facts are unreliable")
    report_home = data.get("home")
    if not isinstance(report_home, str) or os.path.realpath(report_home) != os.path.realpath(str(home)):
        return _fail("doctor report is for a different home directory")
    checkouts = data.get("checkouts")
    if not isinstance(checkouts, list):
        return _fail("doctor report has no checkouts list")
    by_real: dict = {}
    for co in checkouts:
        if isinstance(co, dict) and isinstance(co.get("realpath"), str) and co["realpath"]:
            by_real[co["realpath"]] = co
    gh_status = data.get("gh")
    gh_ok = gh_status == "ok"
    return LaneReport(
        ok=True,
        gh_ok=gh_ok,
        gh_reason="" if gh_ok else f"doctor gh status is {gh_status!r}, not 'ok'",
        data=data,
        by_real=by_real,
        generated_at=generated,
        generated_at_text=str(stamp),
    )


# --------------------------------------------------------------------------- what a choice looks like


@dataclass
class LaneChoice:
    """A lane that passed every gate.  checkout is the doctor's row, kept for the re-check at removal time."""

    path: str
    branch: str
    head_sha: str
    owner_repo: str
    location_class: str
    size_bytes: Optional[int]
    reasons: list
    command: list = field(default_factory=list)
    targets: list = field(default_factory=list)
    checkout: dict = field(default_factory=dict, repr=False)
    # The repository that keeps the branch once the lane is gone: `git -C <store> worktree add <path> <branch>`
    # (or <head_sha>) brings the lane back.
    store: str = ""
    # True when the lane retires for inactivity, so its re-check must also prove origin holds HEAD.
    inactive: bool = False

    def as_dict(self) -> dict:
        out = {
            "path": self.path,
            "branch": self.branch,
            "head_sha": self.head_sha,
            "owner_repo": self.owner_repo,
            "location_class": self.location_class,
            "size_bytes": self.size_bytes,
            "reasons": list(self.reasons),
        }
        if self.command:
            out["command"] = shlex.join(self.command)
        if self.store:
            out["store"] = self.store
        if self.targets:
            out["targets"] = [dict(t) for t in self.targets]
        return out


@dataclass
class LaneScan:
    """ok False means the doctor was unusable and nothing may be removed; reason says why."""

    ok: bool
    reason: str = ""
    choices: list = field(default_factory=list)
    refused: list = field(default_factory=list)
    generated_at: str = ""
    doctor_seconds: float = 0.0
    # The doctor's overall PR lookup status, kept so the plan can show it.
    # It is not a gate (a candidate is judged on its own repository), but a
    # reader has to be able to see that the report was partial.
    lookup_status: str = ""
    # Inactive lanes not looked at because the time for planning them ran out.
    deferred: int = 0

    def as_dict(self) -> dict:
        return {
            "ok": self.ok,
            "reason": self.reason,
            "report_generated_at": self.generated_at,
            "doctor_seconds": round(self.doctor_seconds, 1),
            "lookup_status": self.lookup_status,
            "choices": [c.as_dict() for c in self.choices],
            "refused": list(self.refused),
        }


def _open_names(listing: str) -> list:
    """The absolute paths in an `lsof -F pfn` listing, case-folded.  A relative name is resolved against its
    process's working directory, as hoghunter-clean does; dropping it would hide an open file."""
    names: list = []
    cwd = ""
    is_cwd = False
    for line in listing.splitlines():
        tag, body = line[:1], line[1:]
        if tag == "p":
            cwd = ""
        elif tag == "f":
            is_cwd = body == "cwd"
        elif tag == "n" and body:
            if is_cwd:
                cwd = body
            name = body if body.startswith("/") else os.path.normpath(os.path.join(cwd, body)) if cwd else ""
            if name.startswith("/"):
                names.append(name.casefold())
    return names


class LaneContext:
    """What the live re-check needs: home, keep regex, settings, runner, clock.  Holds a short-lived lsof cache."""

    def __init__(
        self,
        home: Path,
        keep_re: "re.Pattern[str]",
        settings: LaneSettings,
        runner: Optional[Runner] = None,
        clock: Callable[[], float] = time.time,
    ) -> None:
        self.home = Path(home)
        self.home_real = os.path.realpath(str(home))
        self.keep_re = keep_re
        self.settings = settings
        self.runner: Runner = runner or _default_runner
        self.clock = clock
        self._cwds: Optional[list] = None
        self._cwds_at = 0.0
        self._cwds_err = ""
        self._open: Optional[list] = None
        self._open_at = 0.0
        self._open_err = ""

    def open_paths(self):
        """Every path any process has open, its executable and working directory included, refreshed after
        LSOF_CACHE_SECONDS.  (None, reason) when the listing cannot be trusted.  One system-wide listing, as
        hoghunter-clean takes: `lsof +D` hangs on big trees.  Any exit but 0 may have printed only a part."""
        now = self.clock()
        if (self._open is not None or self._open_err) and now - self._open_at < LSOF_CACHE_SECONDS:
            return self._open, self._open_err
        self._open = None
        self._open_err = ""
        if budget.stuck("lsof"):
            self._open_err = "lsof is stuck on a filesystem that is not answering"
        else:
            res, err = call(self.runner, ["lsof", "-F", "pfn"], 180.0)
            if res is None:
                self._open_err = err
            elif res.returncode != 0:
                self._open_err = f"lsof exited {res.returncode}"
            else:
                paths = _open_names(res.stdout or "")
                if paths:
                    self._open = paths
                else:
                    self._open_err = "lsof listed no open files"
        self._open_at = self.clock()
        return self._open, self._open_err

    def cwd_paths(self):
        """Every process's cwd (lsof), refreshed after LSOF_CACHE_SECONDS.  (None, reason) when lsof is unusable."""
        now = self.clock()
        if self._cwds is not None or self._cwds_err:
            if now - self._cwds_at < LSOF_CACHE_SECONDS:
                return self._cwds, self._cwds_err
        if budget.stuck("lsof"):
            # An lsof this tick started survived SIGKILL, or the host already has
            # STUCK_PILE_LIMIT of them stuck in the kernel: lsof is hanging on a
            # filesystem that is not answering.  Another one would only get stuck
            # beside them (HH-258), so the check fails as any failed lsof does and
            # the lane is left alone.
            self._cwds_at = now
            self._cwds = None
            self._cwds_err = "lsof is stuck on a filesystem that is not answering"
            return self._cwds, self._cwds_err
        res, err = call(self.runner, ["lsof", "-d", "cwd", "-Fn"], 60.0)
        self._cwds_at = now
        self._cwds = None
        self._cwds_err = ""
        if res is None:
            self._cwds_err = err
        elif res.returncode not in (0, 1):
            self._cwds_err = f"lsof exited {res.returncode}"
        else:
            paths = [line[1:] for line in (res.stdout or "").splitlines() if line.startswith("n") and len(line) > 1]
            if not paths:
                self._cwds_err = "lsof listed no process directories"
            else:
                self._cwds = paths
        return self._cwds, self._cwds_err


# --------------------------------------------------------------------------- git helpers


@dataclass
class StatusScan:
    tracked_dirty: list = field(default_factory=list)
    untracked: list = field(default_factory=list)
    ignored_other: list = field(default_factory=list)
    regen_ignored: list = field(default_factory=list)
    regen_untracked: list = field(default_factory=list)
    # Ignored entries the doctor calls regenerable that removal may take but the dependency step never deletes.
    removal_only_dirs: list = field(default_factory=list)
    removal_only_files: list = field(default_factory=list)
    # Ignored entries with no trailing slash named like a regenerable folder (a `node_modules` symlink, say).
    # They pass only once the caller has seen on disk that they are symlinks; a plain file named build blocks.
    link_candidates: list = field(default_factory=list)

    def removal_blocker(self, verified_links=()) -> str:
        """Why a lane with this status may not be removed, or an empty string when it may.  verified_links are
        the link_candidates the caller confirmed are symlinks; the rest count as ignored local state."""
        parts = []
        if self.tracked_dirty:
            parts.append(f"tracked changes: {_sample(self.tracked_dirty)}")
        if self.untracked:
            parts.append(f"untracked files: {_sample(self.untracked)}")
        verified = set(verified_links)
        ignored = list(self.ignored_other) + [p for p in self.link_candidates if p not in verified]
        if ignored:
            parts.append(f"ignored local state: {_sample(ignored)}")
        return "; ".join(parts)

    def removal_walk_dirs(self) -> list:
        """Ignored folders that stay in a lane git is about to delete, so each must be proven free of a nested
        repository first."""
        return list(self.regen_ignored) + list(self.removal_only_dirs)


def _sample(items: list, limit: int = 3) -> str:
    shown = ", ".join(items[:limit])
    return shown + (f" (+{len(items) - limit} more)" if len(items) > limit else "")


def _clean_rel(path: str) -> str:
    """A safe relative path (no empty, '.', or '..' part, not absolute), else an empty string."""
    if path.startswith("/"):
        return ""
    parts = path.split("/")
    if not parts or any(part in ("", ".", "..") for part in parts):
        return ""
    return "/".join(parts)


def _clean_dir_entry(path: str) -> str:
    """A directory entry from git status (trailing slash) with a safe relative path, else an empty string."""
    if not path.endswith("/"):
        return ""
    return _clean_rel(path[:-1])


def _matches(name: str, names: frozenset, globs: tuple = ()) -> bool:
    return name in names or any(fnmatch.fnmatchcase(name, pattern) for pattern in globs)


def _classify_ignored(scan: StatusScan, path: str) -> None:
    rel = _clean_dir_entry(path)
    if rel:
        name = rel.rsplit("/", 1)[-1]
        if name in REGENERABLE_NAMES:
            scan.regen_ignored.append(rel)
        elif _matches(name, REMOVAL_ONLY_DIR_NAMES, REMOVAL_ONLY_DIR_GLOBS):
            scan.removal_only_dirs.append(rel)
        else:
            scan.ignored_other.append(path)
        return
    rel = "" if path.endswith("/") else _clean_rel(path)
    name = rel.rsplit("/", 1)[-1] if rel else ""
    if name and _matches(name, REMOVAL_ONLY_FILE_NAMES, REMOVAL_ONLY_FILE_GLOBS):
        scan.removal_only_files.append(rel)
    elif name and _matches(name, REGENERABLE_NAMES | REMOVAL_ONLY_DIR_NAMES, REMOVAL_ONLY_DIR_GLOBS):
        scan.link_candidates.append(rel)
    else:
        scan.ignored_other.append(path)


def parse_status(output: str) -> StatusScan:
    """Parse `git status --porcelain -z --ignored --untracked-files=normal`.

    An ignored FOLDER whose own name is in REGENERABLE_NAMES is regenerable: it does not block removal and the
    dependency step may delete it.  An ignored folder or file the doctor also calls regenerable (.build, venv,
    .mypy_cache, .ruff_cache, dist-*, .DS_Store, *.pyc, *.tsbuildinfo) does not block removal, and nothing deletes
    it on its own.  Everything else (an env file, a database, a data folder) lands in ignored_other and blocks."""
    scan = StatusScan()
    tokens = output.split("\0")
    i = 0
    while i < len(tokens):
        token = tokens[i]
        i += 1
        if not token:
            continue
        if len(token) < 4 or token[2] != " ":
            scan.tracked_dirty.append(token[:80])
            continue
        code, path = token[:2], token[3:]
        if "R" in code or "C" in code:
            i += 1  # the next token is the origin path of a rename or copy
        if code == "!!":
            _classify_ignored(scan, path)
        elif code == "??":
            scan.untracked.append(path)
            rel = _clean_dir_entry(path)
            if rel and rel.rsplit("/", 1)[-1] in UNTRACKED_REGENERABLE_NAMES:
                scan.regen_untracked.append(rel)
        else:
            scan.tracked_dirty.append(f"{code.strip() or '?'} {path}")
    return scan


def parse_worktrees(text: str) -> list:
    """`git worktree list --porcelain` into dicts with path, branch (full ref or ''), locked."""
    entries: list = []
    current: dict = {}
    for line in text.splitlines():
        if not line.strip():
            if current:
                entries.append(current)
                current = {}
            continue
        key, _, value = line.partition(" ")
        if key == "worktree":
            if current:
                entries.append(current)
            current = {"path": value, "branch": "", "locked": False}
        elif key == "branch":
            current["branch"] = value
        elif key == "locked":
            current["locked"] = True
    if current:
        entries.append(current)
    return entries


def _same_path(a: str, b: str) -> bool:
    return os.path.realpath(a).casefold() == os.path.realpath(b).casefold()


def dir_size_bytes(path: str, runner: Runner) -> Optional[int]:
    """Size from du (kilobytes).  None when it cannot be measured, so the log says unknown instead of guessing."""
    res, _err = call(runner, ["du", "-sk", "-x", path], 120.0)
    if res is None or res.returncode != 0:
        return None
    try:
        return int((res.stdout or "").split()[0]) * 1024
    except (ValueError, IndexError):
        return None


def format_size(size: Optional[int]) -> str:
    if size is None:
        return "size unknown"
    value = float(size)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if value < 1024 or unit == "TB":
            return f"{value:.0f} {unit}" if unit == "B" else f"{value:.1f} {unit}"
        value /= 1024
    return f"{size} B"


def process_state(runner: Runner, pattern: str, what: str = "a running process matches") -> tuple:
    """pgrep -f with an extended regular expression.  Returns (busy, reason).  Exit 0 is busy, 1 is free, and
    ANYTHING else (a pgrep error, a missing binary, a timeout) is treated as busy: a failed look is not an empty
    room.  pgrep prints process ids only, never argv (config/reclaim-policy.json, hardRules.neverPs)."""
    res, err = call(runner, ["pgrep", "-f", pattern], 3.0)
    if res is None:
        return True, f"pgrep failed ({err}); treated as busy"
    if res.returncode == 0:
        return True, what
    if res.returncode == 1:
        return False, ""
    return True, f"pgrep exited {res.returncode}; treated as busy"


def executable_state(runner: Runner, name: str, what: Optional[str] = None) -> tuple:
    """Check an executable name exactly, without matching unrelated argv text.

    `pgrep -x` checks the process name instead of its full command line.  As
    with process_state, any probe failure is busy so a failed lookup cannot
    open a destructive gate.
    """
    label = what or f"{name} is running"
    res, err = call(runner, ["pgrep", "-x", name], 3.0)
    if res is None:
        return True, f"pgrep failed ({err}); treated as busy"
    if res.returncode == 0:
        return True, label
    if res.returncode == 1:
        return False, ""
    return True, f"pgrep exited {res.returncode}; treated as busy"


_ERE_SPECIAL = re.compile(r"([.\[\\()*+?{|^$])")


def ere_escape(text: str) -> str:
    """Escape the characters that are special in a POSIX extended regular expression, so pgrep -f matches the
    literal text.  `]` and `}` are left alone: outside a bracket or an interval they are ordinary, and escaping
    them is undefined in POSIX."""
    return _ERE_SPECIAL.sub(r"\\\1", text)


def path_process_state(runner: Runner, path: str) -> tuple:
    """Is any process's command line naming this path?  The path is matched literally (ERE-escaped), so a lane
    named claude-a+b or claude-v(2) still finds its process.  A path with control characters cannot be matched
    reliably, so it reads as busy."""
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in path):
        return True, "path has control characters, so a process search cannot match it; treated as busy"
    return process_state(runner, ere_escape(path), "a running process mentions this path")


def _walk_dirs(root: str, cap: int, skip_names: frozenset = frozenset(), skip_paths: frozenset = frozenset()):
    """Yield (directory, entries) for every directory under root, root included, without following symlinks
    and without entering folders named in skip_names or listed in skip_paths.  Raises OSError when a directory cannot be listed and
    _WalkCap when more than cap entries were seen, so a caller can never mistake an unread subtree for an
    empty one."""
    seen = 0
    stack = [root]
    while stack:
        budget.check()
        current = stack.pop()
        with os.scandir(current) as listing:
            # Incremental batches bound memory and allow cancellation even in
            # a single directory containing millions of entries.
            entries = []
            for entry in listing:
                budget.check()
                seen += 1
                if seen > cap:
                    raise _WalkCap(cap)
                entries.append(entry)
                if (entry.name not in skip_names and entry.path not in skip_paths
                        and entry.is_dir(follow_symlinks=False)):
                    stack.append(entry.path)
                if len(entries) == 128:
                    yield current, entries
                    entries = []
            if entries:
                yield current, entries


class _WalkCap(Exception):
    pass


def nested_repo_blocker(folder: str, cap: int = NESTED_WALK_CAP) -> str:
    """Why this folder may not be deleted (or left inside a lane that git will delete), or an empty string.

    git does not look inside an ignored folder, so a clone under .venv/src/<pkg> (pip install -e git+...) or under
    build/ shows only as `!! .venv/`, and `git worktree remove` or rmtree would take its local-only commits.  Any
    entry named .git (a folder, a gitfile, or a link) refuses.  So does an unreadable folder or a tree larger than
    cap entries.  Symlinks are not followed: removing a link never touches what it points to."""
    try:
        st = os.lstat(folder)
    except FileNotFoundError:
        return ""
    except OSError as exc:
        return f"cannot read {folder} ({type(exc).__name__})"
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
        return ""
    try:
        for current, entries in _walk_dirs(folder, cap):
            for entry in entries:
                if entry.name.casefold() == ".git":
                    return f"a nested git repository at {entry.path}"
                if entry.name.casefold() == KEEP_SENTINEL:
                    return f"keep marker at {entry.path}"
    except _WalkCap:
        return f"more than {cap} entries under {folder}, too many to prove no nested git repository is inside"
    except OSError as exc:
        return f"cannot read everything under {folder} ({type(exc).__name__}), so a nested git repository cannot be ruled out"
    return ""


def derived_data_blocker(folder: str) -> str:
    """Why a folder named DerivedData may not be deleted, or an empty string.  Other folders are not judged here.

    Agents pass `-derivedDataPath DerivedData/<task>` and keep screenshots, patches and logs beside the build, all
    of it ignored by git.  On December 25, 2026 the pressure step deleted such a folder whole (HH-300).  So every
    entry must be one Xcode writes, either here or one project folder down.  Anything else keeps the folder.

    It does not look inside the folders Xcode owns.  A result bundle in Logs/Test, or a file saved by hand under
    Build, still goes with the rest, so proof has to be kept outside DerivedData (HH-301)."""
    if os.path.basename(folder) != "DerivedData" or os.path.islink(folder):
        return ""
    return xcode_contents_blocker(folder)


def xcode_contents_blocker(folder: str) -> str:
    """derived_data_blocker's look at what a build folder holds, whatever the folder is called."""
    try:
        projects = os.scandir(folder)
    except FileNotFoundError:
        # A folder that is gone holds nothing, so it blocks nothing; one that cannot be read blocks.
        return ""
    except OSError as exc:
        return f"cannot read everything under {folder} ({type(exc).__name__}), so what it holds is unknown"
    try:
        with projects:
            for project in projects:
                if project.name in XCODE_ROOT_NAMES:
                    continue
                if not project.is_dir(follow_symlinks=False):
                    return f"{folder} holds {project.name}, which is not Xcode's own output"
                for name in os.listdir(project.path):
                    if name not in XCODE_ROOT_NAMES:
                        return f"{folder} holds {project.name}/{name}, which is not Xcode's own output"
    except OSError as exc:
        return f"cannot read everything under {folder} ({type(exc).__name__}), so what it holds is unknown"
    return ""


def is_xcode_output(folder: str) -> bool:
    """True when the folder holds what only Xcode makes at the top of a DerivedData root.  Links do not count."""
    for parts in (("ModuleCache.noindex",), ("Build", "Intermediates.noindex")):
        current = folder
        for part in parts:
            current = os.path.join(current, part)
            if os.path.islink(current) or not os.path.isdir(current):
                break
        else:
            return True
    return False


def find_xcode_output(lane: str) -> list:
    """Relative paths of the Xcode build folders at most XCODE_SEARCH_DEPTH folders below the lane.  Links, other
    checkouts inside the lane and folders that cannot be read are not entered, so what they hold is kept."""
    found = []
    pending = [("", 0)]
    while pending:
        budget.check()
        rel, depth = pending.pop()
        try:
            with os.scandir(os.path.join(lane, rel)) as listing:
                entries = list(listing)
            if depth and any(entry.name.casefold() == ".git" for entry in entries):
                continue
            children = [entry.name for entry in entries
                        if entry.name not in XCODE_SEARCH_SKIP and entry.is_dir(follow_symlinks=False)]
        except OSError:
            continue
        for name in children:
            child = os.path.join(rel, name)
            if is_xcode_output(os.path.join(lane, child)):
                found.append(child)
            elif depth + 1 < XCODE_SEARCH_DEPTH:
                pending.append((child, depth + 1))
    return sorted(found)


def tree_changed_within(
    path: str,
    within_seconds: float,
    clock: Callable[[], float] = time.time,
    skip_names: frozenset = frozenset(),
    cap: int = WALK_FILE_CAP,
    skip_paths: frozenset = frozenset(),
) -> bool:
    """True when any file under path changed within the window.  Also True when the tree cannot be read fully
    (a folder that cannot be listed, a file that cannot be stat'ed, or more than cap entries): an unread tree
    cannot be called idle.  Folders named in skip_names, or listed in skip_paths, are not entered.  Symlinks are not followed."""
    cutoff = clock() - within_seconds
    try:
        for _current, entries in _walk_dirs(path, cap, skip_names, skip_paths):
            for entry in entries:
                if entry.is_dir(follow_symlinks=False):
                    continue
                if entry.stat(follow_symlinks=False).st_mtime >= cutoff:
                    return True
    except (_WalkCap, OSError):
        return True
    return False


def recently_modified(path: str, within_seconds: float, clock: Callable[[], float] = time.time,
                      skip_paths: frozenset = frozenset()) -> bool:
    """True when any file outside .git, the regenerable folders and skip_paths changed within the window, or when
    the tree cannot be read fully."""
    return tree_changed_within(path, within_seconds, clock, frozenset({".git"}) | REGENERABLE_NAMES,
                               skip_paths=skip_paths)


# --------------------------------------------------------------------------- report-level gates


def _num(value: Any) -> Optional[float]:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    if math.isnan(value) or math.isinf(value):
        return None
    return float(value)


def _keep_veto(ctx: LaneContext, co: dict, path: str) -> str:
    for candidate in (path, str(co.get("path") or "")):
        if candidate and ctx.keep_re.match(candidate):
            return "matches the keep list"
    return ""


def report_gate_common(co: dict, ctx: LaneContext) -> str:
    """Doctor facts every lane needs, for removal and for dependency folders.  Empty string means pass."""
    if co.get("location_class") not in LANE_LIKE_CLASSES:
        return f"location class {co.get('location_class')!r} is not a lane location"
    if co.get("kind") != "LINKED-WORKTREE":
        return f"kind is {co.get('kind')!r}, not a linked worktree"
    if co.get("registered") is not True:
        return "not registered with its parent repository"
    if co.get("tool_cache") is not False:
        return "tool cache"
    read_errors = co.get("read_errors")
    if not isinstance(read_errors, list) or read_errors:
        return "the doctor could not read it fully"
    if co.get("janitor_keep") is not False:
        return "keep marker (.janitor-keep)"
    if co.get("cwd_procs") != [] or co.get("active") is not False:
        return "a process is using it"
    return ""


def _closed_hold(co: dict) -> str:
    pr = f"PR #{co['pr_number']}" if co.get("pr_number") else "the PR"
    return f"{pr} was closed without merging; {HELD_FOR_OWNER}"


def _age_gate(co: dict, floor_days: float) -> str:
    for key in ("lane_age_days", "idle_days"):
        value = _num(co.get(key))
        if value is None:
            return f"{key} unknown"
        if value < floor_days:
            return f"{key} {value:.1f} is under {floor_days:g} days"
    return ""


def _pr_lookup_gate(co: dict, report: LaneReport) -> str:
    gh_repos = report.data.get("gh_repos")
    repo = co.get("owner_repo")
    if not isinstance(repo, str) or not repo:
        return "no owner repository, so no PR lookup applies"
    if not isinstance(gh_repos, dict) or gh_repos.get(repo) != "ok":
        state = gh_repos.get(repo) if isinstance(gh_repos, dict) else None
        return f"gh lookup for {repo} is {state!r}, not 'ok'"
    return ""


def report_gate_retire(co: dict, report: LaneReport, ctx: LaneContext) -> str:
    gate = report_gate_common(co, ctx) or _pr_lookup_gate(co, report)
    if gate:
        return gate
    if co.get("safety") != "SAFE-TO-REMOVE":
        return f"safety is {co.get('safety')!r}"
    if co.get("pr_state") == "CLOSED":
        return _closed_hold(co)
    if co.get("pr_state") not in MERGED_EVIDENCE_STATES:
        return f"no merged-PR evidence (PR state {co.get('pr_state')!r})"
    return _age_gate(co, ctx.settings.retire_min_days) or _head_sha_gate(co)


def _head_sha_gate(co: dict) -> str:
    head = co.get("head_sha")
    if not isinstance(head, str) or not re.fullmatch(r"[0-9a-f]{40,64}", head):
        return "report has no head sha, so the PR evidence cannot be tied to a commit"
    return ""


def report_gate_inactive(co: dict, report: LaneReport, ctx: LaneContext) -> str:
    """Doctor facts for a lane that retires without a merged PR (HH-286).  The caller has checked the ages."""
    gate = report_gate_common(co, ctx) or _pr_lookup_gate(co, report)
    if gate:
        return gate
    state = co.get("pr_state")
    if state == "CLOSED":
        return _closed_hold(co)
    if state not in INACTIVE_PR_STATES:
        return f"PR state is {state!r}, which does not say the lane is finished"
    if state == "N/A" and co.get("pr_basis") != "default branch":
        return f"no PR lookup was made ({co.get('pr_basis')!r})"
    safety = co.get("safety")
    if safety != "SAFE-TO-REMOVE":
        reasons = co.get("safety_reasons")
        if not isinstance(reasons, list) or not reasons:
            return f"safety is {safety!r}"
        risks = [str(r) for r in reasons if not str(r).startswith(INACTIVE_REVIEW_REASONS)]
        if safety != "NEEDS-REVIEW" or risks:
            return f"safety is {safety!r}: {_sample(risks or [str(r) for r in reasons])}"
    return _head_sha_gate(co)


def report_gate_xcode(co: dict, ctx: LaneContext) -> str:
    """Doctor facts for clearing Xcode build output (HH-286).  Unsaved source edits do not matter here: the build
    output is deleted, never the edits."""
    if co.get("location_class") not in DEPENDENCY_LANE_CLASSES:
        return f"location class {co.get('location_class')!r} is not a fleet lane; harness worktrees are left to their harness"
    gate = report_gate_common(co, ctx)
    if gate:
        return gate
    if co.get("locked") is True:
        return "worktree is locked"
    return _age_gate(co, ctx.settings.retire_inactive_days)


def report_gate_deps(co: dict, ctx: LaneContext) -> str:
    if co.get("location_class") not in DEPENDENCY_LANE_CLASSES:
        return f"location class {co.get('location_class')!r} is not a fleet lane; harness worktrees are left to their harness"
    gate = report_gate_common(co, ctx)
    if gate:
        return gate
    floor_days = ctx.settings.deps_min_hours / 24.0
    for key in ("lane_age_days", "idle_days"):
        value = _num(co.get(key))
        if value is None:
            return f"{key} unknown"
        if value < floor_days:
            return f"{key} {value:.2f} is under {ctx.settings.deps_min_hours:g} hours"
    dirty = co.get("dirty_tracked")
    if isinstance(dirty, bool) or not isinstance(dirty, int) or dirty != 0:
        return f"tracked tree is not known clean (dirty_tracked {dirty!r})"
    return ""


# --------------------------------------------------------------------------- live re-checks


def never_touch_reason(path: str, home_real: str) -> str:
    """Non-empty when path is at or under a NEVER_TOUCH_UNDER_HOME folder.  Case-insensitive, as APFS is."""
    folded = path.casefold()
    for rel in NEVER_TOUCH_UNDER_HOME:
        root = os.path.join(home_real, rel).casefold()
        if folded == root or folded.startswith(root + os.sep):
            return f"under ~/{rel}, which no cleanup step ever touches"
    return ""


def peer_work_reason(path: str, home_real: str) -> str:
    """Non-empty for the trees hoghunter-clean's is_peer_work refuses, which hold other seats' live work.  The
    steps that act without a merged PR ask this too (HH-286)."""
    for one in (path, os.path.realpath(path)):
        parts = [part.casefold() for part in os.path.relpath(one, home_real).split(os.sep)]
        if ".muse" in parts or (parts[0] == "apps" and len(parts) > 1 and parts[1].startswith("botfleet-")):
            return "holds another seat's live work, which no cleanup step touches"
    return ""


def _live_basics(path: str, co: dict, ctx: LaneContext) -> str:
    """Filesystem facts that do not need git.  Empty string means pass."""
    # The path itself must be a plain directory: a symlinked lane could point
    # anywhere.  A symlinked PARENT is normal and must not refuse the lane:
    # the fleet keeps its lanes under a per-repository root behind a
    # symlink, and the doctor reports that spelling without
    # resolving it.  The old check compared the path with its own realpath,
    # so every lane on the external drive was refused with "path resolves
    # somewhere else now" and could never be retired.  The lane's identity is
    # proved by the repository it belongs to instead (see _linked_facts and
    # the parent-repo check in recheck_for_removal).
    if os.path.islink(path) or not os.path.isdir(path):
        return "path is not a plain directory"
    if not path.startswith(ctx.home_real + os.sep):
        return "outside the home directory"
    why = never_touch_reason(path, ctx.home_real)
    if why:
        return why
    # The spelling above proves nothing about where the lane really lives: a symlinked parent is
    # allowed now, so a lane root can point at a protected home folder, and the old
    # realpath check no longer refuses it.  git worktree remove follows the link and deletes the
    # resolved directory, so the never-touch rule has to be read against the resolved path too.
    # A lane on the external disk resolves outside home and is unaffected: the rule names folders
    # under home, and /Volumes is not one of them.
    why = never_touch_reason(os.path.realpath(path), ctx.home_real)
    if why:
        return why
    git_entry = os.path.join(path, ".git")
    if os.path.islink(git_entry) or not os.path.isfile(git_entry):
        return "not a linked worktree (.git is not a file)"
    if os.path.lexists(os.path.join(path, KEEP_SENTINEL)):
        return "keep marker (.janitor-keep) on disk"
    return _keep_veto(ctx, co, path)


def _live_processes(path: str, ctx: LaneContext) -> str:
    cwds, err = ctx.cwd_paths()
    if cwds is None:
        return f"process check failed: {err}"
    # lsof reports each working directory as the kernel sees it, which is the
    # physical path.  A lane behind a symlinked parent (the external-disk lanes
    # root) is spelled with the symlink here, so its resolved path has to be
    # compared as well or a process sitting in an external lane goes unseen.
    # The lane itself is never a symlink (_live_basics refuses that), so this
    # only ever resolves the parent chain.
    folded = {path.casefold(), os.path.realpath(path).casefold()}
    for cwd in cwds:
        low = cwd.casefold()
        for one in folded:
            if low == one or low.startswith(one + os.sep):
                return "a process has it as its working directory"
    busy, reason = path_process_state(ctx.runner, path)
    return reason if busy else ""


def _live_open_files(path: str, ctx: LaneContext) -> str:
    """Is any file in the lane open, or any program running from it?  A look that failed is not an empty room."""
    forms = {path, os.path.realpath(path)}
    if not all(one.isascii() and one.isprintable() for one in forms):
        return "lsof escapes characters in this path, so open files cannot be matched to it"
    paths, err = ctx.open_paths()
    if paths is None:
        return f"open-file check failed: {err}"
    folded = {one.casefold() for one in forms}
    if any(name == one or name.startswith(one + os.sep) for name in paths for one in folded):
        return "a process has a file open in the lane"
    return ""


def _git_lines(ctx: LaneContext, path: str, args: list, what: str):
    res, err = _git(ctx.runner, path, args)
    if res is None:
        return None, f"{what}: {err}"
    if res.returncode != 0:
        return None, f"{what}: git exited {res.returncode}"
    return (res.stdout or "").splitlines(), ""


def _resolve_git_dir(path: str, value: str) -> str:
    return os.path.realpath(value if os.path.isabs(value) else os.path.join(path, value))


def _linked_facts(path: str, co: dict, ctx: LaneContext):
    """HEAD, branch and repository checks shared by both selectors.  Returns (repo_root or '', refusal)."""
    lines, why = _git_lines(ctx, path, ["rev-parse", "--git-dir", "--git-common-dir"], "rev-parse")
    if lines is None:
        return "", why
    if len(lines) != 2:
        return "", "rev-parse gave an unexpected answer"
    git_dir = _resolve_git_dir(path, lines[0])
    common = _resolve_git_dir(path, lines[1])
    if git_dir == common:
        return "", "not a linked worktree (git dir equals the common dir)"
    repo_root = os.path.dirname(common)
    if not os.path.isdir(os.path.join(repo_root, ".git")) or os.path.realpath(os.path.join(repo_root, ".git")) != common:
        return "", "cannot find the main repository to run the removal from"
    return repo_root, ""


def _reported_repo(co: dict) -> str:
    """The repository the doctor recorded for this lane, or "" when it recorded none."""
    value = co.get("parent_repo")
    return value if isinstance(value, str) else ""


def _repo_matches_report(repo_root: str, co: dict) -> str:
    """The lane must still belong to the repository the doctor saw.  Returns a refusal, or "" when it does.

    Every step that touches a lane makes this check: retirement removes the lane itself, and clearing
    regenerable folders deletes inside it.  Both use it, so a lane that has moved to another repository
    is left alone by either.  The doctor records that repository as `parent_repo` on every row it
    reports (the 2026-10-19 report carried it on 798 of 798 rows).  When it is not there - an older
    doctor, whose report the schema does not yet require it from - there is nothing to confirm against
    and nothing is refused here."""
    expected_repo = _reported_repo(co)
    if not expected_repo:
        return ""
    # Case-insensitively, like every other path comparison here: the two
    # spellings are recorded independently (Git's common dir against the
    # doctor's parent repository) and the filesystem is case-insensitive,
    # so a case-only difference is the same directory.
    if os.path.realpath(repo_root).casefold() != os.path.realpath(expected_repo).casefold():
        return "it now belongs to a different repository"
    return ""


def _head_matches_report(path: str, co: dict, ctx: LaneContext) -> str:
    lines, why = _git_lines(ctx, path, ["rev-parse", "HEAD"], "rev-parse HEAD")
    if lines is None or len(lines) != 1:
        return why or "rev-parse HEAD gave an unexpected answer"
    if lines[0].strip() != co.get("head_sha"):
        return "HEAD moved since the doctor report, so its PR evidence no longer applies"
    sym, err = _git(ctx.runner, path, ["symbolic-ref", "-q", "HEAD"])
    if sym is None:
        return f"symbolic-ref: {err}"
    reported = co.get("branch")
    if sym.returncode == 0:
        current = (sym.stdout or "").strip()
        if not reported or current != f"refs/heads/{reported}":
            return "branch changed since the doctor report"
    elif sym.returncode == 1:
        if reported:
            return "branch changed since the doctor report"
    else:
        return f"symbolic-ref exited {sym.returncode}"
    return ""


def _other_worktrees(path: str, ctx: LaneContext) -> str:
    """The lane must be registered, not locked, and its branch must not be checked out anywhere else."""
    res, err = _git(ctx.runner, path, ["worktree", "list", "--porcelain"])
    if res is None:
        return f"worktree list: {err}"
    if res.returncode != 0:
        return f"worktree list: git exited {res.returncode}"
    entries = parse_worktrees(res.stdout or "")
    mine = [e for e in entries if _same_path(e["path"], path)]
    if len(mine) != 1:
        return "not found in the repository's worktree list"
    if mine[0]["locked"]:
        return "worktree is locked"
    branch = mine[0]["branch"]
    if branch:
        for entry in entries:
            if entry is not mine[0] and entry["branch"] == branch:
                return f"branch {branch} is also checked out at {entry['path']}"
    return ""


def _hidden_index_flags(path: str, ctx: LaneContext) -> str:
    """A tracked file marked --skip-worktree or --assume-unchanged can hold local edits that git status never
    shows, and `git worktree remove` would delete them.  `git ls-files -v` tags those entries S or with a
    lowercase letter.  Any tag other than H (a plain cached file) refuses; a sparse checkout is refused too,
    which is the safe direction."""
    res, err = _git(ctx.runner, path, ["ls-files", "-v", "-z"])
    if res is None:
        return f"ls-files: {err}"
    if res.returncode != 0:
        return f"ls-files: git exited {res.returncode}"
    flagged = []
    for token in (res.stdout or "").split("\0"):
        if not token:
            continue
        tag, _sep, name = token.partition(" ")
        if tag != "H":
            flagged.append(f"{tag} {name}"[:80])
    if flagged:
        return f"index flags (skip-worktree, assume-unchanged, or similar) can hide local edits: {_sample(flagged)}"
    return ""


def _ignored_contents(path: str, scan: StatusScan) -> str:
    """The ignored entries that removal would take must be what their names say.  A no-slash entry named like a
    regenerable folder must be a symlink (git removes the link, never its target), and every ignored folder
    left in the lane must hold no nested git repository.  A DerivedData folder must hold only Xcode's output."""
    verified = [rel for rel in scan.link_candidates if os.path.islink(os.path.join(path, rel))]
    blocker = scan.removal_blocker(verified)
    if blocker:
        return blocker
    for rel in scan.removal_walk_dirs():
        folder = os.path.join(path, rel)
        why = nested_repo_blocker(folder) or derived_data_blocker(folder)
        if why:
            return why
    return ""


def _unpushed(path: str, co: dict, ctx: LaneContext, notes: Optional[list]) -> str:
    """Commits missing from every remote ref.  On a detached HEAD they could be the only copy, so any count
    refuses.  On the reported branch they are kept twice over: the doctor matched a merged PR whose head
    contains this HEAD, so GitHub holds them under the PR head, and `git worktree remove` keeps the branch ref.
    _head_matches_report has already proven HEAD and the branch are what the report says."""
    lines, why = _git_lines(ctx, path, ["rev-list", "--count", "HEAD", "--not", "--remotes"], "rev-list")
    if lines is None:
        return why
    text = lines[0].strip() if len(lines) == 1 else ""
    if not text.isdigit():
        return f"unpushed commits: {text or '?'}"
    count = int(text)
    branch = co.get("branch")
    if count and not branch:
        return f"unpushed commits: {count} on a detached HEAD, so this lane may hold the only copy"
    if count and co.get("pr_state") not in MERGED_EVIDENCE_STATES:
        return f"unpushed commits: {count}"
    if notes is not None:
        if count:
            pr = f"PR #{co.get('pr_number')}" if co.get("pr_number") else "the PR"
            notes.append(f"{count} unpushed, kept by branch {branch} and {pr} head")
        else:
            notes.append("0 unpushed")
    return ""


def _held_twice(path: str, ctx: LaneContext, notes: Optional[list]) -> str:
    """An inactive lane has no merged PR to hold its commits, so HEAD must be reachable from a branch of origin
    AND from a local branch, both of which outlive the lane.  Another remote's refs prove nothing."""
    kept = []
    for prefix, what in (("refs/remotes/origin/", "a branch of origin"), ("refs/heads/", "a local branch")):
        lines, why = _git_lines(ctx, path, [
            "for-each-ref", "--count=1", "--contains", "HEAD", "--format=%(refname)", prefix], "for-each-ref")
        if lines is None:
            return why
        if len(lines) != 1 or not lines[0].startswith(prefix):
            return f"HEAD is not reachable from {what}"
        kept.append(lines[0])
    if notes is not None:
        notes.append("HEAD kept by " + " and ".join(kept))
    return ""


# Limit both the file read and the argument vector for the one reachability query.
_REFLOG_BYTES = 1024 * 1024
_REFLOG_IDS = 512


def _head_reflog_blocker(path: str, repo_root: str, co: dict, ctx: LaneContext) -> str:
    """Removing a linked worktree drops its private HEAD log, even when its branch survives.

    A reset, amend or detached checkout can leave a commit on either side of a transition.
    Only count refs that survive worktree removal.  A sibling's detached HEAD is temporary too.
    """
    lines, why = _git_lines(ctx, path, ["rev-parse", "--absolute-git-dir"], "HEAD reflog")
    if lines is None or len(lines) != 1:
        return why or "HEAD reflog location is unknown"
    admin = Path(lines[0])
    if admin.parent != Path(repo_root) / ".git" / "worktrees":
        return "HEAD reflog is outside the linked worktree registry"
    log = admin / "logs" / "HEAD"
    head = co["head_sha"]
    width = len(head)
    if width not in (40, 64):
        return "HEAD reflog object format is unknown"

    def identity(info):
        return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns

    try:
        # A missing log (including an unsupported ref backend) supplies no retirement evidence.
        if os.path.realpath(log) != str(log):
            return "HEAD reflog path is redirected"
        before = log.lstat()
        if not stat.S_ISREG(before.st_mode) or not 0 < before.st_size <= _REFLOG_BYTES:
            return "HEAD reflog is not a bounded regular file"
        fd = os.open(log, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stream:
            if identity(os.fstat(fd)) != identity(before):
                return "HEAD reflog changed while opening"
            raw = stream.read(_REFLOG_BYTES + 1)
        if len(raw) != before.st_size or not raw.endswith(b"\n"):
            return "HEAD reflog is incomplete"
        # Never pass the committer or message to the runner or the maintenance log.
        revisions = set()
        for row in raw[:-1].split(b"\n"):
            old, new, rest = row.split(b" ", 2)
            if not rest or len(old) != width or len(new) != width or not re.fullmatch(
                rb"[0-9a-f]+", old + new
            ):
                return "HEAD reflog entry is malformed"
            revisions.update((old, new))
            if len(revisions) > _REFLOG_IDS:
                return "HEAD reflog has too many revisions to verify"
        if new.decode("ascii") != head:
            return "HEAD reflog tip changed since the doctor report"
        revisions.discard(b"0" * width)
        if revisions:
            uncovered, why = _git_lines(ctx, path, [
                "rev-list", "--max-count=1",
                *sorted(oid.decode("ascii") for oid in revisions),
                "--not", "--branches", "--remotes", "--tags",
            ], "HEAD reflog coverage")
            if uncovered is None:
                return why
            if uncovered:
                return "HEAD reflog contains work outside branches, remote refs and tags"
        if identity(log.lstat()) != identity(before):
            return "HEAD reflog changed during verification"
    except (OSError, ValueError):
        return "HEAD reflog could not be verified"
    return ""


def recheck_for_removal(path: str, co: dict, ctx: LaneContext, notes: Optional[list] = None,
                        inactive: bool = False) -> tuple:
    """The Vacuum's own look at a lane, run again at removal time.  Returns (repo_root, refusal).  When notes is
    a list, facts worth logging (the unpushed count) are appended to it.  inactive adds what a lane without a
    merged PR must also prove: HEAD held by origin and a local branch, and no file changed within the age."""
    why = _live_basics(path, co, ctx)
    if not why and inactive:
        why = peer_work_reason(path, ctx.home_real)
    if why:
        return "", why
    repo_root, why = _linked_facts(path, co, ctx)
    if why:
        return "", why
    # The lane must still belong to the repository the doctor saw.  This is
    # what the old "path resolves somewhere else" check really meant, and it
    # survives the fleet's symlinked lanes root: where the lane lives on disk
    # says nothing, which repository it belongs to says everything.
    #
    # Where the report does not name the repository (_repo_matches_report),
    # refusing every lane would make retirement a no-op for ordinary lanes
    # too.  So the fallback is the behaviour this change replaced: a lane
    # whose own spelling resolves somewhere else cannot be confirmed and is
    # refused.
    why = _repo_matches_report(repo_root, co)
    if why:
        return "", why
    if not _reported_repo(co) and os.path.realpath(path) != os.path.normpath(path):
        return "", "the doctor did not say which repository this lane belongs to"
    why = _head_matches_report(path, co, ctx)
    if why:
        return "", why
    res, err = _git(
        ctx.runner, path, ["status", "--porcelain", "-z", "--ignored", "--untracked-files=normal"]
    )
    if res is None:
        return "", f"status: {err}"
    if res.returncode != 0:
        return "", f"status: git exited {res.returncode}"
    why = _ignored_contents(path, parse_status(res.stdout or ""))
    if why:
        return "", why
    why = _hidden_index_flags(path, ctx)
    if why:
        return "", why
    why = _unpushed(path, co, ctx, notes)
    if why:
        return "", why
    if inactive:
        why = _held_twice(path, ctx, notes)
        if why:
            return "", why
        days = ctx.settings.retire_inactive_days
        if recently_modified(path, days * 86400.0, ctx.clock):
            return "", f"files changed within {days:g} days"
    why = _other_worktrees(path, ctx)
    if why:
        return "", why
    why = _live_processes(path, ctx)
    if why:
        return "", why
    why = _head_reflog_blocker(path, repo_root, co, ctx)
    if why:
        return "", why
    return repo_root, ""


def removal_argv(repo_root: str, path: str) -> list:
    """The one command that removes a lane.  There is no force variant of it anywhere in this module."""
    argv = ["git", "-C", repo_root, "worktree", "remove", path]
    assert_no_force(argv)
    return argv


def assert_no_force(argv: list) -> None:
    for part in argv:
        if part in ("-f", "--force") or (part.startswith("-") and not part.startswith("--") and "f" in part[1:]):
            raise ValueError(f"refusing a force flag in {argv!r}")


# --------------------------------------------------------------------------- selectors


def _evidence(co: dict, notes: list, report: Optional[LaneReport] = None) -> list:
    """Why this lane may go, in the order a reader wants it.  The PR lookup line
    says what the lookup for THIS lane's repository answered, not a flat "gh
    ok": a report whose overall lookup was partial still carries the lanes
    whose own repository answered, and the line has to say so truthfully."""
    pr = f"PR {co.get('pr_state')}" + (f" #{co.get('pr_number')}" if co.get("pr_number") else "")
    repo = co.get("owner_repo")
    status = None
    if report is not None and isinstance(repo, str) and repo:
        repos = report.data.get("gh_repos")
        if isinstance(repos, dict):
            status = repos.get(repo)
    lookup = f"gh {status}" if isinstance(status, str) and status else "gh ok"
    return [
        pr,
        f"safety {co.get('safety')}",
        f"age {co.get('lane_age_days')}d",
        f"idle {co.get('idle_days')}d",
        *notes,
        lookup,
    ]


def _nested_checkout(lane: str, report: LaneReport) -> str:
    """Another checkout from the report that sits inside this lane, or an empty string.  git worktree remove
    would take it with the lane if it is ignored there."""
    prefix = lane.casefold() + os.sep
    for other in report.by_real:
        if other.casefold().startswith(prefix):
            return other
    return ""


def _plan_removal(scan: LaneScan, path: str, co: dict, report: LaneReport, ctx: LaneContext, inactive: bool) -> None:
    """The checks both retirement paths share once the report has let a lane through."""
    nested = _nested_checkout(path, report)
    if nested:
        scan.refused.append({"path": path, "reason": f"another checkout lives inside it: {nested}"})
        return
    notes: list = []
    if inactive:
        notes.append(f"inactive for {ctx.settings.retire_inactive_days:g} days or more")
        repo_root, why = recheck_for_removal(path, co, ctx, notes, inactive=True)
    else:
        repo_root, why = recheck_for_removal(path, co, ctx, notes)
    if why:
        scan.refused.append({"path": path, "reason": why})
        return
    scan.choices.append(
        LaneChoice(
            path=path,
            branch=str(co.get("branch") or ""),
            head_sha=str(co.get("head_sha") or ""),
            owner_repo=str(co.get("owner_repo") or ""),
            location_class=str(co.get("location_class") or ""),
            size_bytes=dir_size_bytes(path, ctx.runner),
            reasons=_evidence(co, notes, report),
            command=removal_argv(repo_root, path),
            checkout=co,
            store=repo_root,
            inactive=inactive,
        )
    )


def _inactive_lanes(scan: LaneScan, report: LaneReport, ctx: LaneContext, listed: set) -> None:
    """Add the inactive lanes to the scan (HH-286).  The doctor lists only lanes with PR evidence, so these come
    from its checkouts.  A lane it listed was already judged, and a merged one it did not list is the merged
    path's to decide.  Lanes too young are ordinary working lanes, not refusals worth a line.

    The live checks take seconds a lane, so they stop at INACTIVE_PLAN_SHARE of the time left and the removals
    keep the rest.  Each run starts at a different lane, so lanes that are refused every time cannot keep the
    ones behind them from being reached."""
    passing: list = []
    for path in sorted(report.by_real):
        budget.check()
        co = report.by_real[path]
        if (path in listed or co.get("location_class") not in LANE_LIKE_CLASSES
                or co.get("pr_state") in MERGED_EVIDENCE_STATES or _age_gate(co, ctx.settings.retire_inactive_days)):
            continue
        why = report_gate_inactive(co, report, ctx)
        if why:
            held = {"held": True} if why.endswith(HELD_FOR_OWNER) else {}
            scan.refused.append({"path": path, "reason": why, **held})
        else:
            passing.append((path, co))
    if not passing:
        return
    start = int(ctx.clock()) % len(passing)
    passing = passing[start:] + passing[:start]
    outer = budget.current()
    if outer is None:
        for path, co in passing:
            _plan_removal(scan, path, co, report, ctx, inactive=True)
        return
    left = outer.remaining()
    done = 0
    try:
        with budget.scope(budget.WorkBudget(
                min(left * INACTIVE_PLAN_SHARE, left - INACTIVE_PLAN_RESERVE_SECONDS), outer.monotonic)):
            for path, co in passing:
                budget.check()
                _plan_removal(scan, path, co, report, ctx, inactive=True)
                done += 1
    except budget.BudgetExceeded:
        scan.deferred = len(passing) - done
    budget.check()  # the step's own time ending still ends the step


def removable_lanes(report: LaneReport, ctx: LaneContext) -> LaneScan:
    """Lanes the doctor lists, then inactive ones (_inactive_lanes), that pass the Vacuum's re-check.  Fails closed with an empty choices list."""
    if not report.ok:
        return LaneScan(False, report.reason, doctor_seconds=report.seconds)
    # lookup_status carries the doctor's raw status token ("ok", "partial",
    # "failed", "skipped") so a consumer can switch on it; gh_reason stays the
    # human-readable sentence for the log.
    scan = LaneScan(True, generated_at=report.generated_at_text, doctor_seconds=report.seconds,
                    lookup_status=str(report.data.get("gh") or "unknown"))
    # The doctor's overall gh status is NOT a gate here.  It says whether every
    # repository's PR lookup came back, and one failed lookup (a retired repo,
    # a network blip) used to throw away the whole report, so a single bad
    # repository stopped every lane on the machine from being retired.  The
    # precise gate already exists per candidate: report_gate_retire refuses a
    # candidate whose OWN repository's lookup failed, and a candidate with no
    # merged-PR evidence has none to trust either way.
    listed = report.data.get("cleaner_candidates")
    if not isinstance(listed, list):
        scan.ok = False
        scan.reason = "doctor report has no cleaner_candidates list"
        return scan
    seen = set()
    for item in listed:
        budget.check()
        if not isinstance(item, str) or not item:
            scan.refused.append({"path": repr(item)[:120], "reason": "candidate is not a path string"})
            continue
        if item in seen:
            continue
        seen.add(item)
        co = report.by_real.get(item)
        if co is None:
            scan.refused.append({"path": item, "reason": "listed as a candidate but not found in checkouts"})
            continue
        why = report_gate_retire(co, report, ctx)
        if why:
            held = {"held": True} if why.endswith(HELD_FOR_OWNER) else {}
            scan.refused.append({"path": item, "reason": why, **held})
            continue
        _plan_removal(scan, item, co, report, ctx, inactive=False)
    _inactive_lanes(scan, report, ctx, seen)
    return scan


def dependency_candidates(report: LaneReport, ctx: LaneContext) -> tuple:
    """Report-level pass for dependency folders: (list of (path, checkout), list of refusals).  The live
    check runs lane by lane, right before that lane is touched, in evaluate_dependency_lane."""
    passing: list = []
    refused: list = []
    for path in sorted(report.by_real):
        budget.check()
        co = report.by_real[path]
        why = report_gate_deps(co, ctx)
        if why and report_gate_xcode(co, ctx):
            # Only fleet lane rows are worth a line in the plan; harness worktrees and the rest are noise.
            if co.get("location_class") in DEPENDENCY_LANE_CLASSES:
                refused.append({"path": path, "reason": why})
            continue
        passing.append((path, co))
    return passing, refused


def evaluate_dependency_lane(path: str, co: dict, ctx: LaneContext) -> tuple:
    """Live check for one lane.  Returns (LaneChoice or None, refusal).  A lane need not be merged.

    Two kinds of target.  Regenerable folders need a clean tracked tree and DEPS_MIN_HOURS idle.  Xcode build
    output under any name needs retire_inactive_days idle and no clean tree (HH-286); those targets are marked
    `xcode`, and deletable_xcode_target checks each one again at the delete."""
    why = _live_basics(path, co, ctx)
    if why:
        return None, why
    repo_root, why = _linked_facts(path, co, ctx)
    if why:
        return None, why
    # Clearing folders is a delete too, so it makes the same repository check
    # retirement makes, before anything in the lane is touched.
    why = _repo_matches_report(repo_root, co)
    if why:
        return None, why
    gate = report_gate_deps(co, ctx)
    xcode = [] if report_gate_xcode(co, ctx) else find_xcode_output(path)
    if gate and not xcode:
        return None, gate  # nothing this lane may lose, so no need for a slow git status
    res, err = _git(ctx.runner, path, ["status", "--porcelain", "-z", "--ignored", "--untracked-files=normal"])
    if res is None:
        return None, f"status: {err}"
    if res.returncode != 0:
        return None, f"status: git exited {res.returncode}"
    scan = parse_status(res.stdout or "")
    why = gate
    if not why and scan.tracked_dirty:
        why = f"tracked changes: {_sample(scan.tracked_dirty)}"
    targets = [] if why else sorted(set(scan.regen_ignored) | set(scan.regen_untracked))
    if not targets and not xcode:
        return None, why  # empty when there is nothing to clean; the caller does not list that as a refusal
    busy = _live_processes(path, ctx)
    if busy:
        return None, busy
    if targets and recently_modified(path, ctx.settings.deps_min_hours * 3600.0, ctx.clock):
        targets, why = [], f"files changed within {ctx.settings.deps_min_hours:g} hours"
    # A build folder inside a folder that goes anyway needs no turn of its own.
    xcode = [rel for rel in xcode if not any(rel == t or rel.startswith(t + "/") for t in targets)]
    if xcode:
        days = ctx.settings.retire_inactive_days
        # Read the edits, not the build output: each build folder's own age is checked at its delete.
        built = frozenset(os.path.join(path, rel) for rel in xcode)
        idle = peer_work_reason(path, ctx.home_real) or _head_matches_report(path, co, ctx)
        if not idle and recently_modified(path, days * 86400.0, ctx.clock, built):
            idle = f"files changed within {days:g} days"
        if idle:
            xcode, why = [], idle
    if not targets and not xcode:
        return None, why
    return (
        LaneChoice(
            path=path,
            branch=str(co.get("branch") or ""),
            head_sha=str(co.get("head_sha") or ""),
            owner_repo=str(co.get("owner_repo") or ""),
            location_class=str(co.get("location_class") or ""),
            size_bytes=None,
            reasons=[
                f"idle {co.get('idle_days')}d",
                f"age {co.get('lane_age_days')}d",
                "tracked tree has edits, which stay" if scan.tracked_dirty else "tracked tree clean",
                "no process cwd",
            ],
            targets=[{"path": t} for t in targets] + [{"path": t, "xcode": True} for t in xcode],
            checkout=co,
        ),
        "",
    )


def safe_target_path(lane: str, rel: str) -> str:
    """The absolute folder for a target, or an empty string when it is a symlink, missing, or outside the lane."""
    full = os.path.join(lane, rel)
    if os.path.islink(full) or not os.path.isdir(full):
        return ""
    # Containment is decided on the resolved paths, because a lane behind a symlinked parent (the
    # external-disk lanes root) has a resolved target that never matches its spelling, and spelling
    # equality would refuse every target in it.  The target must still be a plain folder, and must
    # still resolve inside the resolved lane, so a link out of the lane is refused as before.
    real_lane = os.path.realpath(lane)
    real = os.path.realpath(full)
    if not real.startswith(real_lane + os.sep):
        return ""
    return real


def deletable_target(lane: str, rel: str) -> tuple:
    """(absolute folder, '') when a dependency target may be deleted right now, else ('', refusal).  Called
    immediately before the delete (and at the same point in a dry run), because the folder can change between
    planning and deleting: it must still be a plain folder inside the lane, and must hold no nested git
    repository (a clone under .venv/src from pip install -e, or one under build/).  A DerivedData folder must
    also hold only what Xcode writes there."""
    full = safe_target_path(lane, rel)
    if not full:
        return "", "not a plain folder inside the lane"
    why = nested_repo_blocker(full) or derived_data_blocker(full)
    if why:
        return "", why
    return full, ""


def deletable_xcode_target(lane: str, rel: str, ctx: LaneContext) -> tuple:
    """deletable_target for Xcode build output (HH-286), whatever the folder is called.  Called right before the
    delete.  Besides those checks the folder must be Xcode's by its contents, git must track nothing in it,
    nothing in it may have changed within retire_inactive_days, no folder above it in the lane may carry a keep
    marker, and nothing may be open in the lane or running from it."""
    full = safe_target_path(lane, rel)
    if not full:
        return "", "not a plain folder inside the lane"
    if not is_xcode_output(full):
        return "", "not Xcode build output"
    above = lane
    for part in ["", *rel.split("/")[:-1]]:
        above = os.path.join(above, part)
        if os.path.lexists(os.path.join(above, KEEP_SENTINEL)):
            return "", f"keep marker in {above}"
    why = nested_repo_blocker(full) or xcode_contents_blocker(full)
    if why:
        return "", why
    # icase: on a case-insensitive disk the index can spell the folder another way.
    res, err = _git(ctx.runner, lane, ["ls-files", "-z", "--", f":(top,literal,icase){rel}"])
    if res is None or res.returncode != 0:
        return "", f"ls-files: {err or 'git exited ' + str(res.returncode)}"
    if res.stdout:
        return "", "git tracks files in it"
    days = ctx.settings.retire_inactive_days
    if tree_changed_within(full, days * 86400.0, ctx.clock, cap=NESTED_WALK_CAP):
        return "", f"build output changed within {days:g} days, or could not be read fully"
    why = _live_processes(lane, ctx) or _live_open_files(lane, ctx)
    if why:
        return "", why
    return full, ""


def remove_dependency_tree(path: str, on_bytes=None) -> int:
    """Delete cooperatively through directory descriptors, never following links.

    The caller proves lane safety before entry.  A changing tree or new keep/git
    marker refuses further deletion; already removed files are counted exactly.
    """
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    removed = 0

    def clear(fd):
        nonlocal removed
        with os.scandir(fd) as listing:
            for entry in listing:
                budget.check()
                if entry.name.casefold() in {".git", KEEP_SENTINEL}:
                    raise OSError("protected marker appeared during dependency cleanup")
                st = entry.stat(follow_symlinks=False)
                if stat.S_ISDIR(st.st_mode):
                    child = os.open(entry.name, flags, dir_fd=fd)
                    try:
                        clear(child)
                    finally:
                        os.close(child)
                    budget.check()
                    os.rmdir(entry.name, dir_fd=fd)
                else:
                    budget.check()
                    os.unlink(entry.name, dir_fd=fd)
                    removed += st.st_size
                    if on_bytes is not None:
                        on_bytes(removed)
    budget.check()
    parent = os.open(os.path.dirname(path), flags)
    try:
        name = os.path.basename(path)
        fd = os.open(name, flags, dir_fd=parent)
        try:
            clear(fd)
        finally:
            os.close(fd)
        budget.check()
        os.rmdir(name, dir_fd=parent)
    finally:
        os.close(parent)
    return removed


# --------------------------------------------------------------------------- the action log


def append_action_log(data_dir: Path, entry: Mapping[str, Any]) -> None:
    """One JSON line per real action: when, what, how big, and the exact command.  Never raises."""
    try:
        data_dir.mkdir(parents=True, exist_ok=True)
        log = data_dir / ACTION_LOG_NAME
        try:
            if log.stat().st_size > ACTION_LOG_MAX_BYTES:
                log.replace(data_dir / (ACTION_LOG_NAME + ".1"))
        except OSError:
            pass
        row = dict(entry)
        row.setdefault("at", _dt.datetime.now(_dt.timezone.utc).isoformat(timespec="seconds"))
        with open(log, "a", encoding="utf-8") as handle:
            handle.write(json.dumps(row, sort_keys=True) + "\n")
    except (OSError, TypeError, ValueError):
        pass
