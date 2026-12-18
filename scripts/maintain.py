#!/usr/bin/env python3
"""Maintain — Hog Hunter scheduled Mac cleaning.

Replaces com.jay.mac-cleanup, com.jay.disk-janitor, and com.jay.mac-resource-watch
with a single launchd agent driven from this repo.  `scripts/robotic-vacuum.py` is a
backward-compatible alias for installed launchd jobs and shims.

Usage:
  maintain.py --tick scheduler          # every 5 min from launchd
  maintain.py --run-now full|janitor|watch
  maintain.py --run-step STEP_ID         # run exactly one step, by id
  maintain.py --dry-run [--tick scheduler | --run-now full|janitor|watch|pressure | --run-step STEP_ID]
                                        # plan only: prints JSON, deletes and records nothing
  maintain.py --status [--json]
  maintain.py --check-alerts
  maintain.py --set-step STEP_ID on|off
"""
from __future__ import annotations

import argparse
import json
import os
import re
import stat
import subprocess
import sys
import threading
import time
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT / "scripts") not in sys.path:
    sys.path.insert(0, str(REPO_ROOT / "scripts"))


# The watchdog that kills a wedged tick.
#
# The launchd job runs this every five minutes.  A tick that wedges -- on a
# slow disk, mid-import, with the host swapping -- blocks every tick after
# it, because launchd will not start a second instance of a StartInterval job
# while one is running.  The maintainer then stops without ever saying so:
# the panel keeps showing the last status it wrote and the disk fills up
# anyway.  A tick that cannot finish has to die so the next one can start.
#
# Measured 2026-10-19: a launchd tick sat in PyImport_ImportModule for 17
# minutes and had written nothing.  The same tick, run by hand, took seven
# seconds.
#
# The number lives in vacuum.config rather than here, because the engine
# derives the reclaim step's own budget from it.  The budget has to sit above
# the longest tick the engine can legitimately run, or the watchdog kills work
# that was still inside its own budget.  A watch tick that decides to clean
# hands off to a pressure run, and the cache reclaim step alone runs
# hoghunter-clean with a budget plus a grace (engine.py
# `_RECLAIM_BUDGET_SECONDS` and `_RECLAIM_GRACE_SECONDS`), so 900s leaves
# room for that step without the watchdog cutting it short.  When the two were
# written down separately they could drift, and a drift here is a tick killed
# in the middle of its work.
#
# Everything from here to the arm (`_start_tick_watchdog(_tick_timeout)`)
# uses the standard library alone, and nothing in it may import from this
# repository.  The first three repo imports used to be exactly that:
# `vacuum.config`, `vacuum.lock` and `vacuum.budget`, each called a leaf
# module and imported "before the watchdog is armed" on the ground that a leaf
# has nothing heavy behind it.  But `vacuum.config` is not a leaf: importing
# any name from the package runs `vacuum/__init__.py` first, and that imports
# `vacuum.models`.  So three repo files were read from the Maintain runtime's
# own folder before any watchdog existed.  That folder sits on the external
# drive (`~/apps/lanes/_managed/hoghunter/maintain-runtime`), and on
# 2026-12-16, with the host at load 215 and its swap full, one tick spent 45
# minutes and more inside those imports and was still there: no watchdog, no
# log line, no banner, and launchd starting no second tick.  The ticks before
# it, on the same afternoon, were each stopped by the watchdog at 900s.
#
# So the watchdog is armed first and the repo's own imports come after it
# (HH-285).  What the watchdog needs from those modules is written down here
# a second time, and tests hold each copy to its original:
#   TICK_WATCHDOG_SEC        -> _TICK_WATCHDOG_SEC
#   expand_path(DEFAULT_DATA_DIR) -> _maintain_data_dir()
#   work_budget.terminate_all()   -> _owned_work_stopped()
_TICK_WATCHDOG_SEC = 900.0
_MAINTAIN_DATA_DIR = "~/Library/Application Support/HogHunter/Maintain"


def _maintain_data_dir() -> Path:
    """The Maintain data folder, read the way vacuum.config's `expand_path`
    reads `DEFAULT_DATA_DIR`: `~` is the home folder, nothing else is
    expanded.  Standard library only, for a watchdog whose tick has not lived
    long enough to import vacuum.config."""
    return Path(_MAINTAIN_DATA_DIR.replace("~", str(Path.home()))).expanduser()


_watchdog_armed = False
_watchdog_deadline: float | None = None

# While the watchdog waits for owned cleanup processes to stop, it says so at
# most once a minute.  2026-12-03 it said so once a second for 13 hours, 1.7 MB
# of the same line, and nobody read it.
_WATCHDOG_WAIT_LINE_SEC = 60.0
# A tick the watchdog stops never reaches its own alert check, and launchd
# starts no other tick while this one waits, so the watchdog checks the alerts
# itself: when it fires, and then once an hour for as long as it waits.  On
# 2026-12-03 nothing else was alive to notice, and nobody was told for 14 hours.
_WATCHDOG_ALERT_EVERY_SEC = 3600.0
# The alert check runs in a thread of its own and is never waited on longer
# than this.  A tick that wedged in an import holds the import lock, and an
# import from the watchdog would wait on it forever.
_WATCHDOG_ALERT_JOIN_SEC = 30.0

# A tick that wedges inside its own vacuum imports never defines
# `_check_alerts_now`, so its watchdog cannot run the alert check: the check
# needs those modules, and an import from the watchdog would wait on the
# tick's.  When the wedge is deterministic every tick wedges the same way, and
# the log used to be the only place it showed (HH-262).  The watchdog then
# posts one banner of its own, with the standard library alone.  Everything
# it needs is defined here, above the arm, because nothing below the arm
# exists while the tick is wedged.
_WEDGE_BANNER_TITLE = "Hog Hunter"
_WEDGE_BANNER_BODY = (
    "The maintenance tick is stuck before it could check the disk alerts.\u00a0 "
    "Hog Hunter keeps trying, and the maintain log says more."
)
# At most one such banner in this long, across ticks.  A wedged tick is
# stopped after TICK_WATCHDOG_SEC and launchd starts the next one about five
# minutes later, so without a limit a deterministic wedge would post a banner
# about every 20 minutes.
_WEDGE_BANNER_EVERY_SEC = 6 * 3600.0
# The marker that carries that limit from one tick to the next, in the
# Maintain data folder.  It holds the wall-clock time of the last banner.
_WEDGE_BANNER_MARKER_NAME = "watchdog-wedge-banner.json"
_WEDGE_BANNER_MARKER_MAX_BYTES = 4096
# osascript gets this long, well inside the alert thread's join.
_WEDGE_BANNER_POST_TIMEOUT_SEC = 10.0
# The switch vacuum.alerts reads (`NO_NOTIFY_ENV`, `_FALSY`): any value but
# empty, 0, false, no or off and no banner is posted.  vacuum.alerts imports
# the store, so it cannot be imported before the watchdog is armed, and these
# copies are held to it by test_the_no_notify_copy_matches_vacuum_alerts.
_WEDGE_NO_NOTIFY_ENV = "HOGHUNTER_NO_NOTIFY"
_WEDGE_NO_NOTIFY_FALSY = frozenset({"", "0", "false", "no", "off"})
# One log line for each outcome of `_wedge_banner`.  It follows the line that
# says the alert check could not run, once the banner returns.  A banner
# that outlasts the alert thread's join writes it late, or never if the tick
# exits first.  An outcome not listed here gets a line of its own too.
_WEDGE_BANNER_LOG = {
    "posted": "watchdog posted a banner saying the tick is stuck in its imports",
    "recent": "watchdog posted no banner: one was recorded less than six hours ago",
    "suppressed": "watchdog posted no banner: HOGHUNTER_NO_NOTIFY turns banners off",
    "not_macos": "watchdog posted no banner: this is not macOS",
    "posted_unrecorded": ("watchdog posted a banner saying the tick is stuck in its imports, but could not record "
                          "it in the Maintain data folder, so the next wedged tick may post another"),
    "refused": "watchdog posted no banner: its marker is a link or not a plain file",
}
# A temporary record older than this was left by a watchdog exit that cut
# its write short (`os._exit` runs no cleanup), and the next record removes
# it.  A record takes milliseconds, so nothing live is ever this old.
_WEDGE_BANNER_TEMP_STALE_SEC = 3600.0
_O_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
_O_NONBLOCK = getattr(os, "O_NONBLOCK", 0)


def _wedge_banner_suppressed(env=None) -> bool:
    """True when HOGHUNTER_NO_NOTIFY asks for no banners, read exactly as
    vacuum.alerts.notifications_suppressed reads it."""
    env = os.environ if env is None else env
    return env.get(_WEDGE_NO_NOTIFY_ENV, "").strip().lower() not in _WEDGE_NO_NOTIFY_FALSY


def _wedge_banner_marker() -> Path:
    """Where the watchdog records its last wedge banner: the Maintain data folder."""
    return _maintain_data_dir() / _WEDGE_BANNER_MARKER_NAME


def _post_wedge_banner(title: str, body: str, *, run=None, platform: str | None = None) -> None:
    """Post a macOS banner with osascript, as vacuum.alerts.notify_macos does.

    Standard library only, an argument list and never a shell, and only on
    macOS.  It raises when the banner was not posted (not macOS, osascript
    missing, too slow or failing), so the caller says so in the log instead
    of claiming a banner that never showed."""
    if (sys.platform if platform is None else platform) != "darwin":
        raise OSError("not macOS")
    run = subprocess.run if run is None else run

    def escaped(text: str) -> str:
        return text.replace("\\", "\\\\").replace('"', '\\"')

    script = f'display notification "{escaped(body)}" with title "{escaped(title)}"'
    try:
        result = run(["osascript", "-e", script], check=False, timeout=_WEDGE_BANNER_POST_TIMEOUT_SEC)
    except subprocess.TimeoutExpired:
        raise TimeoutError(f"osascript did not finish in {_WEDGE_BANNER_POST_TIMEOUT_SEC:.0f}s") from None
    code = getattr(result, "returncode", 0)
    if code:
        raise OSError(f"osascript exited {code}")


def _wedge_banner_marker_state(marker: Path, now: float) -> str:
    """`recent` while the marker holds a banner recorded less than
    `_WEDGE_BANNER_EVERY_SEC` ago, `refused` when something other than a
    plain file sits at its path, and `due` otherwise.

    A link is never followed: a link, a folder or anything else that is not a
    plain file is refused and left alone.  Any error while a plain file is
    opened, read, parsed or checked makes it due, whatever the error is: a
    file that cannot be read, that is not JSON, that nests too deep to parse,
    or whose time is not a number, is not finite or is too big for a float.
    A time ahead of the clock is due too.  Nothing in the file can then
    silence the banner for good, because the banner that goes out rewrites
    it."""
    try:
        before = os.lstat(marker)
    except Exception:  # noqa: BLE001 -- no marker, or none that can be seen, is due
        return "due"
    if not stat.S_ISREG(before.st_mode):
        return "refused"
    try:
        fd = os.open(marker, os.O_RDONLY | _O_NOFOLLOW | _O_NONBLOCK)
    except Exception:  # noqa: BLE001 -- a marker that cannot be opened is not a recent banner
        return "due"
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return "refused"
        data = os.read(fd, _WEDGE_BANNER_MARKER_MAX_BYTES + 1)
        posted_at = json.loads(data.decode("utf-8"))["posted_at"]
        if isinstance(posted_at, bool) or not isinstance(posted_at, (int, float)):
            return "due"
        # NaN and both infinities fail this range check, and an integer too big
        # for a float raises OverflowError here, which the guard makes due.
        return "recent" if 0 <= now - posted_at < _WEDGE_BANNER_EVERY_SEC else "due"
    except Exception:  # noqa: BLE001 -- OverflowError and RecursionError too (HH-262 review)
        return "due"
    finally:
        try:
            os.close(fd)
        except OSError:
            pass


def _prune_wedge_banner_temps(marker: Path) -> None:
    """Remove temporary records a watchdog exit cut short.

    Only names a record writes (`.<marker name>.<pid>.<8 hex>.tmp`) beside
    the marker, only plain files, by a look that follows no link, and only
    those untouched for `_WEDGE_BANNER_TEMP_STALE_SEC`.  The age is read
    from the real clock, since it is compared with the files' own times.
    Anything else is left alone, and nothing here can fail the record.
    No lock is taken: the scan keeps names only, and each is checked again
    by `lstat` right before its own `unlink`.  Writers take no lock and never reuse a
    name (pid and 32 random bits, created `O_EXCL`), so a lock would only
    order pruners, and a second pruner can only turn an `unlink` into
    ENOENT (HH-262 review on PR 450)."""
    pattern = re.compile(re.escape(f".{marker.name}.") + r"[0-9]+\.[0-9a-f]{8}\.tmp")
    cutoff = time.time() - _WEDGE_BANNER_TEMP_STALE_SEC
    try:
        with os.scandir(marker.parent) as entries:
            leftovers = [entry.path for entry in entries if pattern.fullmatch(entry.name)]
    except (OSError, ValueError):
        return
    for path in leftovers:
        try:
            st = os.lstat(path)
            if stat.S_ISREG(st.st_mode) and st.st_mtime < cutoff:
                os.unlink(path)
        except (OSError, ValueError):
            pass


def _record_wedge_banner(marker: Path, now: float) -> bool:
    """Record a banner that went out at `now`.

    The record goes to a new temporary file beside the marker, opened without
    following a link, and is renamed into place, so a reader sees the old
    marker or the new one and never half of one.  Its mode is set with fchmod
    as well as asked for at the open, because the process umask applies to
    the open: under one that masks the owner's read bit the marker would be
    left unreadable, read as due, and the six-hour limit would not hold
    (HH-262 review).  The Maintain data folder is created when it is missing,
    and leftovers of records a watchdog exit cut short are removed first.
    False when the banner cannot be recorded."""
    try:
        marker.parent.mkdir(parents=True, exist_ok=True)
    except (OSError, ValueError):
        return False
    _prune_wedge_banner_temps(marker)
    try:
        temp = marker.with_name(f".{marker.name}.{os.getpid()}.{os.urandom(4).hex()}.tmp")
        fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | _O_NOFOLLOW, 0o600)
    except (OSError, ValueError):
        return False
    try:
        try:
            os.fchmod(fd, 0o600)
            payload = json.dumps({"posted_at": now}).encode("ascii")
            while payload:
                payload = payload[os.write(fd, payload):]
        finally:
            os.close(fd)
        os.replace(temp, marker)
        return True
    except (OSError, ValueError):
        try:
            os.unlink(temp)
        except OSError:
            pass
        return False


def _wedge_banner(*, notifier=None, clock=None, marker=None, env=None, platform: str | None = None) -> str:
    """Post the banner for a tick wedged in its imports, at most once every
    `_WEDGE_BANNER_EVERY_SEC` across ticks, and say what happened.

    Returns `suppressed`, `not_macos`, `recent`, `refused`, `posted`,
    `posted_unrecorded` or `failed: <error>`.  `posted` means the notifier
    returned, and the default one returns only when osascript exited 0.  The
    banner is posted first and recorded only once it went out, as the team's
    rule for saved data asks (HH-262 review): a post that fails records
    nothing, so the next wedged tick tries again, and a banner that went out
    but cannot be recorded is `posted_unrecorded`, so the log says the next
    wedged tick may post another.  Off macOS nothing is recorded or posted.  The notifier, the clock,
    the marker path, the environment and the platform can all be injected.
    The one test that takes every default points HOME at a temporary folder
    and replaces `subprocess.run`, so no test runs osascript or touches the
    real data folder."""
    if _wedge_banner_suppressed(env):
        return "suppressed"
    if (sys.platform if platform is None else platform) != "darwin":
        return "not_macos"
    now = (time.time if clock is None else clock)()
    path = _wedge_banner_marker() if marker is None else Path(marker)
    state = _wedge_banner_marker_state(path, now)
    if state != "due":
        return state
    try:
        (_post_wedge_banner if notifier is None else notifier)(_WEDGE_BANNER_TITLE, _WEDGE_BANNER_BODY)
    except Exception as exc:  # noqa: BLE001 -- a banner must never break the barrier
        return f"failed: {type(exc).__name__}: {str(exc)[:200]}"
    if not _record_wedge_banner(path, now):
        return "posted_unrecorded"
    return "posted"


def _watchdog_alerts(join_seconds: float = _WATCHDOG_ALERT_JOIN_SEC, banner=None) -> None:
    """Run the alert check without letting it hold up the watchdog.

    No failure may delay or break the watchdog: its one job is the lock
    barrier, and an alert that cannot be posted must never get in its way.  The
    check itself, `_check_alerts_now`, is defined below the vacuum imports and
    uses them as they are, so it never imports anything.  A watchdog that
    fires while those imports are still wedged finds it undefined, and cannot
    check the alerts then: the check needs those modules, and an import from
    here would wait on the main thread's.  It writes that to the log and posts
    a banner of its own instead, standard library only and at most once every
    six hours across ticks (`_wedge_banner`, HH-262; `banner` stands in for it
    in tests).  A second line says whether the banner went out, or why not,
    once the banner returns: one still running when the join ends writes it
    late, or never if the tick exits first.  The banner runs in the same bounded thread as the check, so it
    cannot hold up the barrier either.  Any other failure of the check is
    written to the log too."""
    def say(line: str) -> None:
        try:
            sys.stderr.write(line)
            sys.stderr.flush()
        except Exception:  # noqa: BLE001
            pass

    def run() -> None:
        # Looked up by name, so a NameError raised inside the check is not
        # mistaken for the check being undefined.  It is defined after the
        # last vacuum import, so defined means those imports finished.
        check = globals().get("_check_alerts_now")
        if check is None:
            say("[hoghunter] watchdog could not check the alerts: the tick never finished its imports\n")
            try:
                outcome = str((banner or _wedge_banner)())
            except BaseException as exc:  # noqa: BLE001 -- observability must never break the barrier
                outcome = f"failed: {type(exc).__name__}: {str(exc)[:200]}"
            line = _WEDGE_BANNER_LOG.get(outcome)
            if line is None and outcome.startswith("failed"):
                line = f"watchdog banner {outcome[:300]}"
            elif line is None:
                line = f"watchdog banner gave an outcome this log does not know: {outcome[:200]!r}"
            say(f"[hoghunter] {line}\n")
            return
        try:
            check()
        except BaseException as exc:  # noqa: BLE001 -- observability must never break the barrier
            say(f"[hoghunter] watchdog alert check failed: {type(exc).__name__}: {str(exc)[:200]}\n")

    try:
        worker = threading.Thread(target=run, name="hoghunter-watchdog-alerts", daemon=True)
        worker.start()
        worker.join(join_seconds)
    except Exception:  # noqa: BLE001
        pass


def _waited_text(seconds: float) -> str:
    """How long the watchdog has waited, for its log line: 45s, 12m, 3h 05m."""
    total = max(0, int(seconds))
    if total < 60:
        return f"{total}s"
    minutes = total // 60
    if minutes < 60:
        return f"{minutes}m"
    return f"{minutes // 60}h {minutes % 60:02d}m"


def _owned_work_stopped() -> bool:
    """True when no cleanup process this tick started can still change the
    disk.

    While the tick is still inside its imports `work_budget` is not bound, and
    that is not a failure to learn the answer: every owned process group is
    started through that module, so a tick that never imported it started
    none.  Read as a failure, as a plain `work_budget.terminate_all()` would
    be through its NameError, the watchdog would wait for processes that do
    not exist and hold the launchd slot for good."""
    budget = globals().get("work_budget")
    if budget is None:
        return True
    try:
        return bool(budget.terminate_all())
    except Exception:
        return False


def _watchdog_exit(seconds: float) -> None:
    """Exit the process once the tick has overrun its budget."""
    time.sleep(seconds)
    sys.stderr.write(
        f"[hoghunter] scheduler tick exceeded {seconds:.0f}s; "
        "exiting so the next tick can run\n"
    )
    sys.stderr.flush()
    # Stop/reap owned process groups before handing serialization back.
    # A dead parent is not proof its deleting child is gone.  If a kernel
    # operation cannot yet be killed, keep the owner alive and hold the lock
    # rather than let the next cleaner overlap it.  (An lsof stuck in the
    # kernel does not count: it cannot change the disk, HH-258.)
    started = time.monotonic()
    last_line: float | None = None
    last_alerts: float | None = None
    while True:
        stopped = _owned_work_stopped()
        now = time.monotonic()
        if last_alerts is None or now - last_alerts >= _WATCHDOG_ALERT_EVERY_SEC:
            last_alerts = now
            _watchdog_alerts()
        if stopped:
            break
        if last_line is None or now - last_line >= _WATCHDOG_WAIT_LINE_SEC:
            last_line = now
            sys.stderr.write(
                "[hoghunter] waiting for owned cleanup processes to stop "
                f"({_waited_text(now - started)} so far); lock retained\n"
            )
            sys.stderr.flush()
        time.sleep(1)
    # Keep the owner record until this PID actually dies.  Releasing here
    # would let a peer enter while the main thread can still unlink files.
    # The next reader recovers a well-formed dead-PID owner immediately.
    os._exit(3)


def _start_tick_watchdog(seconds: float) -> None:
    """Arm the watchdog.  Nothing is lost when it fires: the store writes
    through a temporary file and renames it, so a kill leaves the last good
    state in place.  A temporary file a kill strands between the write and
    the rename is removed by a later tick once it is an hour old
    (`VacuumStore.prune_stale_temps`).

    Arming happens twice per tick -- once below, before the vacuum imports,
    and once from main() -- and the second call is a no-op.  Two threads
    would both be harmless, but one keeps the exit message single.
    """
    global _watchdog_armed, _watchdog_deadline
    if seconds <= 0 or _watchdog_armed:
        return
    # Imports and store startup can consume minutes on a busy external disk.
    # The second arm in main must never buy that time back.
    _watchdog_deadline = time.monotonic() + seconds
    _watchdog_armed = True
    threading.Thread(target=_watchdog_exit, args=(seconds,), daemon=True).start()


class _QuietParserError(Exception):
    """Raised instead of argparse's print-and-exit on a bad flag."""


class _MaintainParser(argparse.ArgumentParser):
    """The parser for this tool, with a quiet failure mode.

    argparse's default `error()` writes a usage block and the message to
    stderr and then exits.  The pre-import watchdog arm parses before main()
    has had any chance to report anything, so a malformed `--tick-timeout`
    produced two usage blocks and two identical errors: one from the arm's
    parser, which knew only three options, and one from main()'s.  The arm
    asks for quiet failures so main() stays the only reporter of the
    mistake, as its own docstring promises.
    """

    quiet_errors = False

    def error(self, message: str) -> None:
        if self.quiet_errors:
            raise _QuietParserError(message)
        super().error(message)


def _build_parser(quiet: bool = False) -> _MaintainParser:
    """The one parser definition for this tool.

    main() and the pre-import watchdog arm both build from here, so the two
    can never disagree about what a flag means or how a repeated flag is
    read.  The arm builds it quietly and without the help action: it runs at
    import time, and a `--help` on the command line has to reach main()'s
    parser rather than print help and exit during the import.
    """
    parser = _MaintainParser(
        description="Hog Hunter Maintain",
        add_help=not quiet,
    )
    parser.quiet_errors = quiet
    parser.add_argument("--tick", choices=["scheduler"], help="Run the combined scheduler tick")
    parser.add_argument(
        "--tick-timeout",
        type=float,
        # The copy of vacuum.config.TICK_WATCHDOG_SEC, because this parser is
        # built before that module can be imported (see the top of the file).
        default=_TICK_WATCHDOG_SEC,
        help=(
            "Seconds after which a scheduler tick gives up and exits so the next one can start. "
            "0 disables the watchdog.  launchd will not run a second instance of the job while one "
            "is running, so a wedged tick otherwise stops the maintainer for good."
        ),
    )
    parser.add_argument("--run-now", choices=["watch", "janitor", "full", "pressure"], help="Run one cadence immediately")
    parser.add_argument(
        "--run-step",
        metavar="STEP_ID",
        help="Run exactly one step, by id.  The step's own toggle decides whether it runs.",
    )
    parser.add_argument("--status", action="store_true", help="Print health and last run summary")
    parser.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON (with --status)")
    parser.add_argument("--check-alerts", action="store_true", help="Evaluate alerts and notify")
    parser.add_argument("--set-step", nargs=2, metavar=("STEP_ID", "on|off"), help="Toggle a cleaning step")
    parser.add_argument("--set-config", nargs=2, metavar=("KEY", "VALUE"), help="Set a maintain config value")
    parser.add_argument("--set-coolify-host", metavar="HOST", help="Set the SSH host or alias for remote server maintenance")
    parser.add_argument(
        "--dry-run",
        action="store_true",
        dest="dry_run",
        help="Plan only: run the tick (or the --run-now cadence) with every deleting step in plan-only mode and "
        "print the plan as JSON.  Nothing is deleted and history.json, scheduler state and status are not written.",
    )
    return parser


def _argv_tick_timeout(argv: list[str]) -> float | None:
    """The watchdog budget for this invocation, or None when it must not arm.

    Read straight off argv so the watchdog can be armed before the vacuum
    imports below, which is where the tick that prompted it wedged for 17
    minutes.  Parsed here rather than by main()'s parser because that has not
    run yet at this point.

    The parse has to agree with main()'s.  A hand-rolled scan would not:
    argparse accepts unambiguous abbreviations (`--tick-t 60`) and lets the
    LAST occurrence of a repeated flag win, and a scan that takes the first
    exact spelling sends the watchdog a different budget than the tick it is
    meant to bound.  `_watchdog_armed` then stops main() from correcting it,
    so the watchdog cannot self-correct and the two disagree for the whole
    run.  Both parsers are built by `_build_parser()`, so the option
    definitions are literally the same ones.

    A dry run is not a real tick and never gets a watchdog: its contract is a
    single complete JSON document, and a watchdog that fires mid-print would
    truncate it and exit 3.
    """
    parser = _build_parser(quiet=True)
    try:
        args, _ = parser.parse_known_args(argv)
    except (_QuietParserError, SystemExit):
        # `type=float` rejects a bad value, and this runs before main() has
        # had its chance to report the mistake properly.  The parser is quiet
        # so nothing has been printed yet.  Fall back to the default budget
        # rather than letting the failure escape from import time; main()
        # still owns the error message and the exit code.
        return _TICK_WATCHDOG_SEC if _argv_is_scheduler_tick(argv) else None
    if args.tick != "scheduler" or args.dry_run:
        return None
    return args.tick_timeout


def _argv_is_scheduler_tick(argv: list[str]) -> bool:
    """True when argv names a real scheduler tick, spelled out in full.

    Only consulted when the parse above failed, so it deliberately sticks to
    exact spellings rather than guessing at an abbreviation it could not read.
    """
    if "--dry-run" in argv:
        return False
    return any(arg == "--tick" and i + 1 < len(argv) and argv[i + 1] == "scheduler"
               for i, arg in enumerate(argv))


# Armed before the imports on purpose.  A wedge in an import happens before
# main() exists, so a watchdog armed down there cannot see it and launchd
# still refuses to start the next tick.
_tick_timeout = _argv_tick_timeout(sys.argv[1:])
if _tick_timeout is not None:
    _start_tick_watchdog(_tick_timeout)

# The repository's own imports, all of them after the watchdog.  The first
# three are standard library only once the package has loaded; vacuum.config
# owns the numbers the copies above stand in for.
from vacuum import budget as work_budget  # noqa: E402
from vacuum import lock as housekeeper_lock  # noqa: E402
from vacuum.config import DEFAULT_DATA_DIR, TICK_WATCHDOG_SEC, expand_path  # noqa: E402
from vacuum.alerts import NO_NOTIFY_ENV, evaluate_alerts, notify_macos  # noqa: E402
from vacuum.config import STEP_CATALOG, load_config, step_enabled  # noqa: E402
from vacuum.engine import VacuumEngine  # noqa: E402
from vacuum.models import TriggerKind  # noqa: E402
from vacuum.scheduler import (  # noqa: E402
    build_status,
    current_occupancy,
    occupancy_view,
    run_scheduler_tick,
    run_skipped_for_lock,
)
from vacuum.script_registry import bootstrap_registry  # noqa: E402
from vacuum.store import VacuumStore  # noqa: E402


def _check_alerts_now(store: VacuumStore | None = None) -> list:
    """Evaluate the alerts and post what is due: what `--check-alerts` runs, and
    what the tick watchdog runs for a tick that never reached its own check."""
    store = store or VacuumStore.open()
    # The same view the tick uses, so a cadence that is only waiting its
    # turn does not raise a banner here either.
    alerts = evaluate_alerts(occupancy_view(store, current_occupancy(store, store.cfg)), store.cfg)
    for alert in alerts:
        if alert.should_notify:
            notify_macos("Hog Hunter", alert.message)
    return alerts


def ensure_standard_mac_paths() -> None:
    standard_paths = [
        "/opt/homebrew/bin",
        "/opt/homebrew/sbin",
        "/usr/local/bin",
        "/usr/local/sbin",
        str(Path.home() / ".local/bin"),
    ]
    current = os.environ.get("PATH", "").split(os.pathsep)
    for p in reversed(standard_paths):
        if p not in current and os.path.isdir(p):
            current.insert(0, p)
    os.environ["PATH"] = os.pathsep.join(current)


ensure_standard_mac_paths()


def _dry_run(store: VacuumStore, args: argparse.Namespace) -> int:
    """Plan-only run.  Stdout is one JSON document and nothing else; nothing is persisted.

    It never evaluates alerts or calls notify_macos, so alert-state.json and history.json stay untouched.  The
    no-notify switch below is a second lock: nothing reached from here can post a banner, even by mistake."""
    os.environ[NO_NOTIFY_ENV] = "1"
    if args.run_now:
        engine = VacuumEngine(store.cfg, store.home)
        if args.run_now == "watch":
            state = store.scheduler_state()
            scratch: dict[str, object] = {}
            if "last_clean_at" in state:
                scratch["last_clean_at"] = state["last_clean_at"]
            prev = state.get("prev_disk_free_gb")
            record, _hits, _cleaned = engine.run_watch_tick(scratch, float(prev) if prev is not None else None, dry_run=True)
        else:
            pressure = args.run_now == "pressure"
            record = engine.run(TriggerKind(args.run_now), pressure=pressure, band="full" if pressure else "cheap", dry_run=True)
        result = {"dry_run": True, "plan": engine.plan, "records": [record.as_dict()]}
    else:
        result = run_scheduler_tick(store, dry_run=True)
    print(json.dumps(result, indent=2))
    return 0


def _run_single_step(store: VacuumStore, args: argparse.Namespace) -> int:
    """Run exactly one step, by id, and write the run the way --run-now writes it.

    A dry run plans only: it prints the plan and writes nothing -- no history, no status, no scheduler
    state.  A real run appends the record to history and publishes the status, and it never touches the
    scheduler clock: a manual step is not a cadence, so it must not make one look like it has already run.
    """
    engine = VacuumEngine(store.cfg, store.home, on_step=store.write_partial_run)
    record = engine.run_single_step(str(args.run_step), dry_run=args.dry_run)
    if args.dry_run:
        os.environ[NO_NOTIFY_ENV] = "1"
        print(json.dumps({"dry_run": True, "plan": engine.plan, "records": [record.as_dict()]}, indent=2))
        return 0
    store.append_run(record)
    store.clear_partial_run(record.run_id)
    status = build_status(store, store.cfg)
    store.publish_status(status)
    if args.as_json:
        print(json.dumps(record.as_dict(), indent=2))
    else:
        print(record.summary or f"run {record.run_id} exit={record.exit_code}")
    return record.exit_code


def main(argv: list[str] | None = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)

    if args.run_step and args.run_now:
        parser.error("--run-step and --run-now cannot be combined")

    if args.dry_run and (args.set_step or args.set_config or args.set_coolify_host or args.status or args.check_alerts):
        parser.error("--dry-run only combines with --tick, --run-now or --run-step")

    if args.run_step and args.run_step not in STEP_CATALOG:
        # Refused before the store is opened, so an unknown step leaves nothing behind at all.
        print(f"Unknown maintain step: {args.run_step}", file=sys.stderr)
        return 2

    store = VacuumStore.open()

    if args.run_step and not step_enabled(store.cfg, args.run_step):
        # The toggle is the one on/off control for a step, so an explicit run must not work around it.
        title = str(STEP_CATALOG[str(args.run_step)].get("title", args.run_step))
        print(f"{title} is off. Turn it on first.", file=sys.stderr)
        return 2

    bootstrap_registry(store.home, REPO_ROOT, store.cfg)

    if args.set_coolify_host is not None:
        host = args.set_coolify_host.strip()
        store.save_coolify_host(host)
        print(f"coolify_ssh_host -> {host or '(empty)'}")
        return 0

    if args.set_step:
        step_id, flag = args.set_step
        if step_id not in STEP_CATALOG:
            print(f"Unknown step: {step_id}", file=sys.stderr)
            return 2
        enabled = flag.lower() in ("on", "1", "true", "yes")
        store.save_step_toggles({step_id: enabled})
        print(f"{step_id} -> {'enabled' if enabled else 'disabled'}")
        return 0

    if args.set_config:
        key, value = args.set_config
        # Coerce numeric/bool if possible
        val: Any = value
        if value.lower() in ("true", "yes"):
            val = True
        elif value.lower() in ("false", "no"):
            val = False
        else:
            try:
                val = int(value)
            except ValueError:
                try:
                    val = float(value)
                except ValueError:
                    val = value
        store.save_config_value(key, val)
        print(f"config {key} -> {val}")
        return 0

    if args.run_step:
        return _run_single_step(store, args)

    if args.dry_run:
        return _dry_run(store, args)

    if args.tick == "scheduler":
        _start_tick_watchdog(args.tick_timeout)
        result = run_scheduler_tick(store, watchdog_deadline=_watchdog_deadline)
        if args.as_json:
            print(json.dumps(result, indent=2))
        return 0

    if args.run_now:
        engine = VacuumEngine(store.cfg, store.home, on_step=store.write_partial_run)
        if args.run_now == "watch":
            state = store.scheduler_state()
            watch_scratch: dict[str, object] = {}
            if "last_clean_at" in state:
                watch_scratch["last_clean_at"] = state["last_clean_at"]
            prev = state.get("prev_disk_free_gb")
            prev_f = float(prev) if prev is not None else None
            record, _hits, _cleaned = engine.run_watch_tick(watch_scratch, prev_f)
            store.append_run(record)
            patch = {k: watch_scratch[k] for k in ("prev_disk_free_gb", "last_clean_at") if k in watch_scratch}
            store.merge_scheduler_state(patch)
            if not run_skipped_for_lock(record):
                store.touch_scheduler("last_watch")
        else:
            trigger = TriggerKind(args.run_now if args.run_now != "pressure" else "pressure")
            pressure = args.run_now == "pressure"
            band = "full" if pressure else "cheap"
            record = engine.run(trigger, pressure=pressure, band=band)
            store.append_run(record)
            if not run_skipped_for_lock(record):
                store.touch_scheduler(f"last_{args.run_now if args.run_now != 'pressure' else 'full'}")
        store.clear_partial_run(record.run_id)
        status = build_status(store, store.cfg)
        store.publish_status(status)
        if args.as_json:
            print(json.dumps(record.as_dict(), indent=2))
        else:
            print(record.summary or f"run {record.run_id} exit={record.exit_code}")
        return record.exit_code

    if args.check_alerts:
        alerts = _check_alerts_now(store)
        if args.as_json:
            print(json.dumps([a.__dict__ for a in alerts if a.should_notify], indent=2))
        return 0

    if args.status:
        status = build_status(store, store.cfg)
        if args.as_json:
            print(json.dumps(status, indent=2))
        else:
            print(f"health: {status.get('health')}")
            print(f"launchd loaded: {status.get('launchd_loaded')}")
        return 0

    parser.print_help()
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
