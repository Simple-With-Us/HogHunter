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
# vacuum.config is a leaf module with no heavy imports, so importing it here
# -- before the watchdog is armed -- is safe.  The heavier vacuum imports
# still happen below, after the watchdog is up.
from vacuum.config import TICK_WATCHDOG_SEC  # noqa: E402

# vacuum.lock is a leaf module too: standard library only, no vacuum imports.
# The watchdog needs it because `os._exit` skips `finally` and `atexit`, so a
# killed tick used to leave the housekeeper lock behind and every tick after
# it did nothing for two hours.
from vacuum import lock as housekeeper_lock  # noqa: E402
from vacuum import budget as work_budget  # noqa: E402

_watchdog_armed = False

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


def _watchdog_alerts(join_seconds: float = _WATCHDOG_ALERT_JOIN_SEC) -> None:
    """Run the alert check without letting it hold up the watchdog.

    No failure may delay or break the watchdog: its one job is the lock
    barrier, and an alert that cannot be posted must never get in its way.  The
    check itself, `_check_alerts_now`, is defined below the vacuum imports and
    uses them as they are, so it never imports anything.  A watchdog that
    fires while those imports are still wedged finds it undefined, and cannot
    check the alerts then: the check needs those modules, and an import from
    here would wait on the main thread's.  It writes that to the log, the one
    case where a stopped tick still tells nobody (Known Limits in the HH-258
    rollout).  Any other failure of the check is written to the log too."""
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
        try:
            stopped = work_budget.terminate_all()
        except Exception:
            stopped = False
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
    state in place.

    Arming happens twice per tick -- once below, before the vacuum imports,
    and once from main() -- and the second call is a no-op.  Two threads
    would both be harmless, but one keeps the exit message single.
    """
    global _watchdog_armed
    if seconds <= 0 or _watchdog_armed:
        return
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
        default=TICK_WATCHDOG_SEC,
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
        return TICK_WATCHDOG_SEC if _argv_is_scheduler_tick(argv) else None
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
        result = run_scheduler_tick(store)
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
