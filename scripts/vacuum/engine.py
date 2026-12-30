from __future__ import annotations

import errno
import json
import math
import os
import shutil
import signal
import subprocess
import sys
import time
import uuid
from pathlib import Path
from typing import Any, Callable, NamedTuple, Optional

from . import budget as work
from . import lanes
from .config import STEP_CATALOG, TICK_WATCHDOG_SEC, expand_path, step_enabled, steps_for_trigger
from .janitor import RetirePlan, data_dir_for, keep_regex, plan_retire_worktrees, retire_worktrees
from .lock import HousekeeperLock, LockHeld
from .models import RunRecord, StepResult, StepStatus, TriggerKind
from .pressure import disk_free_floors, evaluate_hits, janitor_pressure_mode, sample_mac

# Steps that run the lane doctor.  Under extreme host load they are skipped like the other heavy janitor work.
#
# janitor_cache_reclaim is deliberately NOT in this list, and must not be added
# back.  It is the disk reclaim step: skipping it under load is a deadlock,
# because the disk pressure that loads the host is exactly what the step exists
# to clear.  The old guard made the step skip itself whenever the host was
# loaded, so on a host that most needed cleaning it never ran, and the disk
# slid to 100% while every run reported zero bytes freed.
#
# The step is safe under load.  It stays inside the cheap (safe) band and the
# reclaim engine bounds itself with --budget-sec=600 plus a 180 s hard stop, so
# it cannot run away on a busy host.
#
# Owner ruling 2026-10-02, recorded in the reclaim policy under
# bands.chunking.pressureShapesWorkNotScope: pressure changes the SHAPE of the
# work, never its SCOPE, and the load and swap thresholds "must never suppress
# the safe or semi-safe tiers".
_HEAVY_LANE_STEPS = ("janitor_worktree_retire", "pressure_apps_deps")

# How much of the run's work budget one lane step may use, and how much of that the lane doctor may take
# (HH-285).
#
# A run hands its steps one shared work budget.  A lane step used to take all of it.  The doctor's own
# wait can be DOCTOR_TIMEOUT_MAX_SECONDS (900), more than the whole budget, and nothing cut it shorter
# than what the tick had left.  On 2026-12-16 the Mac sat at load 215 with its swap full; the doctor,
# over 308 checkouts, ran past everything that remained (713 s), the dependency step ended "maintenance
# work budget exhausted", and lane retirement behind it was recorded "step not started".  That is the
# host that needs the cleanup most, and every tick of the day ended the same way.  The same doctor on
# the same Mac takes 102 s when nothing else is running.
#
# So a lane step may use at most this share of the work budget that remains when it starts, while other
# steps wait behind it; the rest is theirs.  Within its share, the doctor may take at most the same share
# again: a doctor slower than that is stopped, the last good report stands in for it, and the step still
# holds half its time to act.  Every removal is still re-checked live, so a cached report (a day old at
# most) retires only a lane that is exactly what the doctor saw.
_LANE_STEP_SHARE = 0.5
_DOCTOR_SHARE = 0.5


def _share_of_remaining(share: float) -> Optional[float]:
    """`share` of the work budget that remains, or None when no budget is in force."""
    current = work.current()
    if current is None:
        return None
    return max(0.0, current.remaining()) * share


def parse_server_maintenance_result(text: str) -> dict[str, Any]:
    """Validate evidence before an SSH response can report work or bytes."""
    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError("duplicate result field")
            result[key] = value
        return result
    if not isinstance(text, str) or len(text) > 1024 * 1024:
        raise ValueError("invalid result size")
    obj = json.loads(text, object_pairs_hook=unique)
    if (not isinstance(obj, dict) or type(obj.get("schema_version")) is not int or obj["schema_version"] != 1
            or obj.get("tool") != "hoghunter-server-maintenance"
            or obj.get("mode") != "scheduled" or obj.get("dry_run") is not False
            or obj.get("status") not in ("ran", "skipped", "partial", "failed", "cancelled")):
        raise ValueError("invalid result contract")
    for key in ("reclaimed_bytes", "removed_file_bytes", "candidate_count"):
        if type(obj.get(key)) is not int or obj[key] < 0:
            raise ValueError("invalid byte or candidate evidence")
    if type(obj.get("observed_free_delta_bytes")) is not int:
        raise ValueError("invalid free-space evidence")
    for key in ("before", "after"):
        sample = obj.get(key)
        if not isinstance(sample, dict):
            raise ValueError("missing disk evidence")
        for field in ("free_bytes", "total_bytes"):
            if type(sample.get(field)) is not int or sample[field] < 0:
                raise ValueError("invalid disk evidence")
        if sample["free_bytes"] > sample["total_bytes"]:
            raise ValueError("invalid filesystem size")
    duration = obj.get("duration_seconds")
    if type(duration) not in (int, float) or not math.isfinite(duration) or duration < 0:
        raise ValueError("invalid duration")
    lock = obj.get("lock")
    if not isinstance(lock, dict) or type(lock.get("acquired")) is not bool:
        raise ValueError("missing serialization evidence")
    if obj["status"] == "ran" and (lock["acquired"] is not True or lock.get("released") is not True):
        raise ValueError("unserialized success")
    strategies = obj.get("strategies")
    if not isinstance(strategies, list) or len(strategies) > 14:
        raise ValueError("invalid strategies")
    seen = set()
    for item in strategies:
        if (not isinstance(item, dict) or item.get("id") not in
                ("package-cache", "rotated-logs", "docker-images", "docker-build-cache",
                 "git-tmp-pack", "node-package-cache", "stale-tmp", "apt-crash", "journal-archived",
                 "agent-tmp-dirs", "fleet-scratch", "fleet-agent-cache", "fleet-lane-retire", "fleet-lane-deps")
                or item["id"] in seen or item.get("status") not in ("ran", "skipped", "failed", "partial",
                                                                    "report-only")):
            raise ValueError("invalid strategy result")
        seen.add(item["id"])
        for field in ("candidate_count", "removed_count", "attempted_count"):
            if type(item.get(field)) is not int or item[field] < 0:
                raise ValueError("invalid strategy evidence")
    if obj["candidate_count"] != sum(s["candidate_count"] for s in strategies):
        raise ValueError("candidate count mismatch")
    if obj["status"] == "ran" and not any(s["status"] == "ran" and (s["removed_count"] or s["attempted_count"]) for s in strategies):
        raise ValueError("success has no completed work evidence")
    if obj["status"] == "skipped" and obj["reclaimed_bytes"]:
        raise ValueError("skip cannot claim reclaimed bytes")
    return obj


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


def _plural(count: int, noun: str, plural: Optional[str] = None) -> str:
    """The count with the right form of the noun: "1 log", "0 logs", "2 folders".  Step reasons are shown to a
    person in the Robotic Vacuum, so none of them hedges the plural in parentheses."""
    return f"{count} {noun if count == 1 else (plural or noun + 's')}"

# Gates for the older `full` steps, from config/reclaim-policy.json: the xcode-artifacts and dev-caches rules skip
# while any of these processes run (skipWhenAny), a DerivedData project must be untouched for the cache idle gate
# (idlenessGates.cacheMinutes, 90), and an iOS DeviceSupport version for 7 days (idlenessGates.deviceSupportDays).
_BUILD_PROCESSES = ("xcodebuild", "swift-frontend", "clang")
_DERIVED_DATA_IDLE_SECONDS = 90 * 60.0
_DEVICE_SUPPORT_IDLE_SECONDS = 7 * 86400.0

# What the Xcode DerivedData step found and what it may do there (HH-285).  mode is "clear" or "report".  With no
# path, refused says why.  With a report, place and why complete its reason.
class _DerivedDataTarget(NamedTuple):
    path: Optional[Path]
    mode: str
    refused: str = ""
    place: str = ""
    why: str = ""


_XCODES_PLACE = "in the folder Xcode's setting names, left to the Hog Hunter disk reclaim step"
_XCODES_WHY = "because that rule identifies each folder first"
_TYPED_PLACE = "in the folder set in Settings > Maintenance"

# hoghunter-clean gets a time budget it keeps itself (--budget-sec), and a hard stop a little later.  The old
# single 900 s kill reported a failure and no bytes even when the cleaner had done most of its work.  The budget
# stays under the 900 s the steps used to get, so a tick is never longer than before.
#
# Derived from the watchdog rather than written down twice.  The reclaim step
# has to finish inside the tick that the watchdog kills, and the two numbers
# used to be hard-coded in two files, where nobody could tell they had to
# agree.  The reserve is what the rest of the tick needs: the other steps run
# before and after this one, and they have to fit too.
_RECLAIM_GRACE_SECONDS = 180
_RECLAIM_RESERVE_SECONDS = 120
_RECLAIM_BUDGET_SECONDS = max(30, int(TICK_WATCHDOG_SEC) - _RECLAIM_GRACE_SECONDS - _RECLAIM_RESERVE_SECONDS)

# The Spotlight index folder is protected by macOS (TCC).  A launchd job whose interpreter has no Full Disk Access
# is refused when it lists the folder, with EPERM ("Operation not permitted").  That is a state of the Mac, not a
# failure of the step, so the step reports it as skipped.  Nothing here tries to get around the protection.
_SPOTLIGHT_NEEDS_FDA = "skipped: needs Full Disk Access (macOS blocks the Spotlight index folder)"
_PROTECTED_ERRNOS = (errno.EPERM, errno.EACCES)

# Steps that interpret dry_run themselves (planning vs destructive apply).
_DRY_RUN_AWARE_STEPS = frozenset(
    {
        "resource_sample",
        "janitor_worktree_retire",
        "janitor_cache_reclaim",
        "pressure_apps_deps",
        "shutdown_simulators",
    }
)


def _subprocess_run(cmd: list[str], **kwargs: Any) -> subprocess.CompletedProcess[str]:
    return work.run_process(cmd, **kwargs)


def _cut_reason(text: str, limit: int = 200) -> str:
    """A step reason as the record keeps it: at most `limit` characters, cut at
    a space rather than inside a word, and without a separator left dangling."""
    if len(text) <= limit:
        return text
    cut = text[: limit + 1]
    space = cut.rfind(" ")
    if space <= 0:
        return text[:limit]
    return cut[:space].rstrip(" ;,:")


def _lsof_report(report: dict[str, Any]) -> tuple[Optional[int], str]:
    """What a hoghunter-clean report says about lsof: (StepResult.stuck_lsof, sentence for the reason).

    HH-258: an lsof stuck on a filesystem that is not answering makes every
    open-file check unavailable, and the cleaner then deletes nothing that
    needed one.  The sentence uses the report's numbers only, never a path.  A
    cleaner older than the keys, a run that never asked lsof (lsof_probed not
    True), or one in which no lsof answered (lsof_answered not True, when the
    report carries it) says nothing either way: (None, "")."""
    if "lsof_wedged" not in report:
        return None, ""
    if report.get("lsof_wedged") is not True:
        # Only a run in which lsof answered says lsof works.  A run with no
        # candidate that needed an open-file check never asked, and a run
        # whose every look timed out and was reaped asked and learned nothing;
        # recording 0 for either would tell the alert that lsof works again
        # while it may still be stuck.  `lsof_answered` says which, and a
        # cleaner that predates it is read by `lsof_probed`.
        if "lsof_answered" in report:
            return (0, "") if report.get("lsof_answered") is True else (None, "")
        return (0, "") if report.get("lsof_probed") is True else (None, "")
    try:
        stuck = int(report.get("stuck_lsof") or 0)
    except (TypeError, ValueError):
        stuck = 0
    stuck = max(1, stuck)
    return stuck, (
        "open-file checks were unavailable because lsof is stuck on a filesystem that is not answering "
        f"({stuck} stuck), so nothing needing that check was deleted"
    )


def _disk_free_bytes() -> int:
    """Free bytes on the data volume, or 0 when it cannot be measured.

    The cleaner measures and reports its own delta when it finishes.  A
    cleaner the tick's budget killed never prints that report, and the disk is
    the only witness left, so the parent measures it around the child.
    """
    for path in ("/System/Volumes/Data", "/"):
        try:
            st = os.statvfs(path)
        except OSError:
            continue
        try:
            return int(st.f_bavail * st.f_frsize)
        except (AttributeError, TypeError, ValueError):
            # This volume's free-space arithmetic did not work.  The next
            # path is still worth trying, so the loop continues rather than
            # reporting zero free space for a volume that was readable.
            continue
    return 0


def _run_in_own_group(cmd: list[str], timeout: float) -> tuple[int, str, str, bool]:
    """Run cmd in its own process group and return (exit code, stdout, stderr, timed_out).  On a timeout the whole
    group is killed, so the find, lsof or du the child started cannot outlive it and keep the disk busy.  Any other
    error while waiting (a broken pipe, an interrupt) kills the group too and is raised, so nothing is leaked and
    the step reports the real error instead of a budget overrun."""
    timeout = work.timeout(timeout)
    proc = work.spawn(
        cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
    )

    def partial_text(value) -> str:
        # TimeoutExpired carries bytes even when Popen(text=True).
        if isinstance(value, bytes):
            return value.decode(errors="replace")
        return value or ""

    try:
        out, err = proc.communicate(timeout=timeout)
        work.unregister(proc)
        try:
            work.check()
        except work.BudgetExceeded:
            # The child finished and printed its report; the tick's deadline
            # passed while the parent was waiting for it.  That report is the
            # truth about what the child did, so it is handed back rather than
            # thrown away.  The caller's next step sees the spent budget and
            # the tick ends there, with this step's result kept.
            return proc.returncode, out or "", err or "", False
        return proc.returncode, out or "", err or "", False
    except subprocess.TimeoutExpired as exc:
        # A second communicate() waits for pipe EOF, which an escaped session
        # can hold indefinitely.  Keep the bytes already read and reap only
        # the owned leader/group through the common cleanup path.
        work.kill_group(proc)
        try:
            work.check()
        except work.BudgetExceeded:
            # The tick ran out of time.  The bytes the child had already freed
            # are real and the output it managed to print is real, so both are
            # handed back instead of raising and losing the step.  The
            # caller's next step sees the spent budget and the tick ends
            # there, with this step's result kept.
            pass
        return -1, partial_text(exc.output), partial_text(exc.stderr), True
    except BaseException:
        work.kill_group(proc)
        raise


class VacuumEngine:
    def __init__(
        self,
        cfg: dict[str, Any],
        home: Path | None = None,
        runner: Optional[Callable[..., Any]] = None,
        doctor_runner: Optional[lanes.DoctorRunner] = None,
        clock: Callable[[], float] = time.time,
        on_step: Optional[Callable[[RunRecord], None]] = None,
        monotonic: Callable[[], float] = time.monotonic,
        work_budget_seconds: Optional[float] = None,
        disk_free: Optional[Callable[[], int]] = None,
        watchdog_deadline: Optional[float] = None,
    ) -> None:
        self.home = home or Path.home()
        self.cfg = cfg
        self.lock_path = expand_path(str(cfg.get("housekeeper_lock", "")), self.home)
        # Injectable for tests: the process runner (git, pgrep, lsof, du), the doctor runner, and the clock.
        self._runner: Callable[..., Any] = runner or _subprocess_run
        self._doctor_runner = doctor_runner
        self._clock = clock
        self._monotonic = monotonic
        self._work_budget_seconds = (TICK_WATCHDOG_SEC - _RECLAIM_RESERVE_SECONDS
                                     if work_budget_seconds is None else work_budget_seconds)
        self._work_deadline = (None if watchdog_deadline is None else
                               watchdog_deadline - _RECLAIM_RESERVE_SECONDS)
        # Injectable for tests: the disk-free measurement around a reclaim.
        self._disk_free = disk_free or _disk_free_bytes
        self._active_record = None
        self._step_freed = 0
        self._step_incomplete = False
        # What the step was doing, for the record if its share of the time ends first (HH-285).
        self._step_cut = ""
        # What the step's hoghunter-clean report said about lsof (StepResult.stuck_lsof).
        self._step_stuck_lsof: Optional[int] = None
        # Called after every step with the run so far, so a tick the watchdog
        # kills still leaves a record of what it reclaimed.
        self._on_step = on_step
        self._planned_retire_plan: RetirePlan | None = None
        self._lane_report_cache: lanes.LaneReport | None = None
        self._busy_reason = ""
        # Itemized actions (dry run: what would happen; real run: what happened).  The CLI prints this.
        self.plan: list[dict[str, Any]] = []

    def _emit_partial(self, record: RunRecord, dry_run: bool = False) -> None:
        """Tell the store what this run has reclaimed so far.

        A tick the watchdog kills still has to report what it reclaimed, and
        a finished run is only appended to the history when it completes.  So
        the store keeps an in-progress copy that is overwritten as the run
        advances, and the status shows it beside the last completed run.

        A dry run reports nothing and writes nothing: it plans, it does not
        act, so there is nothing to have reclaimed.
        """
        if self._on_step is None or dry_run:
            return
        try:
            self._on_step(record)
        except Exception:  # noqa: BLE001 — bookkeeping must never kill a cleaning run
            pass

    def _child_drain_checkpoint(self, record: RunRecord, dry_run: bool, seconds: float) -> None:
        record.current_step = "child_shutdown"
        record.current_target = ""
        notice = next((s for s in record.steps if s.step_id == "child_shutdown"), None)
        if notice is None:
            notice = StepResult("child_shutdown", "Stop Cleanup Processes", StepStatus.FAILED,
                                reason="owned cleanup shutdown is unconfirmed; lock retained")
            record.steps.append(notice)
        notice.duration_ms = int(seconds * 1000)
        record.bytes_freed = sum(s.bytes_freed for s in record.steps)
        self._emit_partial(record, dry_run=dry_run)

    def _child_barrier(self, record: RunRecord, dry_run: bool):
        return work.child_barrier(
            on_wait=lambda seconds: self._child_drain_checkpoint(record, dry_run, seconds),
            monotonic=self._monotonic,
        )

    def _elapsed_ms(self, started: float) -> int:
        elapsed = self._monotonic() - started
        if not math.isfinite(elapsed) or elapsed < 0:
            raise ValueError("maintenance monotonic clock moved backwards")
        return int(elapsed * 1000)

    def _finish_record(self, record: RunRecord, started: float, *args, **kwargs) -> None:
        elapsed_ms = self._elapsed_ms(started)
        # Millisecond rounding across independent step clocks can differ by a
        # millisecond; a backwards clock is rejected above, never clamped away.
        record.overhead_duration_ms = max(0, elapsed_ms - sum(s.duration_ms for s in record.steps))
        record.finish(*args, **kwargs)

    @staticmethod
    def _merge_resource_sample(record: RunRecord, incoming: StepResult) -> None:
        existing = next((s for s in record.steps if s.step_id == "resource_sample"), None)
        if existing is None:
            record.steps.append(incoming)
            return
        existing.incomplete = existing.incomplete or incoming.incomplete
        if incoming.status == StepStatus.FAILED:
            existing.status = StepStatus.FAILED
        existing.duration_ms += incoming.duration_ms
        if incoming.reason and incoming.reason not in existing.reason.split(" | "):
            existing.reason = " | ".join(filter(None, (existing.reason, incoming.reason)))

    @staticmethod
    def _sample_reason(sample: dict[str, Any], phase: str) -> str:
        completeness = "complete" if sample.get("sample_complete", True) else "incomplete"
        disk = "available" if sample.get("disk_sample_ok", True) else "unknown"
        return f"{phase}: host observation {completeness}; disk reading {disk}"

    def _sample(self, record: RunRecord, dry_run: bool, phase: str = "cleanup preflight") -> dict[str, Any]:
        sample = sample_mac()
        incomplete = sample.get("sample_complete", True) is False
        if incomplete or any(s.step_id == "resource_sample" for s in record.steps):
            self._merge_resource_sample(record, StepResult(
                "resource_sample", "Check disk and memory", StepStatus.RAN,
                reason=self._sample_reason(sample, phase), incomplete=incomplete))
            self._emit_partial(record, dry_run=dry_run)
        return sample

    @work.bounded_run
    def run(
        self,
        trigger: TriggerKind,
        pressure: bool = False,
        band: str = "cheap",
        dry_run: bool = False,
    ) -> RunRecord:
        started = self._monotonic()
        record = RunRecord(
            run_id=uuid.uuid4().hex[:12],
            trigger=trigger,
            started_at=time.time(),
            band=band,
            pressure=pressure,
        )
        self._active_record = record
        step_ids = steps_for_trigger(self.cfg, trigger.value, pressure=pressure)
        self._planned_retire_plan = None
        self._lane_report_cache = None
        try:
            with HousekeeperLock(self.lock_path), self._child_barrier(record, dry_run):
                sample = self._sample(record, dry_run)
                mode = janitor_pressure_mode(sample, self.cfg.get("janitor", {}))
                for index, step_id in enumerate(step_ids):
                    if not step_enabled(self.cfg, step_id):
                        continue
                    meta = STEP_CATALOG.get(step_id, {})
                    title = str(meta.get("title", step_id))
                    if work.current().remaining() <= 0:
                        record.steps.append(StepResult(step_id, title, StepStatus.FAILED,
                                                       reason="maintenance work budget exhausted; step not started"))
                        self._emit_partial(record, dry_run=dry_run)
                        break
                    if mode == "hard" and step_id in _HEAVY_LANE_STEPS:
                        record.steps.append(
                            StepResult(step_id, title, StepStatus.SKIPPED, reason="host under extreme load; cheap steps only")
                        )
                        self._emit_partial(record, dry_run=dry_run)
                        continue
                    # A lane step or busy-host reclaim leaves time for later
                    # steps and can take all that remains when it is last.
                    steps_follow = index + 1 < len(step_ids)
                    self._run_step(step_id, pressure=pressure, band=band, sample=sample, mode=mode, dry_run=dry_run,
                                   time_share=_LANE_STEP_SHARE if steps_follow else None)
            self._finish_record(record, started)
        except LockHeld as exc:
            record.steps.append(
                StepResult("housekeeper_lock", "Housekeeper lock", StepStatus.SKIPPED, reason=str(exc))
            )
            self._finish_record(record, started, 0, summary="skipped; peer holds lock")
        finally:
            self._planned_retire_plan = None
            self._lane_report_cache = None
        return record

    @work.bounded_run
    def run_single_step(
        self,
        step_id: str,
        pressure: bool = False,
        band: str = "cheap",
        dry_run: bool = False,
    ) -> RunRecord:
        """Run exactly one step, under the housekeeper lock, and record it like any other run.

        The id names the step to run; the catalog decides whether it is a step at all, and the step's own
        toggle decides whether it runs.  A step that is off is reported as skipped rather than quietly
        ignored, so a manual run never works around the switch the owner set, and the record exits 2 so a
        caller sees the refusal.  The heavy lane steps keep the load guard the tick has: under extreme host
        load they are skipped, never pushed through.

        The record is a manual run: it is not a cadence, so it carries no cadence of its own and the
        scheduler clock is left alone by the caller.  A dry run plans only and deletes nothing.
        """
        started = self._monotonic()
        finish_exit = None
        finish_summary = ""
        record = RunRecord(
            run_id=uuid.uuid4().hex[:12],
            trigger=TriggerKind.MANUAL,
            started_at=time.time(),
            band=band,
            pressure=pressure,
        )
        self._active_record = record
        meta = STEP_CATALOG.get(step_id, {})
        title = str(meta.get("title", step_id))
        self._planned_retire_plan = None
        self._lane_report_cache = None
        try:
            with HousekeeperLock(self.lock_path), self._child_barrier(record, dry_run):
                if not step_enabled(self.cfg, step_id):
                    record.steps.append(
                        StepResult(step_id, title, StepStatus.SKIPPED, reason="step is off")
                    )
                    finish_exit, finish_summary = 2, "skipped; step is off"
                else:
                    sample = self._sample(record, dry_run)
                    mode = janitor_pressure_mode(sample, self.cfg.get("janitor", {}))
                    if mode == "hard" and step_id in _HEAVY_LANE_STEPS:
                        record.steps.append(
                            StepResult(step_id, title, StepStatus.SKIPPED, reason="host under extreme load; cheap steps only")
                        )
                        finish_exit, finish_summary = 2, "skipped; host under extreme load"
                    else:
                        self._run_step(step_id, pressure=pressure, band=band, sample=sample, mode=mode, dry_run=dry_run)
            self._finish_record(record, started, finish_exit, summary=finish_summary)
        except LockHeld as exc:
            record.steps.append(
                StepResult("housekeeper_lock", "Housekeeper lock", StepStatus.SKIPPED, reason=str(exc))
            )
            self._finish_record(record, started, 0, summary="skipped; peer holds lock")
        finally:
            self._planned_retire_plan = None
            self._lane_report_cache = None
        return record

    def _plan_step(self, step_id: str, dry_run: bool) -> Optional[StepResult]:
        """Prepare the work a step needs before it runs.

        Returns a failed StepResult when the planning itself fails (an invalid keep list, for example), so
        the step fails on its own terms instead of the run dying, and None when the step can go ahead."""
        self._planned_retire_plan = None
        if step_id != "janitor_worktree_retire":
            return None
        try:
            keep_regex(self.cfg)  # an invalid keep list fails the step before the doctor runs
            self._planned_retire_plan = plan_retire_worktrees(
                self.cfg,
                self.home,
                self._runner,
                report=lambda: self._lane_report(write=not dry_run),
                clock=self._clock,
                dry_run=dry_run,
            )
        except Exception as exc:  # noqa: BLE001 — bad operator config must not kill the tick
            meta = STEP_CATALOG.get(step_id, {})
            title = str(meta.get("title", step_id))
            return StepResult(step_id, title, StepStatus.FAILED, reason=str(exc)[:200])
        return None

    @work.bounded_run
    def run_watch_tick(
        self, rw_state: dict[str, Any], prev_free: Optional[float], dry_run: bool = False
    ) -> tuple[RunRecord, list[dict[str, Any]], bool]:
        started = self._monotonic()
        record = RunRecord(
            run_id=uuid.uuid4().hex[:12],
            trigger=TriggerKind.WATCH,
            started_at=time.time(),
        )
        self._active_record = record
        hits = []
        should_clean = False
        try:
            with HousekeeperLock(self.lock_path), self._child_barrier(record, dry_run):
                sample = sample_mac()
                # The floors come from the one resolver the panel reads, so
                # the pressure trigger fires where the status says the disk is
                # pressed, not at a separate set of lines.
                crit_gb, warn_gb = disk_free_floors(self.cfg)
                rw_floors = {**self.cfg.get("resource_watch", {}),
                             "disk_free_crit_gb": crit_gb, "disk_free_warn_gb": warn_gb}
                hits = evaluate_hits(sample, prev_free, rw_floors)
                # Only a sample that really came back from df is worth keeping.  A df
                # that failed reads as zero free, and writing that here would report a
                # critical shortage the disk does not have until the next tick lands.
                if sample.get("disk_sample_ok", True):
                    rw_state["prev_disk_free_gb"] = sample.get("disk_free_gb")
                self._merge_resource_sample(record,
                    StepResult(
                        "resource_sample",
                        "Check disk and memory",
                        StepStatus.RAN,
                        reason=self._sample_reason(sample, "watch check") + "; " +
                               (_plural(len(hits), "threshold hit") if hits else
                                "within limits" if sample.get("sample_complete", True) else
                                "unavailable readings are unknown"),
                        incomplete=sample.get("sample_complete", True) is False,
                    )
                )
                self._emit_partial(record, dry_run=dry_run)
                if hits:
                    now = time.time()
                    last_clean = float(rw_state.get("last_clean_at", 0))
                    crit = any(h.get("severity") == "critical" for h in hits)
                    cooldown = float(
                        self.cfg.get("resource_watch", {}).get(
                            "clean_cooldown_crit_sec" if crit else "clean_cooldown_sec", 7200
                        )
                    )
                    if now - last_clean >= cooldown:
                        should_clean = True
                        pressure_record = self.run(TriggerKind.PRESSURE, pressure=True, band="full", dry_run=dry_run)
                        for step in pressure_record.steps:
                            if step.step_id == "resource_sample":
                                self._merge_resource_sample(record, step)
                            else:
                                record.steps.append(step)
                        self._emit_partial(record, dry_run=dry_run)
                        rw_state["last_clean_at"] = now
                        if not dry_run:
                            # The sample above is the disk as it was BEFORE the
                            # cleanup.  Keeping it makes the status this same
                            # tick publishes report the shortage the run just
                            # resolved, so measure the disk again afterwards.
                            after = self._sample(record, dry_run, phase="after cleanup")
                            if after.get("disk_sample_ok", True):
                                rw_state["prev_disk_free_gb"] = after.get("disk_free_gb")
            self._finish_record(record, started, summary="watch tick")
        except LockHeld as exc:
            record.steps.append(
                StepResult("housekeeper_lock", "Housekeeper lock", StepStatus.SKIPPED, reason=str(exc))
            )
            self._finish_record(record, started, 0, summary="watch skipped; lock held")
        return record, hits, should_clean

    def _run_step(
        self,
        step_id: str,
        pressure: bool,
        band: str,
        sample: dict[str, Any],
        mode: str,
        dry_run: bool,
        time_share: Optional[float] = None,
    ) -> StepResult:
        """Run one step and record it.  time_share (a lane step or busy-host reclaim) bounds the
        step to that share of the work budget that remains, so the steps behind it still get their turn;
        the record of a step stopped that way says where it stopped and the run goes on (HH-285)."""
        meta = STEP_CATALOG.get(step_id, {})
        title = str(meta.get("title", step_id))
        started = self._monotonic()
        self._step_freed = 0
        self._step_incomplete = False
        self._step_cut = ""
        self._step_stuck_lsof = None
        share = None
        if time_share is not None and step_id in _HEAVY_LANE_STEPS:
            share = _share_of_remaining(time_share)
        elif time_share is not None and step_id == "hoghunter_reclaim" and mode in ("lean", "hard"):
            # Keep the full set of rules under pressure.  Shorten the
            # cleaner's work window only when its grace and a useful run
            # still fit, leaving the rest for the steps behind it.
            limited = _share_of_remaining(time_share)
            minimum = _RECLAIM_GRACE_SECONDS + 30
            if limited is not None and work.current().remaining() > minimum:
                share = max(minimum, limited)
        if self._active_record is not None:
            self._active_record.current_step = step_id
            self._active_record.current_target = ""
            self._emit_partial(self._active_record, dry_run=dry_run)
        try:
            work.check()
            if share is None:
                freed, reason, status = self._plan_and_dispatch(step_id, pressure, band, sample, mode, dry_run)
            else:
                # The step's own deadline.  The budget in force is this one inside the block and the run's
                # again after it, whichever way the block ends.
                step_budget = work.WorkBudget(share, self._monotonic)
                step_budget.deadline = min(step_budget.deadline, work.current().deadline)
                with work.scope(step_budget):
                    freed, reason, status = self._plan_and_dispatch(step_id, pressure, band, sample, mode, dry_run)
            result = StepResult(step_id, title, status, reason=reason, bytes_freed=freed,
                                incomplete=self._step_incomplete, stuck_lsof=self._step_stuck_lsof)
        except work.BudgetExceeded as exc:
            result = self._budget_ended(step_id, title, share is not None, exc)
        except Exception as exc:  # noqa: BLE001 — step boundary; record failure
            result = StepResult(step_id, title, StepStatus.FAILED, reason=str(exc)[:200],
                                bytes_freed=self._step_freed, incomplete=self._step_incomplete,
                                stuck_lsof=self._step_stuck_lsof)
        result.duration_ms = self._elapsed_ms(started)
        if self._active_record is not None:
            self._active_record.steps.append(result)
            self._emit_partial(self._active_record, dry_run=dry_run)
        # The checkpoint describes the instant it began; the final history
        # (or next checkpoint) also includes this checkpoint's own latency.
        result.duration_ms = self._elapsed_ms(started)
        return result

    def _plan_and_dispatch(
        self,
        step_id: str,
        pressure: bool,
        band: str,
        sample: dict[str, Any],
        mode: str,
        dry_run: bool,
    ) -> tuple[int, str, StepStatus]:
        """Plan, then run.  A plan that refuses (an invalid keep list) is the step's own failed outcome."""
        planned = self._plan_step(step_id, dry_run)
        if planned is not None:
            return planned.bytes_freed, planned.reason, planned.status
        return self._dispatch(step_id, pressure, band, sample, mode, dry_run)

    def _budget_ended(self, step_id: str, title: str, had_share: bool, exc: Exception) -> StepResult:
        """The record for a step the budget stopped.

        One exception, two different ends.  The run's own budget is spent: the step failed and the run
        stops there, as it always has.  Or the step spent the share it was given while the run still has
        time (a lane step, HH-285): what it did stands, the step says where it stopped, and the run goes
        on to the steps behind it."""
        run_budget = work.current()
        if had_share and run_budget is not None and run_budget.remaining() > 0:
            where = self._step_cut or "still working"
            return StepResult(
                step_id, title, StepStatus.RAN,
                reason=f"{where}; stopped at its share of the time so the steps after it can run",
                bytes_freed=self._step_freed, incomplete=True,
                stuck_lsof=self._step_stuck_lsof,
            )
        return StepResult(step_id, title, StepStatus.FAILED, reason=str(exc),
                          bytes_freed=self._step_freed, incomplete=self._step_incomplete,
                          stuck_lsof=self._step_stuck_lsof)

    def _dispatch(
        self,
        step_id: str,
        pressure: bool,
        band: str,
        sample: dict[str, Any],
        mode: str,
        dry_run: bool,
    ) -> tuple[int, str, StepStatus]:
        if sys.platform != "darwin" and step_id not in ("resource_sample",):
            return 0, "skipped on non-macOS host", StepStatus.SKIPPED

        if dry_run and step_id not in _DRY_RUN_AWARE_STEPS:
            return 0, "dry run; no changes", StepStatus.SKIPPED

        handlers: dict[str, Callable[..., tuple[int, str, StepStatus]]] = {
            "resource_sample": lambda: (0, "sampled", StepStatus.RAN),
            "xcode_device_support": self._xcode_device_support,
            "xcode_derived_data": self._xcode_derived_data,
            "core_simulator_caches": self._core_simulator_caches,
            "simctl_delete_unavailable": self._simctl_delete_unavailable,
            "shutdown_simulators": lambda: self._shutdown_simulators(dry_run),
            "npm_cache": self._npm_cache,
            "pnpm_store": self._pnpm_store,
            "yarn_cache": self._yarn_cache,
            "brew_cleanup": self._brew_cleanup,
            "hoghunter_reclaim": lambda: self._hoghunter_reclaim(band),
            "cleanmymac_cli": self._cleanmymac_cli,
            "pm2_logs": self._pm2_logs,
            "vitest_temp_dbs": self._vitest_temp_dbs,
            "spotlight_journals": self._spotlight_journals,
            "codex_archived_sessions": self._codex_archived_sessions,
            "grok_sessions": lambda: self._grok_sessions(pressure),
            "antigravity_brain": self._antigravity_brain,
            "pressure_apps_deps": lambda: self._pressure_apps_deps(dry_run) if pressure else (0, "not under pressure", StepStatus.SKIPPED),
            "coolify_remote": self._coolify_remote,
            "janitor_worktree_retire": lambda: self._janitor_worktree_retire(dry_run),
            "janitor_cache_reclaim": lambda: self._janitor_cache_reclaim(sample, mode, dry_run),
        }
        handler = handlers.get(step_id)
        if not handler:
            return 0, "unknown step", StepStatus.SKIPPED
        return handler()

    def _dir_size_before_clear(self, path: Path) -> int:
        if not path.exists():
            return 0
        total = 0
        try:
            for root, _dirs, files in os.walk(path):
                for f in files:
                    try:
                        total += (Path(root) / f).stat().st_size
                    except OSError:
                        pass
        except OSError:
            return 0
        return total

    def _clear_glob_children(self, directory: Path) -> tuple[int, str, StepStatus]:
        if not directory.is_dir():
            return 0, "path missing", StepStatus.SKIPPED
        before = self._dir_size_before_clear(directory)
        for child in directory.iterdir():
            try:
                if child.is_dir():
                    shutil.rmtree(child, ignore_errors=True)
                else:
                    child.unlink(missing_ok=True)
            except OSError:
                pass
        return before, "cleared", StepStatus.RAN

    def _build_running(self) -> str:
        """Non-empty when xcodebuild, swift-frontend or clang runs, or when the check itself failed.  This is the
        skipWhenAny gate of the xcode-artifacts and dev-caches rules in config/reclaim-policy.json."""
        for name in _BUILD_PROCESSES:
            probe = lanes.executable_state if name == "xcodebuild" else lanes.process_state
            busy, reason = probe(self._runner, name, f"{name} is running")
            if busy:
                return reason
        return ""

    def _clear_idle_children(self, directory: Path, idle_seconds: float, what: str) -> tuple[int, str, StepStatus]:
        """Delete the child folders of directory that nothing wrote to within idle_seconds, and only while no
        build runs.  A symlink, a loose file, a folder with a keep marker, and a folder that cannot be read in
        full (unreadable, or too large to walk) are kept."""
        if directory.is_symlink() or not directory.is_dir():
            return 0, "path missing", StepStatus.SKIPPED
        busy = self._build_running()
        if busy:
            return 0, f"skipped: {busy}", StepStatus.SKIPPED
        freed = cleared = kept = failed = 0
        try:
            children = sorted(directory.iterdir())
        except OSError as exc:
            return 0, f"cannot list {directory.name} ({type(exc).__name__})", StepStatus.SKIPPED
        for child in children:
            if child.is_symlink() or not child.is_dir():
                continue
            if os.path.lexists(child / lanes.KEEP_SENTINEL) or lanes.tree_changed_within(
                str(child), idle_seconds, self._clock, cap=lanes.NESTED_WALK_CAP
            ):
                kept += 1
                continue
            size = self._dir_size_before_clear(child)
            try:
                shutil.rmtree(child)
            except OSError:
                failed += 1
                continue
            freed += size
            cleared += 1
        reason = f"cleared {_plural(cleared, what + ' folder')}, kept {kept} in use or changed recently"
        if failed:
            reason += f", {failed} could not be removed"
        return freed, reason, StepStatus.RAN if cleared else StepStatus.SKIPPED

    def _report_idle_children(
        self, directory: Path, idle_seconds: float, place: str, why: str
    ) -> tuple[int, str, StepStatus]:
        """Count the child folders of directory that nothing wrote to within idle_seconds, and delete none.

        For a folder this step may only report, this run.  Elsewhere the step clears by age alone, which is enough
        where Xcode keeps DerivedData by convention and nowhere else; here a candidate the `xcode-artifacts` rule
        refuses, for what it holds or for an open handle, must not go from this step (HH-285).  The reason says
        where the folders are and why nothing went."""
        if directory.is_symlink() or not directory.is_dir():
            return 0, "path missing", StepStatus.SKIPPED
        try:
            children = sorted(directory.iterdir())
        except OSError as exc:
            return 0, f"cannot list {directory.name} ({type(exc).__name__})", StepStatus.SKIPPED
        idle = kept = 0
        for child in children:
            if child.is_symlink() or not child.is_dir():
                continue
            if os.path.lexists(child / lanes.KEEP_SENTINEL) or lanes.tree_changed_within(
                str(child), idle_seconds, self._clock, cap=lanes.NESTED_WALK_CAP
            ):
                kept += 1
            else:
                idle += 1
        reason = (
            f"left {idle} idle of {_plural(idle + kept, 'child folder')} {place}, "
            f"kept {kept} in use or changed recently; this step clears none there, {why}"
        )
        return 0, reason, StepStatus.SKIPPED

    def _xcode_device_support(self) -> tuple[int, str, StepStatus]:
        """Off by default (Mode 3 in docs/DEV-CLEANUP-PLAYBOOK.md).  When on: per OS version, untouched 7 days."""
        return self._clear_idle_children(
            self.home / "Library/Developer/Xcode/iOS DeviceSupport", _DEVICE_SUPPORT_IDLE_SECONDS, "DeviceSupport version"
        )

    def _derived_data_dir_problem(self, path: Path) -> str:
        """Why path cannot be the DerivedData folder, or "" when it can.  The step deletes every idle child of a
        folder typed in Settings > Maintenance, and reports the folder Xcode's setting names, so either has to be
        an absolute, real folder named DerivedData, and never the home folder or one of its parents."""
        if not path.is_absolute():
            return "not an absolute path"
        if path.is_symlink():
            return "a symlink"
        if not path.is_dir():
            return "not a folder"
        if path.name.lower() != "deriveddata":
            return "not a folder named DerivedData"
        try:
            real = path.resolve()
            home = self.home.resolve()
        except OSError as exc:
            return f"cannot resolve ({type(exc).__name__})"
        if real == home or real in home.parents or real == Path(real.anchor):
            return "the home folder or one of its parents"
        return ""

    def _xcodes_derived_data_setting(self) -> tuple[str, Optional[Path]]:
        """What Xcode's own setting says about where it keeps DerivedData, as far as this step may rely on it.

        "folder" with the folder the setting names, when that is a folder this step may look at; "absent" when
        Xcode's preferences say the setting is not there or names nothing; "unknown" for everything else, which is
        a read that failed or timed out, and a value that is not such a folder.  Only the first two are an answer
        about the folder, and a caller that deletes has to have one (Jet's review of the HH-285 follow-up)."""
        try:
            res = work.run_process(
                ["defaults", "read", "com.apple.dt.Xcode", "IDECustomDerivedDataLocation"],
                capture_output=True,
                text=True,
                timeout=5,
            )
        except Exception:
            return "unknown", None
        value = res.stdout.strip()
        if res.returncode != 0:
            # `defaults` exits 1 with this one wording when the key is not in the domain.  Anything else is a
            # failure, not an answer.
            missing = "does not exist" in (res.stderr or "")
            return ("absent" if missing else "unknown"), None
        if not value:
            return "absent", None
        custom = Path(value).expanduser()
        return ("unknown", None) if self._derived_data_dir_problem(custom) else ("folder", custom)

    def _default_derived_data(self) -> Path:
        return self.home / "Library/Developer/Xcode/DerivedData"

    def _is_default_derived_data(self, path: Path) -> bool:
        """Whether path is the default DerivedData folder, however it is spelled.

        A path that cannot be resolved answers False, which leaves the folder to the setting's own answer:
        only a True here sends the step to the clearing path."""
        default = self._default_derived_data()
        if path == default:
            return True
        try:
            return path.resolve() == default.resolve()
        except OSError:
            return False

    def _xcode_derived_data_path(self) -> _DerivedDataTarget:
        """Finds Xcode DerivedData and what this step may do there.

        The path set in Settings > Maintenance comes first, then the folder Xcode's own setting names
        (IDECustomDerivedDataLocation) when that is a DerivedData folder, then the default under home.  A
        configured path that fails _derived_data_dir_problem is a skip with the reason and no path, never a
        silent fall back to another folder; an Xcode-reported one that fails it is ignored.

        The folder Xcode's setting names is reported and never cleared, however the step was pointed at it: its
        path is the first thing a person would type in Settings > Maintenance, and typing it must not switch the
        deleting back on.  The default folder is the one exception: it keeps the step's older clearing behavior
        even when the setting names it, as the playbook and the rollout record state (_is_default_derived_data).
        For a typed path that takes an answer about the setting, so a look that failed, or a setting that is no
        folder this step may compare with, reports too.  Unknown is never "another folder".

        Xcode writes only where its setting points and leaves the default folder in place, empty, so the default
        must not hide the setting.  It used to win whenever it existed: on the owner's Mac this step answered
        "cleared 0, kept 0" on every full run while 24.6 GB sat in the folder Xcode's setting names (HH-285)."""
        kind, setting = self._xcodes_derived_data_setting()
        cfg_path = str(self.cfg.get("xcode_derived_data_path") or "").strip()
        if cfg_path:
            p = expand_path(cfg_path, self.home)
            problem = self._derived_data_dir_problem(p)
            if problem:
                return _DerivedDataTarget(None, "clear", refused=f"configured DerivedData path refused: {problem} ({p})")
            if kind == "unknown":
                return _DerivedDataTarget(
                    p, "report", place=_TYPED_PLACE, why="because Xcode's setting for DerivedData could not be read, and the folder may be the one it names"
                )
            if self._is_default_derived_data(p):
                return _DerivedDataTarget(p, "clear")
            if kind == "folder":
                same = self._same_folder(p, setting)
                if same is None:
                    return _DerivedDataTarget(
                        p, "report", place=_TYPED_PLACE, why="because it could not be compared with the folder Xcode's setting names, which it may be"
                    )
                if same:
                    return _DerivedDataTarget(p, "report", place=_XCODES_PLACE, why=_XCODES_WHY)
            return _DerivedDataTarget(p, "clear")
        if kind == "folder":
            if self._is_default_derived_data(setting):
                return _DerivedDataTarget(self._default_derived_data(), "clear")
            return _DerivedDataTarget(setting, "report", place=_XCODES_PLACE, why=_XCODES_WHY)
        return _DerivedDataTarget(self._default_derived_data(), "clear")

    @staticmethod
    def _same_folder(one: Path, other: Path) -> Optional[bool]:
        """Whether two paths name one folder on the disk, however each is spelled, or None when that cannot be
        told because either cannot be read now."""
        try:
            return one.samefile(other)
        except OSError:
            return None

    def _xcode_derived_data(self) -> tuple[int, str, StepStatus]:
        """Per project folder, untouched 90 minutes, and never while a build runs, in the default folder and in a
        path typed in Settings > Maintenance.

        The folder Xcode's own setting names is reported and left to the Hog Hunter disk reclaim step, whether
        the setting or a typed path brought the step there.  The default folder is the exception: it is cleared
        by age as before, also when the setting names it.  Every other folder the setting names is wherever the
        setting says, on the disk that carries the fleet's working copies, and this step clears by age alone;
        the `xcode-artifacts` rule identifies each candidate, checks for an open handle and asks everything again
        at the delete.  Until HH-285's follow-up this step cleared that folder too, so a child the rule refused
        could still go from here (Jet's read of the Dec 17, 2026 full run)."""
        target = self._xcode_derived_data_path()
        if target.path is None:
            return 0, target.refused, StepStatus.SKIPPED
        if not target.path.is_dir():
            return 0, f"DerivedData path missing ({target.path})", StepStatus.SKIPPED
        if target.mode == "report":
            return self._report_idle_children(
                target.path, _DERIVED_DATA_IDLE_SECONDS, target.place, target.why
            )
        return self._clear_idle_children(target.path, _DERIVED_DATA_IDLE_SECONDS, "DerivedData project")

    def _core_simulator_caches(self) -> tuple[int, str, StepStatus]:
        """Never runs anything.  Until Dec 25, 2026 it emptied `~/Library/Developer/CoreSimulator/Caches`;
        the owner then asked that Hog Hunter stop deleting iOS simulators, and their caches belong to them.
        The step stays in the catalog so the app's toggle for it keeps working; it only reports why it did nothing."""
        return (
            0,
            "not run: iOS simulator content is never deleted; manage simulators in Xcode",
            StepStatus.SKIPPED,
        )

    def _simctl_delete_unavailable(self) -> tuple[int, str, StepStatus]:
        """Never runs anything.  `xcrun simctl delete unavailable` deletes simulator devices (user simulator state)
        under CoreSimulator/Devices, which config/reclaim-policy.json and scripts/hoghunter-clean never touch.  The
        step stays in the catalog so the app's toggle for it keeps working; it only reports why it did nothing."""
        return (
            0,
            "not run: it would delete simulator devices in CoreSimulator/Devices, which no cleanup step touches",
            StepStatus.SKIPPED,
        )

    def _tool_command(self, tool_id: str, name: str) -> Optional[str]:
        """The command to run for an external tool: the installation picked under Connected CLI in Settings >
        Maintenance (`tool_paths`) when it is an absolute path to an executable file, otherwise the bare name
        for PATH to resolve.  None when neither exists, which the caller reports as not installed."""
        picked_paths = self.cfg.get("tool_paths")
        if isinstance(picked_paths, dict):
            picked = str(picked_paths.get(tool_id) or "").strip()
            if picked and os.path.isabs(picked) and os.path.isfile(picked) and os.access(picked, os.X_OK):
                return picked
        return name if shutil.which(name) else None

    def _shutdown_simulators(self, dry_run: bool = False) -> tuple[int, str, StepStatus]:
        """Shut down booted Xcode iOS Simulators when no build, test, or Simulator.app is active.  When Bitrig is
        running, 1 booted simulator is exempted so Bitrig can keep its single shared simulator across projects."""
        if not shutil.which("xcrun"):
            return 0, "xcrun not installed", StepStatus.SKIPPED
        busy, reason = lanes.executable_state(self._runner, "xcodebuild", "xcodebuild is running")
        if busy:
            return 0, f"skipped: {reason}", StepStatus.SKIPPED
        busy, reason = lanes.process_state(self._runner, "xctest", "xctest is running")
        if busy:
            return 0, f"skipped: {reason}", StepStatus.SKIPPED
        busy, reason = lanes.process_state(self._runner, r"Simulator\.app", "Simulator.app is open")
        if busy:
            return 0, f"skipped: {reason}", StepStatus.SKIPPED
        try:
            proc = self._runner(
                ["xcrun", "simctl", "list", "devices", "booted", "-j"],
                capture_output=True,
                text=True,
                timeout=60,
            )
        except Exception as exc:  # noqa: BLE001
            return 0, f"simctl list failed ({type(exc).__name__})", StepStatus.SKIPPED
        if getattr(proc, "returncode", 1) != 0:
            return 0, "simctl list failed", StepStatus.SKIPPED
        try:
            doc = json.loads(getattr(proc, "stdout", "") or "{}")
        except ValueError:
            return 0, "simctl list returned invalid JSON", StepStatus.SKIPPED
        booted: list[dict[str, str]] = []
        for items in (doc.get("devices") or {}).values():
            for dev in items or []:
                if isinstance(dev, dict) and dev.get("state") == "Booted" and dev.get("udid"):
                    booted.append({"udid": str(dev["udid"]), "name": str(dev.get("name", ""))})
        if not booted:
            return 0, "0 booted simulators", StepStatus.SKIPPED
        def _score_booted(idx_dev: tuple[int, dict[str, str]]) -> tuple[float, int]:
            idx, dev = idx_dev
            u = dev["udid"]
            t = 0.0
            reaper_state = self.home / "Library" / "Application Support" / "sim-idle-reaper" / "state.json"
            if reaper_state.is_file():
                try:
                    with open(reaper_state, encoding="utf-8") as f:
                        doc_reaper = json.load(f)
                    t = float(doc_reaper.get(u, 0.0))
                except Exception:
                    pass
            dev_dir = self.home / "Library" / "Developer" / "CoreSimulator" / "Devices" / u
            for sub in (dev_dir / "data", dev_dir):
                try:
                    t = max(t, sub.stat().st_mtime)
                except OSError:
                    pass
            return (t, -idx)

        bitrig_busy, _ = lanes.process_state(self._runner, "[Bb]itrig", "Bitrig is running")
        if bitrig_busy:
            if len(booted) == 1:
                return 0, "skipped: Bitrig is running (1 simulator exempt)", StepStatus.SKIPPED
            _exempt_idx, exempt_dev = max(enumerate(booted), key=_score_booted)
            targets = [dev for dev in booted if dev["udid"] != exempt_dev["udid"]]
        else:
            targets = booted
        suffix = ", kept 1 for Bitrig" if bitrig_busy else ""
        if dry_run:
            for dev in targets:
                self.plan.append({"step": "shutdown_simulators", "action": "would_shutdown", "udid": dev["udid"], "name": dev["name"]})
            return 0, f"would shut down {_plural(len(targets), 'booted simulator')}{suffix}", StepStatus.SKIPPED
        shut = 0
        failed = 0
        for dev in targets:
            try:
                res = self._runner(
                    ["xcrun", "simctl", "shutdown", dev["udid"]],
                    capture_output=True,
                    text=True,
                    timeout=120,
                )
                if getattr(res, "returncode", 1) == 0:
                    shut += 1
                    self.plan.append({"step": "shutdown_simulators", "action": "shutdown", "udid": dev["udid"], "name": dev["name"]})
                else:
                    failed += 1
            except Exception:  # noqa: BLE001
                failed += 1
        reason = f"shut down {_plural(shut, 'booted simulator')}{suffix}"
        if failed:
            reason += f", {failed} failed"
        return 0, reason, StepStatus.RAN if shut else StepStatus.SKIPPED

    def _npm_cache(self) -> tuple[int, str, StepStatus]:
        npm = self._tool_command("npm", "npm")
        if not npm:
            return 0, "npm not installed", StepStatus.SKIPPED
        if self._install_running("npm (install|ci|update|prune)"):
            return 0, self._skip_busy("npm install in progress"), StepStatus.SKIPPED
        # Only an npm install reads this cache.  A running xcodebuild does
        # not, and on a host that builds all day the build gate made this
        # step a permanent no-op.
        work.run_process([npm, "cache", "clean", "--force"], capture_output=True, timeout=300)
        npx = self.home / ".npm/_npx"
        if npx.is_symlink() or not npx.is_dir():
            return 0, "npm cache cleaned", StepStatus.RAN
        # Tools started with npx (MCP servers, for one) run from ~/.npm/_npx; keep it while any process names it.
        if self._pgrep_f(str(npx)):
            return 0, "npm cache cleaned; npx folder kept", StepStatus.RAN
        freed = self._dir_size_before_clear(npx)
        shutil.rmtree(npx, ignore_errors=True)
        return freed, "npm cache cleaned", StepStatus.RAN

    def _pnpm_store(self) -> tuple[int, str, StepStatus]:
        if not shutil.which("pnpm"):
            return 0, "pnpm not installed", StepStatus.SKIPPED
        if self._install_running("pnpm (install|update|add|import|dlx|link)"):
            return 0, self._skip_busy("pnpm install in progress"), StepStatus.SKIPPED
        # Only a pnpm install reads this store.  A running xcodebuild does
        # not, and on a host that builds all day the build gate made this
        # step a permanent no-op.
        work.run_process(["pnpm", "store", "prune"], capture_output=True, timeout=300)
        return 0, "pnpm store pruned", StepStatus.RAN

    def _yarn_cache(self) -> tuple[int, str, StepStatus]:
        if not shutil.which("yarn"):
            return 0, "yarn not installed", StepStatus.SKIPPED
        if self._install_running("yarn (install|add|upgrade|up|remove)|yarn$"):
            return 0, self._skip_busy("yarn install in progress"), StepStatus.SKIPPED
        # Only a yarn install reads this cache.  A running xcodebuild does
        # not, and on a host that builds all day the build gate made this
        # step a permanent no-op.
        work.run_process(["yarn", "cache", "clean"], capture_output=True, timeout=300)
        return 0, "yarn cache cleaned", StepStatus.RAN

    def _brew_cleanup(self) -> tuple[int, str, StepStatus]:
        """The brew rule of config/reclaim-policy.json: `brew cleanup --prune=all`, skipped while brew or node-gyp
        runs."""
        brew = self._tool_command("brew", "brew")
        if not brew:
            return 0, "brew not installed", StepStatus.SKIPPED
        if self._install_running(r"brew(\.sh|\.rb)? (install|upgrade|reinstall|update|cleanup|bundle|fetch|uninstall)"):
            return 0, self._skip_busy("brew install in progress"), StepStatus.SKIPPED
        if self._install_running("node-gyp"):
            return 0, self._skip_busy("node-gyp build in progress"), StepStatus.SKIPPED
        result = work.run_process([brew, "cleanup", "--prune=all"], capture_output=True, timeout=600)
        if result.returncode:
            return 0, f"brew cleanup exited {result.returncode}", StepStatus.FAILED
        return 0, "brew cleanup --prune=all finished", StepStatus.RAN

    def _measured_freed_bytes(self, free_before: int) -> int:
        """Bytes the disk gained since free_before, never negative.

        The host spends space while a reclaim runs, so the net change can be
        negative.  A negative number reaches the panel as "reclaimed -51.2 MB",
        which reads as a bug, so the floor is zero and the reason says what
        the host spent.
        """
        if free_before <= 0:
            return 0
        free_after = self._disk_free()
        if free_after <= 0:
            return 0
        return max(0, free_after - free_before)

    def _hoghunter_reclaim(
        self, band: str, *, off_home_xcode_limit_gb: float | None = None,
    ) -> tuple[int, str, StepStatus]:
        """Run hoghunter-clean with a time budget, report the bytes it really freed, and treat "budget spent" as
        a good partial run: it removes the most valuable things first and the next run rescans and carries on.
        Only a cleaner that overruns its budget plus the grace period, or exits non-zero, is a failure."""
        path = Path(str(self.cfg.get("hoghunter_clean", "")))
        if not path.is_file():
            return 0, "hoghunter-clean not found", StepStatus.SKIPPED
        budget = self._reclaim_budget()
        if work.current() is not None:
            remaining = work.current().remaining()
            if remaining <= _RECLAIM_GRACE_SECONDS:
                raise work.BudgetExceeded("maintenance work budget exhausted; insufficient reclaim shutdown reserve")
            budget = min(budget, max(1, int(remaining - _RECLAIM_GRACE_SECONDS)))
        cmd = [str(path), "--clean", f"--band={band}", "--json", f"--budget-sec={budget}"]
        if off_home_xcode_limit_gb is not None:
            cmd.append(f"--xcode-off-home-max-free-gb={off_home_xcode_limit_gb}")
        # The disk is measured around the child, so a child the tick's budget
        # stops is reported with what it actually freed.  The cleaner reports
        # its own delta when it finishes, and that one is preferred; this is
        # the witness for the runs that never get to print.
        free_before = self._disk_free() if off_home_xcode_limit_gb is None else None
        code, out, err, timed_out = _run_in_own_group(cmd, budget + _RECLAIM_GRACE_SECONDS)
        if timed_out:
            freed = self._measured_freed_bytes(free_before) if free_before is not None else 0
            self._step_incomplete = True
            reason = (f"stopped: hoghunter-clean overran its {budget}s budget by more than "
                      f"{_RECLAIM_GRACE_SECONDS}s")
            if free_before is not None:
                reason += f"; {lanes.format_size(freed)} measured before it was stopped"
            return freed, reason, StepStatus.FAILED
        if code != 0:
            tail = [ln for ln in (err or "").strip().splitlines() if ln.strip()]
            return 0, (tail[-1] if tail else f"reclaim exited {code}")[:200], StepStatus.FAILED
        try:
            report = json.loads(out)
        except ValueError:
            report = None
        if not isinstance(report, dict) or "applied_count" not in report:
            return 0, f"band={band}", StepStatus.RAN  # an older cleaner: it ran, and it cannot say what it freed
        applied = int(report.get("applied_count") or 0)
        failed = int(report.get("failed_count") or 0)
        total = int(report.get("actionable_count") or 0)
        freed = int(report.get("applied_bytes") or 0)
        # `applied_bytes` is the size the scan ESTIMATED before each delete,
        # not proof that the bytes came back.  The cleaner's df-verified
        # `disk_free_delta_gb` is the measured truth, so prefer it when the
        # cleaner is new enough to report it.  Reporting the estimate as
        # "freed" is how a run that deleted nothing still looked like a
        # success.  (Measured 2026-10-19: 6.48 GB estimated, 0.05 GB of
        # actual change, because the host spent it as fast as it was freed.)
        delta_gb = report.get("disk_free_delta_gb")
        if off_home_xcode_limit_gb is not None:
            reason = (f"external Xcode cache: removed {applied} of {_plural(total, 'item')}"
                      if total else "no eligible external Xcode caches on a drive below the free-space floor")
            # Candidate sizes are estimates, and the startup df does not measure this disk.
            freed = 0
        elif delta_gb is not None:
            measured = int(float(delta_gb) * (1024 ** 3))
            # The delta is the NET change in free space: the host can spend
            # what the run freed, so it is often negative.  `freed` is summed
            # into RunRecord.bytes_freed and rendered by lanes.format_size, so
            # a negative value reaches the panel as "reclaimed -51.2 MB".
            freed = max(0, measured)
            # The reason still says what was measured.  A negative number
            # printed next to "freed" reads as a bug, so the host-spending
            # case is put in words instead: that is what actually happened.
            reason = (
                f"band={band}: removed {applied} of {_plural(total, 'item')}, "
                f"{lanes.format_size(freed)} freed, "
            )
            if measured < 0:
                reason += f"the host used {lanes.format_size(-measured)} while the run worked"
            else:
                reason += f"{lanes.format_size(measured)} measured"
        else:
            reason = f"band={band}: removed {applied} of {_plural(total, 'item')}, {lanes.format_size(freed)}"
        stuck_lsof, lsof_note = _lsof_report(report)
        self._step_stuck_lsof = stuck_lsof
        self._step_incomplete = bool(report.get("scan_truncated") or report.get("budget_exhausted") or failed
                                     or lsof_note)
        # Most telling first, so the cut keeps what matters: why this run
        # deleted less than it found (lsof), then how many items failed (the
        # only place that count is kept), then what was removed, then the rest.
        clauses = [lsof_note] if lsof_note else []
        if failed:
            clauses.append(f"{failed} could not be removed")
        clauses.append(reason)
        if report.get("scan_truncated"):
            clauses.append("scan incomplete, unscanned remainder unknown")
        if report.get("budget_exhausted"):
            clauses.append(f"{int(report.get('remaining_count') or 0)} discovered candidates left for the next run")
        reason = _cut_reason("; ".join(clauses))
        if failed and not applied:
            return 0, reason, StepStatus.FAILED
        if off_home_xcode_limit_gb is not None and not total and not self._step_incomplete:
            return 0, reason, StepStatus.SKIPPED
        return freed, reason, StepStatus.RAN

    def _cleanmymac_cli(self) -> tuple[int, str, StepStatus]:
        """Never runs anything.  The iOS 27.3 simulator runtime was deleted on December 25, 2026 while this step ran
        CleanMyMac's sweeps, and the owner said never to delete an iOS simulator again (HH-304).  CleanMyMac is
        closed source, so nobody can show what it leaves alone.  The step stays in the catalog so a saved setting
        for it still reads; it only reports why it did nothing.  Mirrors CLEANMYMAC_REFUSAL in scripts/hoghunter-clean."""
        return (
            0,
            "never run: CleanMyMac can delete iOS simulators, and nothing here can check what else it takes",
            StepStatus.SKIPPED,
        )

    def _reclaim_budget(self) -> int:
        try:
            budget = int(float(self.cfg.get("hoghunter_clean_budget_sec", _RECLAIM_BUDGET_SECONDS)))
        except (TypeError, ValueError):
            budget = _RECLAIM_BUDGET_SECONDS
        return max(30, budget)

    def _pm2_logs(self) -> tuple[int, str, StepStatus]:
        cap_mb = int(self.cfg.get("pm2_logs_cap_mb", 50))
        cap = cap_mb * 1024 * 1024
        truncated = 0
        freed = 0
        logs_dir = self.home / ".pm2/logs"
        if logs_dir.is_dir():
            for logf in logs_dir.glob("*.log"):
                try:
                    size = logf.stat().st_size
                    if size > cap:
                        logf.write_text("")
                        truncated += 1
                        freed += size
                except OSError:
                    pass
        pm2_log = self.home / ".pm2/pm2.log"
        try:
            if pm2_log.is_file():
                size = pm2_log.stat().st_size
                if size > cap:
                    pm2_log.write_text("")
                    truncated += 1
                    freed += size
        except OSError:
            pass
        return freed, f"truncated {_plural(truncated, 'log')} in place", StepStatus.RAN

    def _vitest_temp_dbs(self) -> tuple[int, str, StepStatus]:
        try:
            ut = subprocess.check_output(["getconf", "DARWIN_USER_TEMP_DIR"], text=True, timeout=5).strip().rstrip("/")
        except (subprocess.CalledProcessError, FileNotFoundError, subprocess.TimeoutExpired):
            return 0, "temp dir unavailable", StepStatus.SKIPPED
        if not ut:
            return 0, "temp dir unavailable", StepStatus.SKIPPED
        removed = 0
        freed = 0
        for entry in Path(ut).glob("agentic-*"):
            try:
                if time.time() - entry.stat().st_mtime > 360 * 60:
                    if entry.is_dir():
                        size = self._dir_size_before_clear(entry)
                        shutil.rmtree(entry, ignore_errors=True)
                    else:
                        size = entry.stat().st_size
                        entry.unlink(missing_ok=True)
                    removed += 1
                    freed += size
            except OSError:
                pass
        return freed, f"removed {_plural(removed, 'stale temp db')}", StepStatus.RAN

    def _spotlight_journals(self) -> tuple[int, str, StepStatus]:
        """Reset the Spotlight indexing journals.  macOS protects this folder (TCC): a process without Full Disk
        Access is refused when it lists it, even though the folder shows as the user's own.  The folder is
        listed FIRST, so a refusal is reported as a skip before any Spotlight daemon is touched.  The step used
        to run killall and then fail, which restarted Spotlight on every full run for nothing."""
        pipe = self.home / "Library/Metadata/CoreSpotlight/DocumentProcessing/PipelineStorage"
        try:
            if not pipe.is_dir():
                return 0, "PipelineStorage missing", StepStatus.SKIPPED
            list(pipe.iterdir())  # the probe: this is the call macOS refuses without Full Disk Access
        except OSError as exc:
            if exc.errno in _PROTECTED_ERRNOS:
                return 0, _SPOTLIGHT_NEEDS_FDA, StepStatus.SKIPPED
            raise
        try:
            work.run_process(["killall", "knowledgeconstructiond", "corespotlightd", "mds_stores"], capture_output=True)
            freed = 0
            for kind in ("Journals", "HistoricalReports"):
                for found in pipe.rglob(kind):
                    if found.is_dir():
                        freed += self._dir_size_before_clear(found)
                        shutil.rmtree(found, ignore_errors=True)
            for child in sorted(pipe.iterdir()):
                if child.is_dir():
                    (child / "Journals").mkdir(parents=True, exist_ok=True)
            for db in ("StateStore.db", "StateStore.db-wal", "StateStore.db-shm"):
                try:
                    (pipe / db).unlink(missing_ok=True)
                except OSError:
                    pass
        except OSError as exc:
            if exc.errno in _PROTECTED_ERRNOS:
                return 0, _SPOTLIGHT_NEEDS_FDA, StepStatus.SKIPPED
            raise
        return freed, "journals reset", StepStatus.RAN

    def _codex_archived_sessions(self) -> tuple[int, str, StepStatus]:
        path = self.home / ".codex/archived_sessions"
        return self._clear_glob_children(path) if path.is_dir() else (0, "nothing to clear", StepStatus.SKIPPED)

    def _grok_sessions(self, pressure: bool) -> tuple[int, str, StepStatus]:
        root = self.home / ".grok/sessions"
        if not root.is_dir():
            return 0, "no sessions dir", StepStatus.SKIPPED
        days = int(self.cfg.get("grok_session_days_pressure" if pressure else "grok_session_days", 7))
        cutoff = days * 86400
        now = time.time()
        removed = 0
        freed = 0
        for dirpath, _dirnames, filenames in os.walk(root, topdown=False):
            p = Path(dirpath)
            name = p.name
            if not (name.startswith("019") and len(name) >= 20):
                continue
            names = set(filenames)
            if "updates.jsonl" not in names and "chat_history.jsonl" not in names:
                continue
            try:
                newest = max(os.path.getmtime(os.path.join(dirpath, f)) for f in filenames)
            except (OSError, ValueError):
                continue
            if now - newest > cutoff:
                freed += self._dir_size_before_clear(p)
                shutil.rmtree(p, ignore_errors=True)
                removed += 1
        return freed, f"removed {_plural(removed, 'session')}", StepStatus.RAN

    def _antigravity_brain(self) -> tuple[int, str, StepStatus]:
        brain = self.home / ".gemini/antigravity/brain"
        if not brain.is_dir():
            return 0, "no brain dir", StepStatus.SKIPPED
        removed = 0
        freed = 0
        cutoff = time.time() - 7 * 86400
        for child in brain.iterdir():
            if child.is_dir():
                try:
                    if child.stat().st_mtime < cutoff:
                        freed += self._dir_size_before_clear(child)
                        shutil.rmtree(child, ignore_errors=True)
                        removed += 1
                except OSError:
                    pass
        return freed, f"pruned {_plural(removed, 'folder')}", StepStatus.RAN

    def _lane_report(self, write: bool = True) -> lanes.LaneReport:
        """One doctor run per engine run, shared by every lane step.  The doctor takes minutes; never run it twice.
        The last good report is cached on disk, so a timed-out doctor run falls back to recent evidence
        instead of retiring nothing; removal still re-checks every lane live.  Dry runs pass write=False:
        planning may read the cache but never persists state.

        The doctor may take at most _DOCTOR_SHARE of the work budget that remains (HH-285).  A slower one
        is stopped and the cached report stands in, so a host under load, where the doctor is slow, still
        gets its lanes retired instead of spending the whole run waiting for the report."""
        if self._lane_report_cache is None:
            if self._active_record is not None:
                self._active_record.current_target = "lane doctor"
                self._emit_partial(self._active_record, dry_run=not write)
            self._step_cut = "lane doctor still running"
            settings = lanes.lane_settings(self.cfg, self.home)
            cache_file = lanes.doctor_cache_file(data_dir_for(self.cfg, self.home))
            self._lane_report_cache = lanes.load_report(
                settings, self.home, self._doctor_runner, self._clock,
                cache_file=cache_file, cache_write=write,
                max_seconds=_share_of_remaining(_DOCTOR_SHARE),
            )
        report = self._lane_report_cache
        if report.cached or not report.ok:
            # The report a cached fallback or a failure came from, in the step's own words if its time
            # ends next ("doctor report from cache (301s old)").
            self._step_cut = report.reason or "lane doctor unusable"
        return report

    def _note(self, step_id: str, action: str, **fields: Any) -> dict[str, Any]:
        entry = {"step_id": step_id, "action": action, **fields}
        self.plan.append(entry)
        return entry

    @staticmethod
    def _log(data_dir: Optional[Path], entry: dict[str, Any]) -> None:
        if data_dir is not None:
            lanes.append_action_log(data_dir, entry)

    def _checkpoint_dependency(self, freed: int, dry_run: bool) -> None:
        record = self._active_record
        if record is None or dry_run:
            return
        progress = StepResult("pressure_apps_deps", "Clear Idle Lane Build Folders", StepStatus.RAN,
                              reason="in progress", bytes_freed=freed)
        record.steps.append(progress)
        record.bytes_freed = sum(s.bytes_freed for s in record.steps)
        try:
            self._emit_partial(record)
        finally:
            record.steps.pop()

    def _pressure_apps_deps(self, dry_run: bool = False) -> tuple[int, str, StepStatus]:
        """Clear regenerable build folders (node_modules and friends) in idle lanes.  The lane list comes from the
        lane doctor, so nested lanes are visible.  Fleet lanes only (never harness-managed worktrees).  A lane
        need not be merged, but it must be idle for 24 hours, have no process in it, no keep marker, and a clean
        tracked tree.  Only the folders in lanes.REGENERABLE_NAMES are ever deleted, and a folder holding a
        nested git repository, or a DerivedData folder holding anything Xcode did not make, is kept.  A lane idle
        for retire_inactive_days also loses its Xcode build output, whatever the folder is called and even when
        the lane has unsaved edits (lanes.deletable_xcode_target, HH-286)."""
        step = "pressure_apps_deps"
        keep_re = keep_regex(self.cfg)
        report = self._lane_report(write=not dry_run)
        if not report.ok:
            return 0, f"lane doctor unusable: {report.reason}; nothing removed", StepStatus.SKIPPED
        ctx = lanes.LaneContext(self.home, keep_re, lanes.lane_settings(self.cfg, self.home), self._runner, self._clock)
        passing, refused = lanes.dependency_candidates(report, ctx)
        data_dir = data_dir_for(self.cfg, self.home)
        freed = 0
        planned_bytes = 0
        folders = 0
        touched = 0
        failures = 0
        checked = 0

        def progress() -> str:
            # Where the step is, for its record if its share of the time ends first.
            return (f"checked {checked} of {_plural(len(passing), 'lane')}, "
                    f"cleared {_plural(folders, 'folder')} in {_plural(touched, 'lane')}")

        self._step_cut = progress()
        for path, co in passing:
            work.check()
            if self._active_record is not None:
                self._active_record.current_target = path
                self._checkpoint_dependency(freed, dry_run)
            choice, why = lanes.evaluate_dependency_lane(path, co, ctx)
            checked += 1
            self._step_cut = progress()
            if choice is None:
                if why:  # an empty reason means the lane has nothing to clean, which is not a refusal
                    refused.append({"path": path, "reason": why})
                continue
            did_any = False
            for target in choice.targets:
                work.check()
                if self._active_record is not None:
                    self._active_record.current_target = os.path.join(path, target["path"])
                    self._checkpoint_dependency(freed, dry_run)
                # Re-checked right before the delete: still a plain folder in the lane, no nested git repository.
                if target.get("xcode"):
                    full, why = lanes.deletable_xcode_target(path, target["path"], ctx)
                else:
                    full, why = lanes.deletable_target(path, target["path"])
                if not full:
                    refused.append({"path": os.path.join(path, target["path"]), "reason": why})
                    continue
                size = lanes.dir_size_bytes(full, self._runner)
                if size is None:
                    refused.append({"path": full, "reason": "size could not be measured within the probe budget"})
                    continue
                command = f"bounded dependency cleanup {full}"
                if dry_run:
                    planned_bytes += size
                    folders += 1
                    did_any = True
                    self._note(step, "would-remove-folder", path=full, lane=path, size_bytes=size, command=command)
                    continue
                try:
                    base_freed = freed
                    self._step_freed = freed
                    def removed_bytes(count):
                        self._step_freed = base_freed + count
                    lanes.remove_dependency_tree(full, on_bytes=removed_bytes)
                except OSError as exc:
                    failures += 1
                    self._log(
                        data_dir,
                        self._note(
                            step, "failed", path=full, lane=path, size_bytes=size, command=command, error=type(exc).__name__
                        ),
                    )
                    freed = self._step_freed
                    self._checkpoint_dependency(freed, dry_run)
                    continue
                freed = self._step_freed
                folders += 1
                did_any = True
                self._log(
                    data_dir, self._note(step, "removed-folder", path=full, lane=path, size_bytes=freed-base_freed, command=command)
                )
                self._checkpoint_dependency(freed, dry_run)
            touched += 1 if did_any else 0
            self._step_cut = progress()
        if dry_run:
            for item in refused:
                self._note(step, "refused", **item)
        # A step that worked from the cached report says so: on a host too loaded for the doctor to
        # finish, this is where a reader sees that the lanes were judged on evidence up to a day old.
        cache_note = f"; {report.reason}" if report.cached else ""
        if failures:
            return freed, f"cleared {_plural(folders, 'folder')}; {_plural(failures, 'folder')} could not be fully removed{cache_note}", StepStatus.FAILED
        if not folders:
            return 0, f"no idle lanes with regenerable folders ({_plural(len(refused), 'lane')} refused){cache_note}", StepStatus.SKIPPED
        if dry_run:
            return 0, f"would clear {_plural(folders, 'folder')} in {_plural(touched, 'lane')}, {lanes.format_size(planned_bytes)}{cache_note}", StepStatus.RAN
        return freed, f"cleared {_plural(folders, 'folder')} in {_plural(touched, 'lane')}, {lanes.format_size(freed)}{cache_note}", StepStatus.RAN

    def _coolify_remote(self) -> tuple[int, str, StepStatus]:
        host_value = self.cfg.get("coolify_ssh_host")
        if not isinstance(host_value, str) or not host_value.strip():
            return 0, "No remote servers are set up", StepStatus.SKIPPED
        host = host_value.strip()
        if host.startswith("-") or any(c.isspace() for c in host):
            return 0, "invalid remote server host", StepStatus.FAILED
        try:
            response = work.run_process(
                ["ssh", "-o", "ConnectTimeout=5", "-o", "BatchMode=yes", host,
                 "sudo", "-n", "/usr/local/sbin/hoghunter-maintain", "scheduled"],
                capture_output=True, timeout=110,
            )
        except subprocess.TimeoutExpired:
            return 0, "remote maintenance timed out; outcome unconfirmed", StepStatus.FAILED
        try:
            raw = response.stdout.decode("utf-8") if isinstance(response.stdout, bytes) else response.stdout
            if not raw or (isinstance(raw, str) and not raw.strip()):
                if response.returncode == 255:
                    return 0, "remote SSH connection or authentication failed; maintenance outcome unconfirmed", StepStatus.FAILED
                if response.returncode != 0:
                    return 0, "remote maintenance returned no result; verify installation and sudo access", StepStatus.FAILED
            result = parse_server_maintenance_result(raw)
        except (ValueError, TypeError, UnicodeError):
            return 0, "remote maintenance returned an invalid result", StepStatus.FAILED
        freed = result["reclaimed_bytes"]
        self._step_freed = freed
        status = result["status"]
        if response.returncode != 0 or status in ("failed", "partial", "cancelled"):
            return freed, f"remote maintenance {status}; inspect server result", StepStatus.FAILED
        if status == "skipped":
            return 0, "remote maintenance skipped; no eligible work or shared lock held", StepStatus.SKIPPED
        return freed, "remote maintenance completed; disk delta reported separately on server", StepStatus.RAN

    def _janitor_worktree_retire(self, dry_run: bool) -> tuple[int, str, StepStatus]:
        step = "janitor_worktree_retire"
        plan = self._planned_retire_plan
        if plan is None:
            plan = plan_retire_worktrees(
                self.cfg, self.home, self._runner,
                report=lambda: self._lane_report(write=not dry_run),
                clock=self._clock, dry_run=dry_run,
            )
        if not plan.ok:
            self._step_cut = plan.reason or "lane doctor unusable"
        total = len(plan.choices)
        if plan.ok:
            self._step_cut = f"0 of {_plural(total, 'lane')} retired"

        def progress(_entry: dict[str, Any], retired: int, freed: int) -> None:
            # Heard as each lane is dealt with, so a run the budget stops midway keeps the lanes it had
            # already retired, in its bytes and in its record.
            self._step_freed = freed
            self._step_cut = f"{retired} of {_plural(total, 'lane')} retired"

        outcome = retire_worktrees(
            self.cfg,
            self.home,
            self._runner,
            dry_run=dry_run,
            plan=plan,
            clock=self._clock,
            data_dir=data_dir_for(self.cfg, self.home),
            on_action=progress,
        )
        for action in outcome.actions:
            self._note(step, action.pop("action", "action"), **action)
        if dry_run:
            for item in plan.refused:
                self._note(step, "refused", **item)
        if not plan.ok:
            return 0, outcome.detail, StepStatus.SKIPPED
        self._step_incomplete = self._step_incomplete or outcome.incomplete
        detail = outcome.detail
        report = self._lane_report_cache
        if report is not None and report.cached:
            # The lanes were judged on the cached report (a host too loaded for the doctor to finish);
            # the removals themselves were each re-checked live.
            detail = f"{detail}; {report.reason}"
        return outcome.bytes_freed, detail, StepStatus.RAN if outcome.actions else StepStatus.SKIPPED

    def _janitor_cache_reclaim(self, sample: dict[str, Any], mode: str, dry_run: bool) -> tuple[int, str, StepStatus]:
        # The load guard that used to open this method is gone on purpose.  It
        # skipped the disk reclaim whenever the host was loaded, which is
        # precisely when the disk needs clearing, so the step never ran on a
        # host that needed it.  `mode` is still accepted because the dispatcher
        # passes it, but it no longer decides whether this step happens.
        #
        # The cheap band is the safe tier, and the reclaim engine bounds itself
        # with a time budget and a hard stop, so running it on a loaded host is
        # bounded work, not an outage.
        if not sample.get("disk_sample_ok", True):
            # A df that failed leaves disk_free_gb at zero, and zero free is
            # below every threshold, so this would run a full cheap-band
            # reclaim -- deleting app caches and agent state -- on a disk that
            # is actually healthy.  Skip rather than act on a number nobody
            # measured.
            return 0, "disk sample unavailable; skipping cache reclaim", StepStatus.SKIPPED
        free_gib = float(sample.get("disk_free_gb", 999))
        janitor_cfg = self.cfg.get("janitor", {})
        low = float(janitor_cfg.get("low_free_gib", 80))
        if free_gib >= low:
            if dry_run:
                return 0, "would check the external Xcode volume", StepStatus.SKIPPED
            return self._hoghunter_reclaim("cheap", off_home_xcode_limit_gb=low)
        if dry_run:
            return 0, "would reclaim caches", StepStatus.SKIPPED
        # The band follows the configured floors: at or below the pressure
        # floor the disk is under pressure, so the reclaim takes the full
        # band.  The semi-safe and expensive tiers still sit behind the
        # engine's own calm-band gate and each rule's free-space line, and
        # the work stays budget-bounded whatever the band.
        _crit_gb, pressure_floor = disk_free_floors(self.cfg)
        band = "full" if free_gib <= pressure_floor else "cheap"
        return self._hoghunter_reclaim(band)

    def _install_running(self, pattern: str) -> bool:
        """True when a matching process runs OR the check itself failed.  A pgrep that errors says nothing
        about what is running, so it counts as busy and the caller skips the step."""
        busy, reason = lanes.process_state(self._runner, pattern)
        self._busy_reason = reason
        return busy

    def _pgrep_f(self, path: str) -> bool:
        """True when a process's command line names this path, matched literally, or when the check failed."""
        busy, reason = lanes.path_process_state(self._runner, path)
        self._busy_reason = reason
        return busy

    def _skip_busy(self, base: str) -> str:
        if "treated as busy" in self._busy_reason:
            return f"skipped: {self._busy_reason}"
        return base
