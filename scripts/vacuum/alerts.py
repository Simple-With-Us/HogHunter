from __future__ import annotations

import os
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Mapping

from .pressure import disk_free_floors
from .store import VacuumStore

LAUNCHD_LABEL = "com.simplewithus.hoghunter.robotic-vacuum"

# HH-258.  How long the disk may sit at or under the pressure line with no
# cleaning run finishing before the owner is told.  Under that line the watch
# starts a pressure clean every half hour (resource_watch.clean_cooldown_sec)
# and the full cadence runs every four hours, so six hours is one and a half
# full intervals, the same slack the overdue alerts allow, and twelve missed
# pressure cleans.  On 2026-12-03 reclaim did nothing for 14 hours at 99% full
# and nobody was told.  `alerts.reclaim_stalled_hours` in the config overrides it.
RECLAIM_STALLED_HOURS = 6.0

# The steps that reclaim disk space under pressure: the two that run the
# hoghunter-clean engine, and the one that clears idle lanes' build folders,
# which reports ran only when it acted.  A run counts as cleaning when one of
# them ran, or when any step freed bytes.  Every other step is left out on
# purpose: pm2_logs and vitest_temp_dbs report ran in every janitor run, and
# grok_sessions in every pressure run, even when they do nothing, so a run
# whose reclaim failed or was skipped every time still looked like cleaning,
# and the alert never spoke.
_RECLAIM_STEPS = frozenset({"hoghunter_reclaim", "janitor_cache_reclaim", "pressure_apps_deps"})

# Set to any value but 0, false, no, off, or empty and notify_macos posts nothing.  Tests and dry runs set it
# so that a Mac never shows a real banner from code that was only meant to be exercised.
NO_NOTIFY_ENV = "HOGHUNTER_NO_NOTIFY"
_FALSY = frozenset({"", "0", "false", "no", "off"})


@dataclass
class AlertDecision:
    should_notify: bool
    kind: str
    message: str
    recovered: bool = False


def launchd_loaded(home_label: str = LAUNCHD_LABEL) -> bool:
    if sys.platform != "darwin":
        return True
    try:
        uid = subprocess.check_output(["id", "-u"], text=True).strip()
        domain = f"gui/{uid}"
        out = subprocess.check_output(["launchctl", "print", f"{domain}/{home_label}"], text=True, stderr=subprocess.DEVNULL)
        return "path =" in out or "program =" in out
    except (subprocess.CalledProcessError, FileNotFoundError, subprocess.TimeoutExpired):
        return False


def notifications_suppressed(env: Mapping[str, str] | None = None) -> bool:
    env = os.environ if env is None else env
    return env.get(NO_NOTIFY_ENV, "").strip().lower() not in _FALSY


def plist_path(home: Path) -> Path:
    return home / "Library" / "LaunchAgents" / f"{LAUNCHD_LABEL}.plist"


def _is_real_tick(record: Any) -> bool:
    return isinstance(record, dict) and not record.get("dry_run")


def vacuum_ever_installed(store: VacuumStore, cfg: dict[str, Any], home: Path | None = None) -> bool:
    """True once the Vacuum has been installed or the owner asked to hear about it being absent.

    Any one of these is enough: its launch agent plist is on disk, history.json already holds a real (not dry
    run) record, or `alerts.alert_when_not_installed` is true in the config (default false).  A Vacuum that was
    never installed has nothing to be unloaded, so it must not nag."""
    block = cfg.get("alerts")
    if isinstance(block, dict) and block.get("alert_when_not_installed") is True:
        return True
    if os.path.exists(str(plist_path(Path(home) if home else store.home))):
        return True
    return any(_is_real_tick(r) for r in store.load_history())


def evaluate_alerts(
    store: VacuumStore, cfg: dict[str, Any], now: float | None = None, home: Path | None = None
) -> list[AlertDecision]:
    now = now or time.time()
    intervals = cfg.get("intervals_seconds", {})
    mult = float(cfg.get("overdue_multiplier", 1.5))
    state = store.load_alert_state()
    decisions: list[AlertDecision] = []

    if sys.platform == "darwin" and not vacuum_ever_installed(store, cfg, home):
        # Never installed: stay quiet, and drop any stale "active" flag without a "loaded again" banner for
        # something that was never loaded.
        prev = state.get("launchd_missing", {})
        state["launchd_missing"] = {"active": False, "last_sent": prev.get("last_sent", 0)}
        decisions.append(AlertDecision(False, "launchd_missing", ""))
    else:
        launchd_ok = launchd_loaded() if sys.platform == "darwin" else True
        decisions.append(
            _dedupe(
                state,
                key="launchd_missing",
                condition_active=sys.platform == "darwin" and not launchd_ok,
                kind="launchd_missing",
                active_message="Robotic Vacuum is not loaded in the background.  Scheduled cleaning will not run until you install or reload it.",
                recovered_message="Robotic Vacuum is loaded again.  Scheduled cleaning resumed.",
                now=now,
            )
        )

    for trigger, interval in (("watch", intervals.get("watch", 300)), ("janitor", intervals.get("janitor", 1800)), ("full", intervals.get("full", 14400))):
        last = store.last_run_for(trigger)
        is_overdue = False
        if last:
            ended = float(last.get("ended_at") or last.get("started_at") or 0)
            if ended > 0 and (now - ended) > float(interval) * mult:
                is_overdue = True
        title = {"watch": "pressure check", "janitor": "worktree janitor", "full": "full vacuum"}[trigger]
        decisions.append(
            _dedupe(
                state,
                key=f"overdue_{trigger}",
                condition_active=is_overdue,
                kind=f"overdue_{trigger}",
                active_message=f"The scheduled {title} has not finished in time.",
                recovered_message=f"The scheduled {title} is running on time again.",
                now=now,
            )
        )

    run_failed = False
    history = store.load_history()
    if history:
        last = history[-1]
        # Keyed on the failed steps, not the exit code: a partial run exits 0 so it does not read as a failed run,
        # but a step that fails every time must not go quiet.  The banner says "failed step(s)", which is true.
        fails = [s for s in (last.get("steps") or []) if s.get("status") == "failed"]
        run_failed = bool(fails)
    decisions.append(
        _dedupe(
            state,
            key="run_failed",
            condition_active=run_failed,
            kind="run_failed",
            active_message="The last cleaning run reported failed step(s).  Open Robotic Vacuum for details.",
            recovered_message="The latest cleaning run completed without failures.",
            now=now,
        )
    )

    # Reclaim stopped, whatever the cause: a peer holding the lock for hours,
    # a tick that never finishes, a reclaim that fails or is skipped every
    # time.  The overdue alerts above say a cadence is late; this one says the
    # disk is low and nothing is cleaning it.
    stalled = reclaim_stalled(store, cfg, now, history)
    free_gb, hours = stalled if stalled is not None else (0.0, 0)
    decisions.append(
        _dedupe(
            state,
            key="reclaim_stalled",
            condition_active=stalled is not None,
            kind="reclaim_stalled",
            active_message=(f"Disk space is low ({free_gb:.0f} GB free) and no cleaning run has finished "
                            f"in {hours} hours.\u00a0 Open Hog Hunter to see what is holding it up."),
            recovered_message="Cleaning runs are finishing again.",
            now=now,
        )
    )

    # The last cleaner report said its open-file checks were unavailable: lsof
    # is stuck on a filesystem that is not answering, so the cleaner leaves
    # alone everything that needs that check.  A run like that still finishes
    # and fails nothing, so neither alert above would speak.
    stuck = last_stuck_lsof(history)
    decisions.append(
        _dedupe(
            state,
            key="lsof_stuck",
            condition_active=bool(stuck),
            kind="lsof_stuck",
            active_message=(f"Disk cleanup is limited: lsof is stuck on a filesystem that is not answering "
                            f"({stuck or 0} stuck), so anything that needs an open-file check is left alone."),
            recovered_message="Disk cleanup can check open files again.",
            now=now,
        )
    )

    store.save_alert_state(state)
    return [d for d in decisions if d.should_notify]


def _ran_cleaning(raw: Any) -> bool:
    """True for a real run that finished and in which a reclaim step ran
    (_RECLAIM_STEPS), or any step freed bytes.

    A lock skip, a dry run, an unfinished record, a run of check steps only
    (the quiet five-minute watch), and a janitor run whose reclaim failed or
    was skipped while its log and test-database steps reported ran, do not
    count.  It goes by status, not bytes: a healthy disk under the line whose
    reclaim ran and found nothing to remove is still being cleaned."""
    if not _is_real_tick(raw) or VacuumStore.is_lock_skip(raw):
        return False
    try:
        if float(raw.get("ended_at") or 0) <= 0:
            return False
    except (TypeError, ValueError):
        return False
    for step in raw.get("steps") or []:
        if not isinstance(step, dict):
            continue
        if step.get("status") == "ran" and step.get("step_id") in _RECLAIM_STEPS:
            return True
        try:
            if int(step.get("bytes_freed") or 0) > 0:
                return True
        except (TypeError, ValueError):
            continue
    return False


def _stall_hours(cfg: dict[str, Any]) -> float:
    block = cfg.get("alerts")
    value = block.get("reclaim_stalled_hours", RECLAIM_STALLED_HOURS) if isinstance(block, dict) else RECLAIM_STALLED_HOURS
    try:
        hours = float(value)
    except (TypeError, ValueError):
        return RECLAIM_STALLED_HOURS
    return hours if hours > 0 else RECLAIM_STALLED_HOURS


def reclaim_stalled(
    store: Any, cfg: dict[str, Any], now: float, history: list[dict[str, Any]] | None = None
) -> tuple[float, int] | None:
    """(free GB, whole hours since a cleaning run last finished) when reclaim has stalled, else None.

    Stalled means the disk is at or under the pressure line and no cleaning
    run has finished for `alerts.reclaim_stalled_hours`.  The free space is
    the watch's last reading, the number the panel shows; with no reading it
    is unknown and the alert stays quiet rather than guess.  A history with no
    finished cleaning run at all counts from its oldest record, and an empty
    history is a Vacuum that has not run yet, which is not a stall."""
    raw_free = store.scheduler_state().get("prev_disk_free_gb")
    try:
        free = float(raw_free)
    except (TypeError, ValueError):
        return None
    if free != free:  # NaN
        return None
    try:
        _crit_gb, pressure_line = disk_free_floors(cfg)
    except (AttributeError, TypeError, ValueError):
        # A floor in the config that is not a number would raise out of
        # evaluate_alerts and silence every alert at once.  Judge against the
        # default line instead, as _stall_hours does for its own key: a stall
        # is exactly what the owner must still hear about.
        _crit_gb, pressure_line = disk_free_floors({})
    if free > pressure_line:
        return None
    history = store.load_history() if history is None else history
    real = [r for r in history if _is_real_tick(r)]
    finished = [float(r.get("ended_at") or 0) for r in real if _ran_cleaning(r)]
    if finished:
        since = max(finished)
    else:
        starts = []
        for r in real:
            try:
                started = float(r.get("started_at") or 0)
            except (TypeError, ValueError):
                continue
            if started > 0:
                starts.append(started)
        if not starts:
            return None
        since = min(starts)
    waited = now - since
    if waited < _stall_hours(cfg) * 3600:
        return None
    return free, int(waited // 3600)


def last_stuck_lsof(history: list[dict[str, Any]]) -> int | None:
    """What the newest cleaner report said about lsof (StepResult.stuck_lsof), or None when none said.

    0 means the cleaner asked lsof, lsof answered, and the open-file checks
    worked, more than 0 is how many lsof processes were stuck.  A run that never
    asked lsof, or one in which no lsof answered, records no value, so it
    neither clears nor raises this."""
    for raw in reversed(history):
        if not _is_real_tick(raw):
            continue
        for step in reversed(raw.get("steps") or []):
            value = step.get("stuck_lsof") if isinstance(step, dict) else None
            if isinstance(value, int) and not isinstance(value, bool):
                return value
    return None


def _dedupe(
    state: dict[str, Any],
    key: str,
    condition_active: bool,
    kind: str,
    active_message: str,
    recovered_message: str,
    now: float,
) -> AlertDecision:
    prev = state.get(key, {})
    was_active = bool(prev.get("active"))
    if condition_active:
        if not was_active or (now - float(prev.get("last_sent", 0)) > 3600):
            state[key] = {"active": True, "last_sent": now}
            return AlertDecision(True, kind, active_message)
        return AlertDecision(False, kind, active_message)
    if was_active:
        state[key] = {"active": False, "last_sent": now}
        return AlertDecision(True, kind, recovered_message, recovered=True)
    state[key] = {"active": False, "last_sent": prev.get("last_sent", 0)}
    return AlertDecision(False, kind, active_message)


def hog_hunter_running() -> bool:
    """True when the Hog Hunter app is already up.

    Telling an app to display a notification launches it when it is not
    running, so the vacuum used to open the Hog Hunter window on the owner's
    screen every time an alert fired.  The banner is posted without the app
    unless the app is already there.
    """
    try:
        result = subprocess.run(["pgrep", "-x", "HogHunter"], capture_output=True, text=True, timeout=5)
    except (subprocess.TimeoutExpired, FileNotFoundError, OSError):
        return False
    return result.returncode == 0 and bool(result.stdout.strip())


def notify_macos(title: str, body: str) -> None:
    if notifications_suppressed():
        return
    if sys.platform != "darwin":
        return
    escaped_body = _escape_apple(body)
    escaped_title = _escape_apple(title)
    if hog_hunter_running():
        script = (
            'try\n'
            f'  tell application "Hog Hunter" to display notification "{escaped_body}" with title "{escaped_title}"\n'
            'on error\n'
            f'  display notification "{escaped_body}" with title "{escaped_title}"\n'
            'end try'
        )
    else:
        # Script Editor's own command posts the banner and launches nothing.
        script = f'display notification "{escaped_body}" with title "{escaped_title}"'
    try:
        subprocess.run(["osascript", "-e", script], check=False, timeout=10)
    except (subprocess.TimeoutExpired, FileNotFoundError):
        pass


def _escape_apple(text: str) -> str:
    return text.replace("\\", "\\\\").replace('"', '\\"')
