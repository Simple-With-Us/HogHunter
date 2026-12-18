#!/usr/bin/env python3
"""Linux-runnable tests for Robotic Vacuum scheduler, alerts, and janitor helpers.

The lane doctor tests live in test-vacuum-lanes.py; load_tests at the bottom pulls them in, so the one CI
command (python3 scripts/test-robotic-vacuum.py) runs both files."""
from __future__ import annotations

import argparse
import atexit
import contextlib
import errno
import io
import json
import os
import re
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / "scripts"))

# Hermetic process, the same block as scripts/test-vacuum-lanes.py (either file can be the one that is run):
# HOME is an empty folder, git has a fixed identity and no global config, and no real banner can be posted.
# CI's Ubuntu runner has no git identity and no ~/.gitconfig, so nothing here may lean on the machine.
NO_NOTIFY = "HOGHUNTER_NO_NOTIFY"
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


def isolate_process_environment() -> str:
    home = tempfile.mkdtemp(prefix="hhtest-home-")
    atexit.register(shutil.rmtree, home, True)
    for name in AMBIENT_ENV:
        os.environ.pop(name, None)
    os.environ.update(
        GIT_CONFIG_GLOBAL=os.devnull,
        GIT_CONFIG_NOSYSTEM="1",
        GIT_AUTHOR_NAME="Vacuum Test",
        GIT_AUTHOR_EMAIL="vacuum-test@example.invalid",
        GIT_COMMITTER_NAME="Vacuum Test",
        GIT_COMMITTER_EMAIL="vacuum-test@example.invalid",
        GIT_TERMINAL_PROMPT="0",
        HOME=home,
    )
    os.environ[NO_NOTIFY] = "1"
    return home


FAKE_HOME = isolate_process_environment()

from vacuum import alerts  # noqa: E402
from vacuum.alerts import evaluate_alerts  # noqa: E402
from vacuum.config import DEFAULT_HISTORY_MAX_RUNS, load_config, step_enabled, steps_for_trigger  # noqa: E402
from vacuum import janitor  # noqa: E402
from vacuum.models import RunOutcome, RunRecord, StepResult, StepStatus, TriggerKind, run_outcome  # noqa: E402
from vacuum.pressure import evaluate_hits, janitor_pressure_mode, sample_mac  # noqa: E402
from vacuum.scheduler import build_status, should_run  # noqa: E402
from vacuum.store import VacuumStore  # noqa: E402
from vacuum import budget as _vacuum_budget  # noqa: E402

# The lane check asks ps once per process whether the host already has stuck lsof
# processes (HH-258).  This pins that probe's answer to "none", so its ps never runs
# here and stuck lsof on the host cannot change what the probe says; the probe's own
# tests replace this answer.  It pins only the probe, not any lsof a test starts.
_vacuum_budget._stuck_on_host["lsof"] = 0


def install_notify_leak_guard() -> None:
    """Make notify_macos raise unless a test patches it.  The environment switch already stops a real banner;
    this makes the call itself a failure, so a test that reaches a notification by accident cannot pass."""
    real = getattr(alerts.notify_macos, "real", alerts.notify_macos)

    def guard(title, body):
        raise AssertionError(f"notify_macos({title!r}, ...) was called by a test that did not expect a notification")

    guard.real = real  # type: ignore[attr-defined]
    alerts.notify_macos = guard


def real_notify_macos():
    """The real function, for the tests of notify_macos itself."""
    return getattr(alerts.notify_macos, "real", alerts.notify_macos)


install_notify_leak_guard()


class TestPressure(unittest.TestCase):
    def test_sample_non_mac(self):
        s = sample_mac()
        self.assertIn("disk_free_gb", s)

    def test_disk_hit(self):
        s = {"disk_free_gb": 10, "swap_used_pct": 0, "swap_used_gb": 0, "load1": 0}
        hits = evaluate_hits(s, None, {"disk_free_crit_gb": 15, "disk_free_warn_gb": 25})
        self.assertTrue(any(h["metric"] == "disk_free_gb" for h in hits))

    def test_a_df_that_did_not_answer_is_not_a_full_disk(self):
        """A df that fails leaves disk_free_gb at zero, and zero free reads as
        a critical shortage that would put the tick into pressure cleanup."""
        s = {"disk_sample_ok": False, "disk_free_gb": 0, "swap_used_pct": 0,
             "swap_used_gb": 0, "load1": 0}
        hits = evaluate_hits(s, None, {"disk_free_crit_gb": 15, "disk_free_warn_gb": 25})
        self.assertFalse([h for h in hits if h["metric"].startswith("disk")], hits)

    def test_janitor_modes(self):
        self.assertEqual(janitor_pressure_mode({"load1": 300, "swap_used_pct": 50}, {}), "hard")
        self.assertEqual(janitor_pressure_mode({"load1": 160, "swap_used_pct": 50}, {}), "lean")
        self.assertEqual(janitor_pressure_mode({"load1": 10, "swap_used_pct": 10}, {}), "normal")


class TestScheduler(unittest.TestCase):
    def test_should_run(self):
        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            data = home / "Library/Application Support/HogHunter/RoboticVacuum"
            data.mkdir(parents=True)
            cfg = load_config(home=home)
            cfg["data_dir"] = str(data)
            store = VacuumStore(cfg, home=home)
            self.assertTrue(should_run(store, cfg, "watch", now=1000))
            store.touch_scheduler("last_watch", 100)
            self.assertTrue(should_run(store, cfg, "watch", now=1000))


class TestAlerts(unittest.TestCase):
    def test_overdue_alert(self):
        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            data = home / "rv"
            data.mkdir(parents=True)
            cfg = load_config(home=home)
            cfg["data_dir"] = str(data)
            cfg["intervals_seconds"] = {"watch": 300, "janitor": 1800, "full": 14400}
            store = VacuumStore(cfg, home=home)
            old = RunRecord("x", TriggerKind.WATCH, started_at=time.time() - 99999, ended_at=time.time() - 99999)
            store.append_run(old)
            with patch("vacuum.alerts.launchd_loaded", return_value=True):  # the host's launchd is not under test
                decisions = evaluate_alerts(store, cfg, now=time.time())
            kinds = [d.kind for d in decisions if d.should_notify]
            self.assertIn("overdue_watch", kinds)


class _TempHomeCase(unittest.TestCase):
    """A store in a throwaway home, with `cfg` and `store` ready."""

    def setUp(self) -> None:
        self.home = Path(tempfile.mkdtemp(prefix="hhalerts-"))
        self.addCleanup(shutil.rmtree, str(self.home), True)
        data = self.home / "rv"
        data.mkdir()
        self.cfg = load_config(home=self.home)
        self.cfg["data_dir"] = str(data)
        self.store = VacuumStore(self.cfg, home=self.home)

    def add_plist(self, home: Path | None = None) -> Path:
        path = alerts.plist_path(home or self.home)
        path.parent.mkdir(parents=True)
        path.write_text("<plist/>\n", encoding="utf-8")
        return path

    def add_real_tick(self, now: float) -> None:
        self.store.append_run(RunRecord("tick", TriggerKind.WATCH, started_at=now - 10, ended_at=now - 5))


NOW = 1_800_000_000.0


class TestLaunchdAlertOnlyAfterInstall(_TempHomeCase):
    """The not-loaded alert is for a Vacuum that was installed and then unloaded.  One that was never installed
    has nothing to be unloaded, and nagging about it is what posted a real banner at 1:30 am."""

    def decisions(self, loaded: bool = False, **kwargs):
        """Evaluate as a Mac would, with launchctl scripted.  Returns (notifying kinds, launchd probe)."""
        with patch.object(alerts.sys, "platform", "darwin"), patch(
            "vacuum.alerts.launchd_loaded", return_value=loaded
        ) as probe:
            found = evaluate_alerts(self.store, self.cfg, now=NOW, **kwargs)
        return [d.kind for d in found if d.should_notify], probe

    def test_never_installed_does_not_alert(self) -> None:
        kinds, probe = self.decisions()
        self.assertNotIn("launchd_missing", kinds)
        probe.assert_not_called()  # no launchctl process for a Vacuum nobody installed
        self.assertFalse(self.store.load_alert_state()["launchd_missing"]["active"])

    def test_plist_present_but_not_loaded_alerts(self) -> None:
        self.add_plist()
        kinds, _probe = self.decisions()
        self.assertIn("launchd_missing", kinds)

    def test_a_real_tick_in_history_and_not_loaded_alerts(self) -> None:
        self.add_real_tick(NOW)
        kinds, _probe = self.decisions()
        self.assertIn("launchd_missing", kinds)

    def test_config_flag_true_alerts_even_when_never_installed(self) -> None:
        self.cfg["alerts"] = {"alert_when_not_installed": True}
        kinds, _probe = self.decisions()
        self.assertIn("launchd_missing", kinds)

    def test_config_flag_defaults_to_off_and_only_true_turns_it_on(self) -> None:
        for block in (None, {}, {"alert_when_not_installed": False}, {"alert_when_not_installed": "true"}, "yes"):
            if block is None:
                self.cfg.pop("alerts", None)
            else:
                self.cfg["alerts"] = block
            kinds, _probe = self.decisions()
            self.assertNotIn("launchd_missing", kinds, block)

    def test_a_dry_run_record_does_not_count_as_installed(self) -> None:
        self.store.history_path.write_text('[{"run_id": "x", "trigger": "watch", "dry_run": true}]', encoding="utf-8")
        kinds, _probe = self.decisions()
        self.assertNotIn("launchd_missing", kinds)

    def test_the_home_can_be_injected(self) -> None:
        elsewhere = Path(tempfile.mkdtemp(prefix="hhelsewhere-"))
        self.addCleanup(shutil.rmtree, str(elsewhere), True)
        self.add_plist(elsewhere)
        kinds, _probe = self.decisions()
        self.assertNotIn("launchd_missing", kinds)  # the store's own home has no plist
        kinds, _probe = self.decisions(home=elsewhere)
        self.assertIn("launchd_missing", kinds)

    def test_installed_and_loaded_is_quiet_and_recovery_still_reports(self) -> None:
        self.add_plist()
        kinds, _probe = self.decisions(loaded=True)
        self.assertNotIn("launchd_missing", kinds)
        kinds, _probe = self.decisions(loaded=False)
        self.assertIn("launchd_missing", kinds)
        with patch.object(alerts.sys, "platform", "darwin"), patch("vacuum.alerts.launchd_loaded", return_value=True):
            found = evaluate_alerts(self.store, self.cfg, now=NOW + 60)
        self.assertEqual([(d.kind, d.recovered) for d in found if d.should_notify], [("launchd_missing", True)])

    def test_an_alert_already_sent_is_not_repeated_within_the_hour(self) -> None:
        self.add_plist()
        self.assertIn("launchd_missing", self.decisions()[0])
        self.assertNotIn("launchd_missing", self.decisions()[0])

    def test_a_stale_active_flag_clears_silently_when_nothing_is_installed(self) -> None:
        """An earlier alert (the leaked one) left the flag set.  With nothing installed there is nothing to
        recover, so there must be no 'loaded again' banner either."""
        self.store.save_alert_state({"launchd_missing": {"active": True, "last_sent": NOW - 7200}})
        found_kinds, _probe = self.decisions()
        self.assertEqual(found_kinds, [])
        self.assertFalse(self.store.load_alert_state()["launchd_missing"]["active"])

    def test_non_mac_hosts_never_raise_the_alert(self) -> None:
        self.add_plist()
        with patch.object(alerts.sys, "platform", "linux"):
            found = evaluate_alerts(self.store, self.cfg, now=NOW)
        self.assertNotIn("launchd_missing", [d.kind for d in found if d.should_notify])


class TestReclaimStalledAlerts(_TempHomeCase):
    """HH-258.  2026-12-03 the Mac sat at 99% full, reclaim did nothing for 14
    hours, and nobody was told: a peer held the lock for hours, the tick wedged
    for 13, and no run failed, so no banner had anything to say."""

    HOUR = 3600.0

    def notified(self, now: float = NOW):
        with patch("vacuum.alerts.launchd_loaded", return_value=True):
            found = evaluate_alerts(self.store, self.cfg, now=now)
        return {d.kind: d for d in found if d.should_notify}

    def add_run(self, trigger: str, ended: float, *steps: StepResult) -> None:
        record = RunRecord(f"r{len(self.store.load_history())}", TriggerKind(trigger), started_at=ended - 30)
        record.steps += list(steps)
        record.finish()
        record.ended_at = ended
        self.store.append_run(record)

    def cleaned(self, ended: float, **step_fields) -> None:
        self.add_run("full", ended, StepResult("resource_sample", "Check", StepStatus.RAN),
                     StepResult("hoghunter_reclaim", "Reclaim", StepStatus.RAN, **step_fields))

    def checked(self, ended: float) -> None:
        self.add_run("watch", ended, StepResult("resource_sample", "Check", StepStatus.RAN))

    def lock_skipped(self, ended: float) -> None:
        self.add_run("full", ended, StepResult("housekeeper_lock", "Lock", StepStatus.SKIPPED, reason="held"))

    def free(self, gb) -> None:
        self.store.merge_scheduler_state({"prev_disk_free_gb": gb})

    def test_low_disk_and_no_cleaning_run_for_six_hours_alerts(self) -> None:
        self.free(6.7)
        self.cleaned(NOW - 7 * self.HOUR)
        for hours_ago in (5, 3, 1):          # the quiet watch and a peer's lock do not count
            self.checked(NOW - hours_ago * self.HOUR)
            self.lock_skipped(NOW - hours_ago * self.HOUR + 60)
        alert = self.notified().get("reclaim_stalled")
        self.assertIsNotNone(alert)
        self.assertIn("7 GB free", alert.message)
        self.assertIn("in 7 hours", alert.message)
        self.assertIn("\u00a0 ", alert.message, "sentences are set apart with a no-break space")

    def test_a_cleaning_run_inside_the_window_keeps_it_quiet(self) -> None:
        self.free(6.7)
        self.cleaned(NOW - 5 * self.HOUR)
        self.checked(NOW - 60)
        self.assertNotIn("reclaim_stalled", self.notified())

    def test_a_disk_above_the_pressure_line_or_unknown_keeps_it_quiet(self) -> None:
        self.cleaned(NOW - 30 * self.HOUR)
        self.assertNotIn("reclaim_stalled", self.notified(), "no disk reading is not a full disk")
        for value in ("unknown", None, float("nan")):
            self.free(value)
            self.assertNotIn("reclaim_stalled", self.notified(), value)
        self.free(80.1)                       # the shipped pressure line is 80 GB
        self.assertNotIn("reclaim_stalled", self.notified())
        self.free(80.0)
        self.assertIn("reclaim_stalled", self.notified(NOW + 2 * self.HOUR))

    def test_a_malformed_pressure_line_falls_back_to_the_default_line(self) -> None:
        """Kody, PR 441: a floor in the config that is not a number must not
        raise out of evaluate_alerts, which would silence every alert at once.  The
        stall is judged against the built-in default line instead."""
        self.free(6.7)
        self.cleaned(NOW - 7 * self.HOUR)
        junk = ({"pressure_free_gib": "lots"}, {"pressure_free_gib": None}, ["not", "a", "block"])
        for i, janitor_block in enumerate(junk):
            self.cfg["janitor"] = janitor_block
            # Two hours apart, past the alert's hourly rate limit.
            self.assertIn("reclaim_stalled", self.notified(NOW + i * 2 * self.HOUR), janitor_block)

    def test_a_history_with_no_cleaning_run_counts_from_its_oldest_record(self) -> None:
        self.free(20.0)
        self.assertNotIn("reclaim_stalled", self.notified(), "an empty history has not run yet")
        self.checked(NOW - 2 * self.HOUR)
        self.assertNotIn("reclaim_stalled", self.notified())
        self.checked(NOW - 1 * self.HOUR)
        self.assertNotIn("reclaim_stalled", self.notified(NOW + 3 * self.HOUR))
        self.assertIn("reclaim_stalled", self.notified(NOW + 5 * self.HOUR))

    def test_it_repeats_hourly_at_most_and_says_when_cleaning_resumes(self) -> None:
        self.free(6.7)
        self.cleaned(NOW - 7 * self.HOUR)
        self.assertIn("reclaim_stalled", self.notified())
        self.assertNotIn("reclaim_stalled", self.notified(NOW + 600))
        self.assertIn("reclaim_stalled", self.notified(NOW + 3700))
        self.cleaned(NOW + 3800)
        recovered = self.notified(NOW + 3900).get("reclaim_stalled")
        self.assertTrue(recovered is not None and recovered.recovered)

    def test_the_window_can_be_set_in_the_config(self) -> None:
        self.free(6.7)
        self.cleaned(NOW - 3 * self.HOUR)
        self.cfg["alerts"] = {"reclaim_stalled_hours": 2}
        self.assertIn("reclaim_stalled", self.notified())
        for junk in ("soon", 0, -1):
            self.store.save_alert_state({})
            self.cfg["alerts"] = {"reclaim_stalled_hours": junk}
            self.assertNotIn("reclaim_stalled", self.notified(), junk)

    def test_the_last_report_of_a_stuck_lsof_alerts_until_one_says_it_works(self) -> None:
        """A run whose cleaner could not check open files still finishes and
        fails nothing, so only this alert says why the disk is not getting
        cleaned."""
        self.cleaned(NOW - 600, stuck_lsof=3)
        self.checked(NOW - 300)               # a step with no verdict does not clear it
        alert = self.notified().get("lsof_stuck")
        self.assertIsNotNone(alert)
        self.assertIn("(3 stuck)", alert.message)
        self.assertNotIn("lsof_stuck", self.notified(NOW + 600))
        self.cleaned(NOW + 700)               # an older-style report says nothing either way
        self.assertNotIn("lsof_stuck", self.notified(NOW + 800))
        self.cleaned(NOW + 900, stuck_lsof=0)
        recovered = self.notified(NOW + 1000).get("lsof_stuck")
        self.assertTrue(recovered is not None and recovered.recovered)

    def test_a_run_that_never_asked_lsof_neither_clears_nor_re_raises_it(self) -> None:
        """A cleaner run whose candidates needed no open-file check never asks
        lsof, so its lsof_wedged False is no verdict.  Recorded as 0 it would
        post "can check open files again" while lsof is still stuck, and the
        next run that asks would alert afresh: a banner that flips each run."""
        from vacuum.engine import _lsof_report
        self.cleaned(NOW - 600, stuck_lsof=_lsof_report({"lsof_wedged": True, "stuck_lsof": 3})[0])
        self.assertIn("lsof_stuck", self.notified())
        not_asked, note = _lsof_report({"lsof_wedged": False, "stuck_lsof": 0, "lsof_probed": False})
        self.assertEqual((not_asked, note), (None, ""))
        self.cleaned(NOW + 300, stuck_lsof=not_asked)
        self.assertNotIn("lsof_stuck", self.notified(NOW + 400), "no recovery, and no fresh alert")
        self.assertEqual(alerts.last_stuck_lsof(self.store.load_history()), 3, "the last verdict still stands")
        self.assertFalse(self.notified(NOW + 3700)["lsof_stuck"].recovered, "it repeats as still stuck")
        asked, _ = _lsof_report({"lsof_wedged": False, "stuck_lsof": 0, "lsof_probed": True})
        self.cleaned(NOW + 3800, stuck_lsof=asked)
        self.assertTrue(self.notified(NOW + 3900)["lsof_stuck"].recovered)

    def test_an_empty_store_raises_neither_new_alert(self) -> None:
        self.assertEqual(self.notified(), {})

    def janitor(self, ended: float, reclaim: StepStatus, reason: str = "", **fields) -> None:
        """A janitor run the way the engine records one: its log and test
        database steps report ran in every run, even when they do nothing."""
        self.add_run("janitor", ended, StepResult("resource_sample", "Check", StepStatus.RAN),
                     StepResult("pm2_logs", "Logs", StepStatus.RAN, reason="truncated 0 logs in place"),
                     StepResult("vitest_temp_dbs", "Test databases", StepStatus.RAN,
                                reason="removed 0 stale temp dbs"),
                     StepResult("janitor_cache_reclaim", "Reclaim", reclaim, reason=reason, **fields))

    def eight_hours_of_janitor_runs(self, reclaim: StepStatus, reason: str = "") -> None:
        for half_hours in range(16, 0, -1):
            self.janitor(NOW - half_hours * 1800, reclaim, reason)
            self.checked(NOW - half_hours * 1800 + 300)

    def test_a_reclaim_that_fails_every_run_is_a_stall(self) -> None:
        """The log and test database steps ran in every janitor run, so a run
        whose reclaim failed every time used to count as cleaning, and the
        alert never spoke while the disk sat at 6.7 GB for eight hours."""
        self.free(6.7)
        self.eight_hours_of_janitor_runs(StepStatus.FAILED, "stopped: hoghunter-clean overran its 600s budget")
        alert = self.notified().get("reclaim_stalled")
        self.assertIsNotNone(alert)
        self.assertIn("in 8 hours", alert.message)

    def test_a_reclaim_that_is_skipped_every_run_is_a_stall(self) -> None:
        """No step fails here at all, so no other alert speaks either."""
        self.free(6.7)
        self.eight_hours_of_janitor_runs(StepStatus.SKIPPED, "hoghunter-clean not found")
        self.assertIn("reclaim_stalled", self.notified())

    def test_a_pressure_run_whose_reclaim_fails_every_time_is_a_stall(self) -> None:
        """The half-hourly pressure clean has its own always-ran step: the
        Grok session prune reports ran with nothing removed.  Beside a failed
        reclaim and a lane step that found nothing, that run cleaned nothing."""
        self.free(6.7)
        for half_hours in range(16, 0, -1):
            self.add_run("pressure", NOW - half_hours * 1800,
                         StepResult("resource_sample", "Check", StepStatus.RAN),
                         StepResult("hoghunter_reclaim", "Reclaim", StepStatus.FAILED, reason="reclaim exited 1"),
                         StepResult("grok_sessions", "Grok sessions", StepStatus.RAN, reason="removed 0 sessions"),
                         StepResult("pressure_apps_deps", "Lane build folders", StepStatus.SKIPPED,
                                    reason="no idle lanes with regenerable folders (0 lanes refused)"))
        self.assertIn("reclaim_stalled", self.notified())

    def test_a_run_whose_reclaim_failed_is_not_a_recovery(self) -> None:
        self.free(6.7)
        self.cleaned(NOW - 7 * self.HOUR)
        self.assertIn("reclaim_stalled", self.notified())
        self.janitor(NOW + 300, StepStatus.FAILED, "reclaim exited 1")
        self.assertNotIn("reclaim_stalled", self.notified(NOW + 600), "no 'Cleaning runs are finishing again'")
        self.assertTrue(self.store.load_alert_state()["reclaim_stalled"]["active"])

    def test_a_reclaim_that_ran_and_removed_nothing_is_still_cleaning(self) -> None:
        """A healthy disk under the line whose reclaim runs and finds nothing
        to remove is being cleaned: the alert goes by status, not bytes."""
        self.free(70.0)
        self.eight_hours_of_janitor_runs(StepStatus.RAN, "band=cheap: removed 0 of 0 items, 0 B freed, 0 B measured")
        self.assertNotIn("reclaim_stalled", self.notified())

    def test_any_step_that_freed_bytes_counts_as_cleaning(self) -> None:
        self.free(6.7)
        self.checked(NOW - 7 * self.HOUR)
        self.add_run("full", NOW - 600, StepResult("resource_sample", "Check", StepStatus.RAN),
                     StepResult("hoghunter_reclaim", "Reclaim", StepStatus.FAILED, reason="reclaim exited 1"),
                     StepResult("brew_cleanup", "Homebrew", StepStatus.RAN, bytes_freed=1_000_000))
        self.assertNotIn("reclaim_stalled", self.notified())

    def test_a_run_in_which_no_lsof_answered_neither_clears_nor_re_raises_it(self) -> None:
        """A run whose every lsof timed out and was reaped asked lsof and
        learned nothing.  Recorded as 0 it posted "can check open files again"
        between two runs that found lsof stuck, a banner that flipped each run."""
        from vacuum.engine import _lsof_report
        wedged = _lsof_report({"lsof_wedged": True, "stuck_lsof": 1, "lsof_probed": True,
                               "lsof_answered": False})[0]
        reaped = _lsof_report({"lsof_wedged": False, "stuck_lsof": 0, "lsof_probed": True,
                               "lsof_answered": False})
        self.assertEqual(reaped, (None, ""))
        self.cleaned(NOW - 600, stuck_lsof=wedged)
        self.assertIn("lsof_stuck", self.notified())
        for step in range(1, 5):
            when = NOW + step * 1800
            self.cleaned(when - 60, stuck_lsof=reaped[0] if step % 2 else wedged)
            decision = self.notified(when).get("lsof_stuck")
            self.assertFalse(decision is not None and decision.recovered, step)
        self.assertEqual(alerts.last_stuck_lsof(self.store.load_history()), 1)
        answered = _lsof_report({"lsof_wedged": False, "stuck_lsof": 0, "lsof_probed": True,
                                 "lsof_answered": True})
        self.assertEqual(answered, (0, ""))
        self.cleaned(NOW + 9000, stuck_lsof=answered[0])
        self.assertTrue(self.notified(NOW + 9100)["lsof_stuck"].recovered)


class TestNotifySuppression(unittest.TestCase):
    """HOGHUNTER_NO_NOTIFY.  The real function runs here on a pretend Mac; osascript is a patched
    subprocess.run, so nothing can reach the screen."""

    def post(self, value: str | None) -> Mock:
        with patch.dict(os.environ):
            if value is None:
                os.environ.pop(alerts.NO_NOTIFY_ENV, None)
            else:
                os.environ[alerts.NO_NOTIFY_ENV] = value
            with patch.object(alerts.sys, "platform", "darwin"), \
                 patch.object(alerts, "hog_hunter_running", return_value=False), \
                 patch("vacuum.alerts.subprocess.run") as run:
                real_notify_macos()("Hog Hunter", 'Say "hi"')
        return run

    def test_truthy_values_stop_osascript(self) -> None:
        for value in ("1", "true", "TRUE", "yes", "on", " 1 ", "anything"):
            self.post(value).assert_not_called()

    def test_unset_empty_and_falsy_values_still_post(self) -> None:
        """The control: without it the tests above would also pass if the guard blocked everything."""
        for value in (None, "", "0", "false", "False", "no", "off"):
            run = self.post(value)
            self.assertEqual(run.call_count, 1, value)
            argv = run.call_args[0][0]
            self.assertEqual(argv[:2], ["osascript", "-e"], value)
            self.assertIn('display notification "Say \\"hi\\""', argv[2], value)

    def test_the_suite_runs_with_the_switch_on_and_the_guard_in_place(self) -> None:
        self.assertTrue(alerts.notifications_suppressed())
        with self.assertRaises(AssertionError):
            alerts.notify_macos("Hog Hunter", "not expected")


class TestNotifyNeverLaunchesTheApp(unittest.TestCase):
    """A banner must never open the app on the owner's screen.

    `tell application "Hog Hunter" to display notification` launches the app
    when it is not running, so the vacuum used to bring the Hog Hunter window
    forward every time an alert fired.  With the app closed the banner goes
    through Script Editor, which launches nothing.
    """

    def script(self, running: bool) -> str:
        with patch.dict(os.environ):
            # The suite runs with the notification switch on, so the banner
            # would never be posted and this test would prove nothing.
            os.environ.pop(alerts.NO_NOTIFY_ENV, None)
            with patch.object(alerts.sys, "platform", "darwin"), \
                 patch.object(alerts, "hog_hunter_running", return_value=running), \
                 patch("vacuum.alerts.subprocess.run") as run:
                real_notify_macos()("Hog Hunter", 'Say "hi"')
        argv = run.call_args[0][0]
        self.assertEqual(argv[:2], ["osascript", "-e"])
        return argv[2]

    def test_with_the_app_closed_the_banner_launches_nothing(self) -> None:
        script = self.script(running=False)
        self.assertNotIn("tell application", script)
        self.assertIn('display notification "Say \\"hi\\""', script)

    def test_with_the_app_running_the_banner_still_carries_its_name(self) -> None:
        script = self.script(running=True)
        self.assertIn('tell application "Hog Hunter"', script)
        self.assertIn('display notification "Say \\"hi\\""', script)

    def test_the_running_check_asks_for_the_app_by_its_process_name(self) -> None:
        """The check has to match the executable, not the bundle id."""
        with patch("vacuum.alerts.subprocess.run") as run:
            run.return_value.returncode = 1
            run.return_value.stdout = ""
            self.assertFalse(alerts.hog_hunter_running())
        argv = run.call_args[0][0]
        self.assertEqual(argv[:3], ["pgrep", "-x", "HogHunter"])


class TestAlertDecisionStillNotifies(_TempHomeCase):
    def test_a_real_decision_reaches_notify_macos_when_the_switch_is_off(self) -> None:
        from vacuum.scheduler import run_scheduler_tick

        self.add_plist()
        now = time.time()
        self.add_real_tick(now)
        self.cfg["intervals_seconds"] = {"watch": 99999, "janitor": 99999, "full": 99999}
        self.store.touch_scheduler("last_watch", now)
        self.store.touch_scheduler("last_janitor", now)
        self.store.touch_scheduler("last_full", now)
        with patch.dict(os.environ):
            os.environ.pop(alerts.NO_NOTIFY_ENV, None)
            with patch.object(alerts.sys, "platform", "darwin"), patch(
                "vacuum.alerts.launchd_loaded", return_value=False
            ), patch("vacuum.alerts.notify_macos") as notify:
                result = run_scheduler_tick(self.store, now=now)
        notify.assert_called_once()
        title, body = notify.call_args[0]
        self.assertEqual(title, "Hog Hunter")
        self.assertIn("not loaded in the background", body)
        self.assertEqual([a["kind"] for a in result["alerts"]], ["launchd_missing"])


class TestLegacyHeuristicsGone(unittest.TestCase):
    """Candidates come only from the lane doctor.  The old branch-name, plain git status, and mtime heuristics
    were weaker than the doctor contract (see test-vacuum-lanes.py), so they must not come back by accident."""

    def test_old_helpers_are_removed(self):
        for name in ("pr_merged", "retire_candidate", "_maybe_retire", "wt_blocking_dirt", "worktree_idle_hours", "github_repo"):
            self.assertFalse(hasattr(janitor, name), name)

    def test_planner_takes_no_gh_runner_and_uses_the_doctor(self):
        import inspect

        params = list(inspect.signature(janitor.plan_retire_worktrees).parameters)
        self.assertEqual(params[:3], ["cfg", "home", "runner"])
        self.assertNotIn("gh", params)


class TestSteps(unittest.TestCase):
    def test_slow_package_managers_cannot_starve_reclaim(self):
        cfg = load_config()
        for pressure in (True, False):
            ids = steps_for_trigger(cfg, "full", pressure=pressure)
            self.assertEqual(ids[0], "hoghunter_reclaim")
            self.assertEqual(ids[-1], "brew_cleanup")
            self.assertEqual(len(ids), len(set(ids)))
        cfg["steps"]["hoghunter_reclaim"] = {"enabled": False}
        self.assertNotIn("hoghunter_reclaim", steps_for_trigger(cfg, "full", pressure=True))
        self.assertNotIn("brew_cleanup", steps_for_trigger(cfg, "pressure", pressure=True))

    def test_brew_failure_is_visible_without_subprocess_output(self):
        from vacuum.engine import VacuumEngine
        engine = VacuumEngine(load_config())
        with patch.object(engine, "_tool_command", return_value="brew"), \
                patch.object(engine, "_install_running", return_value=False), \
                patch("vacuum.engine.work.run_process", return_value=subprocess.CompletedProcess(
                    [], 7, stderr=b"private local paths")):
            self.assertEqual(engine._brew_cleanup(), (0, "brew cleanup exited 7", StepStatus.FAILED))

    def test_catalog_steps_respect_toggle(self):
        cfg = load_config()
        cfg["steps"]["npm_cache"] = {"enabled": False}
        self.assertFalse(step_enabled(cfg, "npm_cache"))
        ids = steps_for_trigger(cfg, "full")
        self.assertNotIn("npm_cache", ids)

    def test_grok_sessions_on_pressure_trigger(self):
        cfg = load_config()
        ids = steps_for_trigger(cfg, "pressure", pressure=True)
        self.assertIn("grok_sessions", ids)


class TestGuardLockTimeout(unittest.TestCase):
    def test_guard_times_out_instead_of_hanging(self):
        import fcntl as _fcntl

        from vacuum.lock import _flock_with_timeout

        with tempfile.TemporaryDirectory() as td:
            fd = os.open(str(Path(td) / "guard"), os.O_RDWR | os.O_CREAT, 0o600)
            peer = os.open(str(Path(td) / "guard"), os.O_RDWR)
            try:
                _fcntl.flock(peer, _fcntl.LOCK_EX | _fcntl.LOCK_NB)
                started = time.monotonic()
                with self.assertRaises(TimeoutError):
                    _flock_with_timeout(fd, timeout=0.2)
                self.assertLess(time.monotonic() - started, 5)
            finally:
                _fcntl.flock(peer, _fcntl.LOCK_UN)
                os.close(peer)
                os.close(fd)


class TestLockSkip(unittest.TestCase):
    def test_run_skipped_for_lock(self):
        from vacuum.scheduler import run_skipped_for_lock

        record = RunRecord("x", TriggerKind.JANITOR, started_at=time.time())
        record.steps.append(
            StepResult("housekeeper_lock", "Housekeeper lock", StepStatus.SKIPPED, reason="peer holds housekeeper lock")
        )
        record.finish(0, summary="skipped; peer holds lock")
        self.assertTrue(run_skipped_for_lock(record))

    def test_scheduler_does_not_advance_on_lock_skip(self):
        from unittest.mock import patch

        from vacuum.scheduler import run_scheduler_tick

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            data = home / "rv"
            data.mkdir(parents=True)
            cfg = load_config(home=home)
            cfg["data_dir"] = str(data)
            cfg["intervals_seconds"] = {"watch": 1, "janitor": 99999, "full": 99999}
            store = VacuumStore(cfg, home=home)
            now = time.time()
            store.touch_scheduler("last_janitor", now)
            store.touch_scheduler("last_full", now)
            record = RunRecord("x", TriggerKind.WATCH, started_at=now)
            record.steps.append(
                StepResult("housekeeper_lock", "Housekeeper lock", StepStatus.SKIPPED, reason="held")
            )
            record.finish(0, summary="watch skipped; lock held")

            # The tick appends a real record, so the Vacuum now counts as installed: say it is loaded, and
            # expect no banner at all.
            with patch("vacuum.scheduler.VacuumEngine") as engine_cls, patch(
                "vacuum.alerts.launchd_loaded", return_value=True
            ), patch("vacuum.alerts.notify_macos") as notify:
                engine = engine_cls.return_value
                engine.run_watch_tick.return_value = (record, [], False)
                run_scheduler_tick(store, now=now)
            notify.assert_not_called()
            state = store.scheduler_state()
            self.assertNotIn("last_watch", state)


    def test_invalid_keep_regex_fails_janitor_step_not_tick(self):
        from unittest.mock import patch

        from vacuum.engine import VacuumEngine
        from vacuum.models import StepStatus, TriggerKind

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            cfg = load_config(home=home)
            cfg["keep_worktree_regex"] = "[invalid"
            cfg["repos"] = []
            cfg["housekeeper_lock"] = str(home / ".housekeeper.lock")
            cfg.setdefault("janitor", {})["reap_worktrees"] = True
            for step_id in steps_for_trigger(cfg, "janitor"):
                if step_id != "janitor_worktree_retire":
                    cfg.setdefault("steps", {})[step_id] = {"enabled": False}
            cfg["steps"]["janitor_worktree_retire"] = {"enabled": True}
            engine = VacuumEngine(cfg, home=home)
            with patch(
                "vacuum.engine.sample_mac",
                return_value={"disk_free_gb": 100.0, "swap_used_pct": 0.0, "swap_used_gb": 0.0, "load1": 0.0},
            ), patch("vacuum.engine.janitor_pressure_mode", return_value="normal"):
                record = engine.run(TriggerKind.JANITOR)
        step = next(s for s in record.steps if s.step_id == "janitor_worktree_retire")
        self.assertEqual(step.status, StepStatus.FAILED)
        self.assertTrue(all(s.step_id == "janitor_worktree_retire" for s in record.steps))


class TestPackageCachesGateOnTheirOwnInstalls(unittest.TestCase):
    """npm/pnpm/yarn caches are read by their own installs, not by xcodebuild.
    The build gate made these steps permanent no-ops on a host that builds
    all day (live skips 2026-11-27: 'xcodebuild is running' on every tick)."""

    def _run_step(self, step_id, install_running):
        from vacuum.engine import StepStatus, VacuumEngine

        cfg = load_config()
        engine = VacuumEngine(cfg, Path("/tmp"))
        with patch.object(sys, "platform", "darwin"), \
                patch("vacuum.engine.shutil.which", return_value="/usr/bin/true"), \
                patch.object(VacuumEngine, "_tool_command", return_value="/usr/bin/true"), \
                patch.object(VacuumEngine, "_install_running", return_value=install_running), \
                patch.object(VacuumEngine, "_build_running", return_value="xcodebuild is running"), \
                patch.object(VacuumEngine, "_pgrep_f", return_value=True), \
                patch("vacuum.engine.work.run_process") as run_proc:
            _freed, reason, status = engine._dispatch(step_id, False, "cheap", {}, "normal", False)
        return status, reason, run_proc

    def test_a_build_alone_no_longer_skips_the_package_caches(self):
        from vacuum.engine import StepStatus

        for step_id in ("npm_cache", "pnpm_store", "yarn_cache"):
            status, reason, run_proc = self._run_step(step_id, install_running=False)
            self.assertEqual(status, StepStatus.RAN, (step_id, reason))
            self.assertTrue(run_proc.called, step_id)

    def test_the_own_install_gate_still_skips_the_package_caches(self):
        from vacuum.engine import StepStatus

        for step_id in ("npm_cache", "pnpm_store", "yarn_cache"):
            status, reason, run_proc = self._run_step(step_id, install_running=True)
            self.assertEqual(status, StepStatus.SKIPPED, (step_id, reason))
            self.assertIn("install in progress", reason)
            self.assertFalse(run_proc.called, step_id)


class TestDryRun(unittest.TestCase):
    def test_destructive_step_skipped_in_dry_run(self):
        from unittest.mock import patch

        from vacuum.engine import VacuumEngine

        cfg = load_config()
        cfg["hoghunter_clean"] = "/no/such/script"
        engine = VacuumEngine(cfg, Path("/tmp"))
        with patch.object(sys, "platform", "darwin"):
            _freed, reason, status = engine._dispatch("brew_cleanup", False, "cheap", {}, "normal", dry_run=True)
        self.assertEqual(status, StepStatus.SKIPPED)
        self.assertIn("dry run", reason)


class TestHealth(unittest.TestCase):
    def test_launchd_not_required_for_healthy(self):
        from unittest.mock import patch

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            data = home / "rv"
            data.mkdir(parents=True)
            cfg = load_config(home=home)
            cfg["data_dir"] = str(data)
            store = VacuumStore(cfg, home=home)
            with patch("vacuum.alerts.launchd_loaded", return_value=False):
                status = build_status(store, cfg, now=time.time())
            self.assertEqual(status["health"], "healthy")
            self.assertFalse(status["launchd_loaded"])

    def _status_with_disk(self, free_gb: float | None) -> dict:
        """Build a status whose scheduler state reports the given free disk space."""
        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            data = home / "rv"
            data.mkdir(parents=True)
            cfg = load_config(home=home)
            cfg["data_dir"] = str(data)
            store = VacuumStore(cfg, home=home)
            if free_gb is not None:
                store.merge_scheduler_state({"prev_disk_free_gb": free_gb})
            with patch("vacuum.alerts.launchd_loaded", return_value=False):
                return build_status(store, cfg, now=time.time())

    def test_a_critically_low_disk_reports_critical_health(self):
        """The panel used to say healthy while the disk sat at 100% with 3 GB free.

        Free space below the critical threshold is an emergency the owner has to
        see, so it outranks the last run's exit code."""
        status = self._status_with_disk(5.9)
        self.assertEqual(status["health"], "critical")
        self.assertEqual(status["disk"]["health"], "critical")
        self.assertEqual(status["disk"]["free_gb"], 5.9)

    def test_a_low_disk_reports_degraded_health(self):
        """Below the pressure floor but above critical reads acute."""
        status = self._status_with_disk(60.0)
        self.assertEqual(status["health"], "degraded")
        self.assertEqual(status["disk"]["health"], "acute")

    def test_a_disk_below_the_owner_crit_floor_reports_critical(self):
        """The owner's janitor floors call 45 GiB critical, so the live 40.23 GiB
        reading (2026-11-27) must never render as ok/healthy again."""
        status = self._status_with_disk(40.23)
        self.assertEqual(status["health"], "critical")
        self.assertEqual(status["disk"]["health"], "critical")

    def test_between_pressure_and_low_floors_the_disk_reads_ok(self):
        """90 GiB is below the 100 GiB reclaim trigger but above the 80 GiB
        pressure floor: reclaiming, not an emergency."""
        status = self._status_with_disk(90.0)
        self.assertEqual(status["health"], "healthy")
        self.assertEqual(status["disk"]["health"], "ok")

    def test_a_roomy_disk_leaves_health_alone(self):
        status = self._status_with_disk(120.0)
        self.assertEqual(status["health"], "healthy")
        self.assertEqual(status["disk"]["health"], "ok")
        self.assertEqual(status["disk"]["free_gb"], 120.0)

    def test_disk_free_space_is_reported_even_when_nothing_is_known_yet(self):
        """No sample yet means no disk block value, and the health must not crash on it."""
        status = self._status_with_disk(None)
        self.assertEqual(status["health"], "healthy")
        self.assertIsNone(status["disk"]["free_gb"])
        self.assertEqual(status["disk"]["health"], "unknown")


class TestStatusStepResults(unittest.TestCase):
    """step_last_results holds each step's latest result, not just what the last record ran.  The Mac's Cleaning
    steps list reads it, and the last record is almost always a five minute watch tick."""

    @staticmethod
    def _record(trigger: TriggerKind, started: float, steps: list[StepResult], exit_code: int = 0) -> RunRecord:
        record = RunRecord(f"{trigger.value}-{int(started)}", trigger, started_at=started)
        record.steps.extend(steps)
        record.ended_at = started + 5
        record.exit_code = exit_code
        return record

    def _status(self, records: list[RunRecord]) -> dict:
        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            data = home / "rv"
            data.mkdir(parents=True)
            cfg = load_config(home=home)
            cfg["data_dir"] = str(data)
            store = VacuumStore(cfg, home=home)
            for record in records:
                store.append_run(record)
            with patch("vacuum.alerts.launchd_loaded", return_value=False):
                return build_status(store, cfg, now=records[-1].ended_at + 1)

    def test_a_watch_tick_after_a_janitor_run_keeps_the_janitor_steps(self):
        t = 1_760_000_000.0
        janitor_run = self._record(
            TriggerKind.JANITOR,
            t,
            [
                StepResult("pm2_logs", "Cap oversized PM2 logs", StepStatus.RAN, reason="No log is over the limit."),
                StepResult("npm_cache", "Trim npm download cache", StepStatus.RAN, reason="Trimmed.", bytes_freed=400),
            ],
        )
        watch_tick = self._record(
            TriggerKind.WATCH, t + 300, [StepResult("resource_sample", "Check disk and memory", StepStatus.RAN)]
        )
        status = self._status([janitor_run, watch_tick])
        self.assertEqual(set(status["step_last_results"]), {"pm2_logs", "npm_cache", "resource_sample"})
        self.assertEqual(status["step_last_results"]["npm_cache"]["bytes_freed"], 400)
        self.assertEqual(status["step_last_results"]["pm2_logs"]["reason"], "No log is over the limit.")
        # Everything else about the status still describes the very last record.
        self.assertEqual(status["last_run"]["run_id"], watch_tick.run_id)
        self.assertEqual(status["history_count"], 2)

    def test_the_newest_result_of_a_step_wins(self):
        t = 1_760_000_000.0
        older = self._record(
            TriggerKind.JANITOR, t, [StepResult("pm2_logs", "Cap oversized PM2 logs", StepStatus.FAILED, reason="old")]
        )
        newer = self._record(
            TriggerKind.FULL, t + 3600, [StepResult("pm2_logs", "Cap oversized PM2 logs", StepStatus.RAN, reason="new")]
        )
        watch_tick = self._record(
            TriggerKind.WATCH, t + 3900, [StepResult("resource_sample", "Check disk and memory", StepStatus.RAN)]
        )
        status = self._status([older, newer, watch_tick])
        self.assertEqual(status["step_last_results"]["pm2_logs"]["reason"], "new")
        self.assertEqual(status["step_last_results"]["pm2_logs"]["status"], "ran")

    def test_health_still_follows_the_last_record_alone(self):
        t = 1_760_000_000.0
        good = self._record(TriggerKind.FULL, t, [StepResult("pm2_logs", "Cap oversized PM2 logs", StepStatus.RAN)])
        failed_tick = self._record(
            TriggerKind.WATCH, t + 60, [StepResult("resource_sample", "Check disk and memory", StepStatus.FAILED)], exit_code=1
        )
        self.assertEqual(self._status([good, failed_tick])["health"], "failed")
        recovered_tick = self._record(
            TriggerKind.WATCH, t + 120, [StepResult("resource_sample", "Check disk and memory", StepStatus.RAN)]
        )
        self.assertEqual(self._status([failed_tick, recovered_tick])["health"], "healthy")

    def test_no_history_means_no_step_results(self):
        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            data = home / "rv"
            data.mkdir(parents=True)
            cfg = load_config(home=home)
            cfg["data_dir"] = str(data)
            store = VacuumStore(cfg, home=home)
            with patch("vacuum.alerts.launchd_loaded", return_value=False):
                status = build_status(store, cfg, now=time.time())
        self.assertEqual(status["step_last_results"], {})
        self.assertIsNone(status["last_run"])


def _step(step_id: str, status: StepStatus, reason: str = "", freed: int = 0) -> StepResult:
    return StepResult(step_id, step_id, status, reason=reason, bytes_freed=freed)


class TestRunOutcome(unittest.TestCase):
    """One failed step must not fail a whole run whose other steps did their work (issue #111)."""

    def test_outcome_rules(self):
        ran, skipped, failed = StepStatus.RAN, StepStatus.SKIPPED, StepStatus.FAILED
        self.assertEqual(run_outcome([]), RunOutcome.OK)
        self.assertEqual(run_outcome([_step("a", ran), _step("b", skipped)]), RunOutcome.OK)
        self.assertEqual(run_outcome([_step("a", ran), _step("b", failed)]), RunOutcome.PARTIAL)
        self.assertEqual(run_outcome([_step("a", skipped), _step("b", failed)]), RunOutcome.FAILED)
        self.assertEqual(run_outcome([_step("b", failed)]), RunOutcome.FAILED)
        lock_skip = _step("housekeeper_lock", skipped)
        self.assertEqual(run_outcome([_step("b", failed), lock_skip]), RunOutcome.FAILED)
        self.assertEqual(run_outcome([_step("a", ran), _step("b", failed), lock_skip]), RunOutcome.PARTIAL)
        from vacuum.scheduler import run_skipped_for_lock
        broken = RunRecord("broken", TriggerKind.FULL, started_at=1,
                           steps=[_step("b", failed), lock_skip])
        broken.finish()
        self.assertFalse(run_skipped_for_lock(broken))
        # The sampler only reads the host.  It never counts as the work that rescued a run.
        self.assertEqual(run_outcome([_step("resource_sample", ran), _step("b", failed)]), RunOutcome.FAILED)
        self.assertEqual(
            run_outcome([_step("resource_sample", ran), _step("b", failed), _step("c", ran)]), RunOutcome.PARTIAL
        )

    def test_partial_run_exits_zero_and_names_the_failed_step(self):
        record = RunRecord("x", TriggerKind.FULL, started_at=time.time())
        record.steps += [
            _step("pm2_logs", StepStatus.RAN, freed=1000),
            _step("hoghunter_reclaim", StepStatus.FAILED, "stopped"),
            _step("npm_cache", StepStatus.SKIPPED),
        ]
        record.finish()
        self.assertEqual(record.exit_code, 0)
        self.assertEqual(record.outcome, "partial")
        self.assertEqual(record.bytes_freed, 1000)
        self.assertIn("hoghunter_reclaim", record.summary)
        self.assertIn("1 of 3", record.summary)
        # The failure is not hidden: it is still on the step, and the alert module still sees it.
        self.assertEqual([s.step_id for s in record.steps if s.status == StepStatus.FAILED], ["hoghunter_reclaim"])

    def test_a_run_where_nothing_worked_still_fails(self):
        record = RunRecord("x", TriggerKind.JANITOR, started_at=time.time())
        record.steps += [_step("janitor_worktree_retire", StepStatus.SKIPPED), _step("janitor_cache_reclaim", StepStatus.FAILED)]
        record.finish()
        self.assertEqual((record.exit_code, record.outcome), (1, "failed"))

    def test_clean_run_is_ok_with_no_summary_noise(self):
        record = RunRecord("x", TriggerKind.JANITOR, started_at=time.time())
        record.steps.append(_step("pm2_logs", StepStatus.RAN))
        record.finish(summary="watch tick")
        self.assertEqual((record.exit_code, record.outcome, record.summary), (0, "ok", "watch tick"))

    def test_explicit_exit_codes_still_win(self):
        failed = RunRecord("x", TriggerKind.FULL, started_at=time.time())
        failed.steps.append(_step("a", StepStatus.RAN))
        failed.finish(1)
        self.assertEqual((failed.exit_code, failed.outcome), (1, "failed"))
        clean = RunRecord("y", TriggerKind.WATCH, started_at=time.time())
        clean.steps.append(_step("housekeeper_lock", StepStatus.SKIPPED, "held"))
        clean.finish(0, summary="watch skipped; lock held")
        self.assertEqual((clean.exit_code, clean.outcome, clean.summary), (0, "skipped", "watch skipped; lock held"))
        odd = RunRecord("z", TriggerKind.FULL, started_at=time.time())
        odd.steps.append(_step("a", StepStatus.FAILED))
        odd.finish(0)
        self.assertEqual((odd.exit_code, odd.outcome), (0, "partial"), "zero is never worse than partial")

    def test_outcome_round_trips_and_old_records_get_one(self):
        record = RunRecord("x", TriggerKind.FULL, started_at=time.time())
        record.steps += [_step("a", StepStatus.RAN), _step("b", StepStatus.FAILED)]
        record.finish()
        again = RunRecord.from_dict(json.loads(json.dumps(record.as_dict())))
        self.assertEqual(again.outcome, "partial")
        old_ok = RunRecord.from_dict({"run_id": "o", "trigger": "watch", "started_at": 1, "exit_code": 0})
        old_bad = RunRecord.from_dict({"run_id": "o", "trigger": "watch", "started_at": 1, "exit_code": 1})
        self.assertEqual((old_ok.outcome, old_bad.outcome), ("ok", "failed"))

    def test_a_failure_summary_is_never_mistaken_for_a_lock_skip(self):
        from vacuum.scheduler import run_skipped_for_lock

        record = RunRecord("x", TriggerKind.FULL, started_at=time.time())
        record.steps += [_step("a", StepStatus.RAN)] + [_step(sid, StepStatus.FAILED) for sid in STEP_IDS_FOR_LOCK_CHECK]
        record.finish()
        self.assertFalse(run_skipped_for_lock(record), record.summary)

    def _engine(self, home: Path, only: list[str]):
        from vacuum.engine import VacuumEngine

        cfg = load_config(home=home)
        cfg["housekeeper_lock"] = str(home / ".housekeeper.lock")
        for step_id in cfg["steps"]:
            cfg["steps"][step_id] = {"enabled": step_id in only}
        return VacuumEngine(cfg, home=home)

    def test_engine_run_with_one_failing_step_is_partial(self):
        from vacuum.engine import VacuumEngine

        with tempfile.TemporaryDirectory() as td:
            engine = self._engine(Path(td), ["pm2_logs", "vitest_temp_dbs"])

            def dispatch(self, step_id, *args, **kwargs):
                if step_id == "vitest_temp_dbs":
                    raise RuntimeError("boom")
                return 4096, "fine", StepStatus.RAN

            with patch.object(VacuumEngine, "_dispatch", dispatch), patch(
                "vacuum.engine.sample_mac", return_value={"disk_free_gb": 100.0, "load1": 0.0, "swap_used_pct": 0.0}
            ):
                record = engine.run(TriggerKind.JANITOR)
        self.assertEqual((record.exit_code, record.outcome, record.bytes_freed), (0, "partial", 4096))

    def test_watch_escalation_with_one_failed_step_is_partial_not_failed(self):
        """Watch ticks were 11 of the 22 runs on Oct 9, and they had their own all-or-nothing exit."""
        from vacuum.engine import VacuumEngine

        def pressure_record(statuses):
            def run(self, trigger, pressure=False, band="cheap", dry_run=False):
                rec = RunRecord("p", trigger, started_at=time.time())
                for i, status in enumerate(statuses):
                    rec.steps.append(_step(f"step{i}", status))
                rec.finish()
                return rec

            return run

        hits = [{"metric": "disk_free_gb", "severity": "critical"}]
        for statuses, expected in (
            ([StepStatus.FAILED, StepStatus.RAN], (0, "partial")),
            ([StepStatus.FAILED, StepStatus.SKIPPED], (1, "failed")),
            ([StepStatus.RAN, StepStatus.RAN], (0, "ok")),
        ):
            with tempfile.TemporaryDirectory() as td:
                engine = self._engine(Path(td), [])
                with patch("vacuum.engine.sample_mac", return_value={"disk_free_gb": 8.0}), patch(
                    "vacuum.engine.evaluate_hits", return_value=hits
                ), patch.object(VacuumEngine, "run", pressure_record(statuses)):
                    record, _hits, cleaned = engine.run_watch_tick({}, None)
            self.assertTrue(cleaned)
            self.assertEqual((record.exit_code, record.outcome), expected, statuses)

    def test_the_watch_tick_reports_the_disk_after_its_own_cleanup(self):
        """The tick samples the disk before it cleans.  Persisting that made the
        status published moments later still call the disk critical, for the
        space the run had just freed, until the next tick five minutes on."""
        from vacuum.engine import VacuumEngine

        def sample(free):
            return {"disk_sample_ok": True, "disk_free_gb": free, "load1": 0.0,
                    "swap_used_pct": 0.0, "swap_used_gb": 0.0}

        def run(self, trigger, pressure=False, band="cheap", dry_run=False):
            rec = RunRecord("p", trigger, started_at=time.time())
            rec.finish()
            return rec

        with tempfile.TemporaryDirectory() as td:
            engine = self._engine(Path(td), [])
            state: dict = {}
            with patch("vacuum.engine.sample_mac", side_effect=[sample(8.0), sample(60.0)]), patch.object(
                VacuumEngine, "run", run
            ):
                _record, _hits, cleaned = engine.run_watch_tick(state, None)
        self.assertTrue(cleaned)
        self.assertEqual(state["prev_disk_free_gb"], 60.0)

    def test_a_failed_df_does_not_overwrite_the_last_known_free_space(self):
        """Zero free is the df answer when df does not answer, and the panel
        reads that number as a critical disk."""
        from vacuum.engine import VacuumEngine

        with tempfile.TemporaryDirectory() as td:
            engine = self._engine(Path(td), [])
            state = {"prev_disk_free_gb": 90.0}
            with patch("vacuum.engine.sample_mac", return_value={
                    "disk_sample_ok": False, "disk_free_gb": 0, "load1": 0.0,
                    "swap_used_pct": 0.0, "swap_used_gb": 0.0}):
                engine.run_watch_tick(state, 90.0)
        self.assertEqual(state["prev_disk_free_gb"], 90.0)

    def test_the_run_failed_banner_follows_failed_steps_so_a_partial_run_still_speaks(self):
        """The decision, written down: a partial run exits 0 and is not a failed run, but a step that fails
        every time must not go quiet, so the banner (whose text says "failed step(s)") is keyed on the steps.
        A run with no failed step stays silent."""
        for steps, expect_alert in (
            ([_step("a", StepStatus.RAN), _step("b", StepStatus.FAILED)], True),
            ([_step("a", StepStatus.SKIPPED), _step("b", StepStatus.FAILED)], True),
            ([_step("a", StepStatus.RAN), _step("b", StepStatus.SKIPPED)], False),
        ):
            with tempfile.TemporaryDirectory() as td:
                home = Path(td)
                cfg = load_config(home=home)
                cfg["data_dir"] = str(home / "rv")
                store = VacuumStore(cfg, home=home)
                now = time.time()
                record = RunRecord("r", TriggerKind.FULL, started_at=now - 5)
                record.steps += steps
                record.finish()
                record.ended_at = now - 1
                store.append_run(record)
                with patch("vacuum.alerts.launchd_loaded", return_value=True):
                    decisions = evaluate_alerts(store, cfg, now=now)
                kinds = [d.kind for d in decisions if d.should_notify]
                self.assertEqual("run_failed" in kinds, expect_alert, (steps, kinds))


STEP_IDS_FOR_LOCK_CHECK = ("hoghunter_reclaim", "spotlight_journals", "janitor_worktree_retire", "pm2_logs")


class _EngineHome(unittest.TestCase):
    def setUp(self) -> None:
        from vacuum.engine import VacuumEngine

        self.home = Path(tempfile.mkdtemp(prefix="hhengine-"))
        self.addCleanup(shutil.rmtree, str(self.home), True)
        self.cfg = load_config(home=self.home)
        self.cfg["housekeeper_lock"] = str(self.home / ".housekeeper.lock")
        # A fixed disk reading: a test that does not exercise the measurement
        # must not be made flaky by the host writing to its own disk.
        self.engine = VacuumEngine(self.cfg, home=self.home, disk_free=lambda: 0)

    def fake_cleaner(self) -> str:
        path = self.home / "hoghunter-clean"
        path.write_text("#!/bin/sh\n", encoding="utf-8")
        path.chmod(0o755)
        self.cfg["hoghunter_clean"] = str(path)
        return str(path)


def _report(**overrides) -> str:
    report = {
        "applied_count": 1710,
        "actionable_count": 1710,
        "failed_count": 0,
        "applied_bytes": 69_000_000,
        "budget_exhausted": False,
        "remaining_count": 0,
    }
    report.update(overrides)
    return json.dumps(report)


class TestHogHunterReclaimStep(_EngineHome):
    def test_scheduled_pressure_shares_one_real_deadline_with_reclaim(self):
        from vacuum.engine import VacuumEngine
        self.fake_cleaner()
        for key in self.cfg["steps"]:
            self.cfg["steps"][key] = {"enabled": key in ("hoghunter_reclaim", "grok_sessions")}
        clock = [100.0]
        engine = VacuumEngine(self.cfg, self.home, monotonic=lambda: clock[0],
                              disk_free=lambda: 0, watchdog_deadline=900.0)
        # Another twenty seconds between engine creation and cadence dispatch.
        clock[0] += 20
        sample = {"disk_sample_ok": True, "disk_free_gb": 105.0, "load1": 210.0,
                  "swap_used_pct": 96.0, "swap_used_gb": 36.0}
        with patch("vacuum.engine.sample_mac", return_value=sample), \
                patch.object(sys, "platform", "darwin"), \
                patch.object(engine, "_grok_sessions", return_value=(0, "later", StepStatus.RAN)) as later, \
                patch("vacuum.engine._run_in_own_group", return_value=(0, _report(), "", False)) as run:
            record, hits, cleaned = engine.run_watch_tick({}, None)
        self.assertTrue(cleaned)
        self.assertEqual({h["metric"] for h in hits}, {"swap", "load_1m"})
        cmd, stop = run.call_args.args
        # 900 - 120 for shutdown - 120 elapsed leaves 660.  Half for
        # reclaim, including its 180-second child shutdown grace.
        self.assertEqual(stop, 330)
        self.assertIn("--budget-sec=150", cmd)
        self.assertIn("--band=full", cmd)
        later.assert_called_once()
        self.assertTrue(any(step.step_id == "grok_sessions" for step in record.steps))

    def test_expired_scheduled_window_never_starts_a_cleaner(self):
        from vacuum.engine import VacuumEngine
        engine = VacuumEngine(self.cfg, self.home, monotonic=lambda: 781, watchdog_deadline=900)
        with patch("vacuum.engine.sample_mac", return_value={"disk_free_gb": 60}), \
                patch.object(engine, "_dispatch") as dispatch:
            record = engine.run(TriggerKind.PRESSURE, pressure=True)
        dispatch.assert_not_called()
        self.assertIn("step not started", record.steps[0].reason)

    def test_slow_checkpoint_cannot_restart_a_steps_budget(self):
        from vacuum import budget
        from vacuum.engine import VacuumEngine
        now = [0.0]
        def checkpoint(record):
            now[0] += 500
        engine = VacuumEngine(self.cfg, self.home, monotonic=lambda: now[0], on_step=checkpoint)
        engine._active_record = RunRecord("budget", TriggerKind.PRESSURE, started_at=100)
        def dispatch(*args):
            self.assertEqual(budget.current().remaining(), 280)
            return 0, "checked", StepStatus.RAN
        with budget.scope(budget.WorkBudget(780, engine._monotonic)), \
                patch.object(engine, "_dispatch", side_effect=dispatch) as run:
            result = engine._run_step("hoghunter_reclaim", True, "full", {}, "lean", False, time_share=.5)
        run.assert_called_once()
        self.assertEqual(result.status, StepStatus.RAN, result.reason)

    def run_step(self, result, band="cheap"):
        """Run the step with _run_in_own_group answering `result`; returns (step result, the call)."""
        self.fake_cleaner()
        with patch("vacuum.engine._run_in_own_group", return_value=result) as run:
            return self.engine._hoghunter_reclaim(band), run.call_args

    def test_the_cleaner_gets_a_budget_under_its_hard_stop_and_asks_for_json(self):
        _out, call = self.run_step((0, _report(), "", False))
        cmd, timeout = call.args
        self.assertIn("--clean", cmd)
        self.assertIn("--band=cheap", cmd)
        self.assertIn("--json", cmd)
        self.assertIn("--budget-sec=600", cmd)
        self.assertLess(timeout, 900, "the hard stop stays under the 900 s the step used to get")
        self.assertGreater(timeout, 600)

    def test_a_finished_sweep_reports_the_real_bytes(self):
        (freed, reason, status), _call = self.run_step((0, _report(), "", False), band="full")
        self.assertEqual((freed, status), (69_000_000, StepStatus.RAN))
        self.assertIn("band=full", reason)
        self.assertIn("removed 1710 of 1710", reason)
        self.assertNotIn("budget", reason)

    def test_a_run_the_host_spent_further_frees_no_bytes_not_negative_ones(self):
        """`disk_free_delta_gb` is the NET change in free space, so a host that
        wrote more than the run deleted reports a negative delta.  `freed` is
        summed into RunRecord.bytes_freed and rendered by lanes.format_size,
        which would reach the panel as "reclaimed -51.2 MB"."""
        out = self.run_step((0, _report(disk_free_delta_gb=-0.05), "", False), band="cheap")[0]
        freed, reason, status = out
        self.assertEqual((freed, status), (0, StepStatus.RAN))
        self.assertNotIn("-", reason.split(": removed")[1])
        positive = self.run_step((0, _report(disk_free_delta_gb=1.5), "", False), band="cheap")[0]
        self.assertEqual(positive[0], int(1.5 * 1024 ** 3))

    def test_a_negative_measured_delta_still_says_what_the_host_did(self):
        """The count of bytes freed is clamped at zero, but the reason still
        reports what was measured.  A negative number printed next to "freed"
        reads as a bug, so the host-spending case is put in words: that is
        what actually happened, and it is not a number of bytes reclaimed."""
        (freed, reason, status), _call = self.run_step(
            (0, _report(applied_count=12, applied_bytes=500_000_000,
                        disk_free_delta_gb=-0.05), "", False))
        self.assertEqual(freed, 0, "bytes freed cannot be negative")
        self.assertEqual(status, StepStatus.RAN)
        self.assertIn("0 B freed", reason)
        self.assertIn("the host used 51.2 MB", reason)
        self.assertNotIn("-", reason.split(": removed")[1])

    def test_the_measured_delta_replaces_the_estimate(self):
        """The estimate is what the scan believed it would delete; the measured
        delta is what df saw.  The measured one wins, because a delete can
        free nothing and the estimate cannot know that."""
        (freed, reason, _status), _call = self.run_step(
            (0, _report(applied_count=12, applied_bytes=6_000_000_000,
                        disk_free_delta_gb=0.05), "", False))
        self.assertEqual(freed, 53_687_091)
        self.assertIn("51.2 MB freed", reason)
        self.assertIn("51.2 MB measured", reason)
        self.assertNotIn("5.7 GB", reason, "the estimate is not the outcome")

    def test_a_spent_budget_is_a_good_partial_run_not_a_failure(self):
        out = self.run_step((0, _report(applied_count=600, applied_bytes=1_200_000, budget_exhausted=True, remaining_count=1110), "", False))
        freed, reason, status = out[0]
        self.assertEqual((freed, status), (1_200_000, StepStatus.RAN))
        self.assertIn("1110 discovered candidates left for the next run", reason)

    def test_a_cleaner_that_overruns_its_hard_stop_fails_with_a_reason(self):
        (freed, reason, status), _call = self.run_step((-1, "", "", True))
        self.assertEqual((freed, status), (0, StepStatus.FAILED))
        self.assertIn("overran its 600s budget", reason)

    def test_nonzero_exit_reports_the_last_stderr_line(self):
        (_freed, reason, status), _call = self.run_step((2, "", "usage\n[hoghunter-clean] unknown category 'x'\n", False))
        self.assertEqual(status, StepStatus.FAILED)
        self.assertEqual(reason, "[hoghunter-clean] unknown category 'x'")

    def test_items_that_could_not_be_removed_are_named_and_all_failed_is_a_failure(self):
        some = self.run_step((0, _report(applied_count=10, failed_count=3), "", False))[0]
        self.assertEqual(some[2], StepStatus.RAN)
        self.assertIn("3 could not be removed", some[1])
        none = self.run_step((0, _report(applied_count=0, failed_count=5, applied_bytes=0), "", False))[0]
        self.assertEqual(none[2], StepStatus.FAILED)

    def test_an_older_cleaner_without_the_new_keys_still_runs(self):
        (freed, reason, status), _call = self.run_step((0, "hoghunter-clean 1.0.0 - CLEAN\nnothing reclaimable.\n", "", False))
        self.assertEqual((freed, reason, status), (0, "band=cheap", StepStatus.RAN))

    def test_missing_cleaner_is_a_skip(self):
        self.cfg["hoghunter_clean"] = str(self.home / "nope")
        self.assertEqual(self.engine._hoghunter_reclaim("cheap")[2], StepStatus.SKIPPED)

    LSOF_SENTENCE = ("open-file checks were unavailable because lsof is stuck on a filesystem that is not "
                     "answering (3 stuck), so nothing needing that check was deleted")

    def test_a_wedged_lsof_is_said_in_plain_words_and_survives_the_cut(self):
        """HH-258: with lsof stuck on a filesystem that is not answering, the
        cleaner treats every open-file check as "in use" and deletes nothing
        that needed one.  The step says so first, from the report's numbers
        only, so the 200-character cut never takes it, even beside every
        other clause the reason can carry."""
        (freed, reason, status), _call = self.run_step((0, _report(
            applied_count=2, actionable_count=40, failed_count=1, applied_bytes=1_000_000,
            disk_free_delta_gb=0.001, scan_truncated=True, budget_exhausted=True, remaining_count=37,
            lsof_wedged=True, stuck_lsof=3), "", False), band="full")
        self.assertEqual(status, StepStatus.RAN)
        self.assertLessEqual(len(reason), 200)
        self.assertTrue(reason.startswith(self.LSOF_SENTENCE), reason)
        self.assertIn("band=full", reason)
        self.assertNotIn("/", reason, "no paths in the reason")
        self.assertEqual(self.engine._step_stuck_lsof, 3)
        self.assertTrue(self.engine._step_incomplete, "a sweep that could not check open files is incomplete")

    def test_a_wedged_report_still_names_its_failures_and_is_cut_between_words(self):
        """The lsof sentence takes 146 of the 200 characters, and the failed
        count used to come after everything else, so whenever lsof was wedged
        it was cut away: a step marked failed whose reason never said anything
        failed, ending inside a word.  The count now comes straight after the
        sentence, and the cut falls between words."""
        from vacuum import engine as engine_mod
        real_cut = engine_mod._cut_reason
        seen = []

        def record(text, *a, **kw):
            seen.append(text)
            return real_cut(text, *a, **kw)

        cases = (
            (dict(applied_count=0, failed_count=5, actionable_count=12, applied_bytes=0, disk_free_delta_gb=-0.5),
             StepStatus.FAILED, "5 could not be removed"),
            (dict(applied_count=0, failed_count=5, actionable_count=12, applied_bytes=0),
             StepStatus.FAILED, "5 could not be removed"),
            (dict(applied_count=2, failed_count=1, actionable_count=40, applied_bytes=1_000_000,
                  disk_free_delta_gb=0.001, scan_truncated=True, budget_exhausted=True, remaining_count=37),
             StepStatus.RAN, "1 could not be removed"),
        )
        for fields, status, failed in cases:
            seen.clear()
            with patch.object(engine_mod, "_cut_reason", side_effect=record):
                (_freed, reason, got), _call = self.run_step(
                    (0, _report(lsof_wedged=True, stuck_lsof=3, **fields), "", False), band="full")
            self.assertEqual(got, status, fields)
            self.assertTrue(reason.startswith(self.LSOF_SENTENCE + "; " + failed + "; band=full"), reason)
            self.assertLessEqual(len(reason), 200)
            [full] = seen
            self.assertTrue(full.startswith(reason), (full, reason))
            self.assertTrue(len(full) == len(reason) or full[len(reason)] in " ;", (full, reason))

    def test_a_long_reason_is_cut_between_words(self):
        from vacuum.engine import _cut_reason
        self.assertEqual(_cut_reason("short; reason"), "short; reason")
        for full in ("; ".join(["clause number %d here" % n for n in range(20)]),
                     "word " * 39 + "abcdefghij; tail"):
            cut = _cut_reason(full)
            self.assertLessEqual(len(cut), 200)
            self.assertTrue(full.startswith(cut) and full[len(cut)] in " ;", cut)
            self.assertFalse(cut.endswith((" ", ";")), "no separator left dangling")
        self.assertEqual(_cut_reason("x" * 250), "x" * 200, "one long word is still cut at the limit")

    def test_a_wedged_report_without_a_count_still_says_one(self):
        (_freed, reason, _status), _call = self.run_step((0, _report(lsof_wedged=True), "", False))
        self.assertIn("(1 stuck)", reason)
        self.assertEqual(self.engine._step_stuck_lsof, 1)

    def test_a_working_or_older_report_says_nothing_about_lsof(self):
        (_freed, reason, _status), _call = self.run_step(
            (0, _report(lsof_wedged=False, stuck_lsof=2, lsof_probed=True), "", False))
        self.assertNotIn("lsof", reason)
        self.assertEqual(self.engine._step_stuck_lsof, 0, "a report that says lsof worked is recorded as 0")
        self.assertFalse(self.engine._step_incomplete)
        # A run that reached no open-file check never asked lsof, and one in
        # which no lsof answered learned nothing: no verdict either way.
        for fields in ({"lsof_wedged": False, "stuck_lsof": 0, "lsof_probed": False},
                       {"lsof_wedged": False, "stuck_lsof": 0},
                       {"lsof_wedged": False, "stuck_lsof": 0, "lsof_probed": True, "lsof_answered": False}):
            self.engine._step_stuck_lsof = 0
            (_freed, reason, _status), _call = self.run_step((0, _report(**fields), "", False))
            self.assertNotIn("lsof", reason)
            self.assertIsNone(self.engine._step_stuck_lsof, fields)
            self.assertFalse(self.engine._step_incomplete)
        self.engine._step_stuck_lsof = None
        (_freed, reason, _status), _call = self.run_step((0, _report(), "", False))
        self.assertNotIn("lsof", reason)
        self.assertIsNone(self.engine._step_stuck_lsof, "an older cleaner says nothing either way")

    def test_the_step_record_carries_the_lsof_verdict(self):
        """The alert reads the verdict from the history, so it has to reach the
        step's record, and a record without one keeps its old shape."""
        self.fake_cleaner()
        with patch("vacuum.engine._run_in_own_group",
                   return_value=(0, _report(lsof_wedged=True, stuck_lsof=4), "", False)):
            result = self.engine._run_step("hoghunter_reclaim", pressure=False, band="cheap",
                                           sample={}, mode="normal", dry_run=False)
        if sys.platform != "darwin":
            self.assertEqual(result.status, StepStatus.SKIPPED)  # the step skips off a Mac
            self.assertNotIn("stuck_lsof", result.as_dict())
            with patch("vacuum.engine.sys.platform", "darwin"), \
                 patch("vacuum.engine._run_in_own_group",
                       return_value=(0, _report(lsof_wedged=True, stuck_lsof=4), "", False)):
                result = self.engine._run_step("hoghunter_reclaim", pressure=False, band="cheap",
                                               sample={}, mode="normal", dry_run=False)
        self.assertEqual(result.stuck_lsof, 4)
        self.assertTrue(result.incomplete)
        self.assertEqual(StepResult.from_dict(result.as_dict()).stuck_lsof, 4)
        plain = StepResult("x", "X", StepStatus.RAN)
        self.assertNotIn("stuck_lsof", plain.as_dict())
        self.assertIsNone(StepResult.from_dict(plain.as_dict()).stuck_lsof)
        for junk in (True, -1, "3", 2.5):
            self.assertIsNone(StepResult.from_dict({**plain.as_dict(), "stuck_lsof": junk}).stuck_lsof, junk)

    def test_the_budget_knob_has_a_floor_and_ignores_junk(self):
        for value, expected in ((120, 120), ("90", 90), (5, 30), ("soon", 600), (None, 600)):
            self.cfg["hoghunter_clean_budget_sec"] = value
            self.assertEqual(self.engine._reclaim_budget(), expected, value)
        del self.cfg["hoghunter_clean_budget_sec"]
        self.assertEqual(self.engine._reclaim_budget(), 600)
        self.assertEqual(load_config(home=self.home)["hoghunter_clean_budget_sec"], 600)

    def test_the_janitor_cache_step_uses_the_same_bounded_path(self):
        self.fake_cleaner()
        with patch("vacuum.engine._run_in_own_group", return_value=(0, _report(), "", False)) as run:
            freed, _reason, status = self.engine._janitor_cache_reclaim({"disk_free_gb": 12.0}, "normal", dry_run=False)
        self.assertEqual((freed, status), (69_000_000, StepStatus.RAN))
        self.assertIn("--budget-sec=600", run.call_args.args[0])
        self.assertIn("--band=full", run.call_args.args[0], "12 GiB free is under the 80 GiB pressure floor")

    def test_the_reclaim_band_follows_the_configured_pressure_floor(self):
        """At or below the pressure floor the reclaim takes the full band; above
        it (but below the low floor) it stays cheap.  The floors are the
        owner's configured disk posture, so the band must drift with them."""
        self.fake_cleaner()
        for free, want in ((90.0, "--band=cheap"), (79.9, "--band=full"), (40.23, "--band=full")):
            with patch("vacuum.engine._run_in_own_group", return_value=(0, _report(), "", False)) as run:
                self.engine._janitor_cache_reclaim({"disk_free_gb": free}, "normal", dry_run=False)
            self.assertIn(want, run.call_args.args[0], free)
        self.cfg.setdefault("janitor", {})["pressure_free_gib"] = 20
        engine = self.engine.__class__(self.cfg, home=self.home, disk_free=lambda: 0)
        with patch("vacuum.engine._run_in_own_group", return_value=(0, _report(), "", False)) as run:
            engine._janitor_cache_reclaim({"disk_free_gb": 40.23}, "normal", dry_run=False)
        self.assertIn("--band=cheap", run.call_args.args[0], "a lowered floor moves the band with it")

    def test_the_watch_fires_pressure_at_the_same_floors_the_status_reports(self):
        """One resolver feeds the pressure trigger and the panel: at the
        shipped floors a watch sample of 60 GB free is a pressure hit and
        escalates.  Before, the trigger read only the resource_watch 25/15
        defaults, so the panel called 60 GB acute while no pressure run
        ever fired."""
        from vacuum.engine import VacuumEngine

        sample = {"disk_sample_ok": True, "sample_complete": True, "disk_free_gb": 60.0,
                  "swap_used_pct": 0.0, "swap_used_gb": 0.0, "load1": 0.0}
        runs = []

        def fake_run(self, trigger, pressure=False, band="cheap", dry_run=False):
            runs.append((trigger, band))
            rec = RunRecord("p", trigger, started_at=time.time())
            rec.finish()
            return rec

        with patch("vacuum.engine.sample_mac", return_value=sample), \
                patch.object(VacuumEngine, "run", fake_run):
            _record, hits, cleaned = self.engine.run_watch_tick({}, None)
        self.assertTrue(any(h["metric"] == "disk_free_gb" for h in hits), hits)
        self.assertTrue(cleaned)
        self.assertIn((TriggerKind.PRESSURE, "full"), runs)

    def test_the_watch_stays_quiet_above_the_floors(self):
        from vacuum.engine import VacuumEngine

        sample = {"disk_sample_ok": True, "sample_complete": True, "disk_free_gb": 90.0,
                  "swap_used_pct": 0.0, "swap_used_gb": 0.0, "load1": 0.0}

        def fake_run(self, trigger, pressure=False, band="cheap", dry_run=False):
            raise AssertionError("no pressure run above the floors")

        with patch("vacuum.engine.sample_mac", return_value=sample), \
                patch.object(VacuumEngine, "run", fake_run):
            _record, hits, cleaned = self.engine.run_watch_tick({}, None)
        self.assertEqual(hits, [])
        self.assertFalse(cleaned)

    def test_the_disk_reclaim_step_runs_even_under_extreme_load(self):
        """The load guard that opened this step is gone.  Skipping the disk reclaim
        because the host is loaded is a deadlock: the disk pressure that loads the
        host is exactly what the step exists to clear, so the step never ran on a
        host that needed it and the disk slid to 100% with every run reporting zero
        bytes freed.  Owner ruling 2026-10-02: pressure changes the SHAPE of the
        work, never its SCOPE."""
        self.fake_cleaner()
        with patch("vacuum.engine._run_in_own_group", return_value=(0, _report(), "", False)) as run:
            freed, _reason, status = self.engine._janitor_cache_reclaim({"disk_free_gb": 12.0}, "hard", dry_run=False)
        self.assertEqual((freed, status), (69_000_000, StepStatus.RAN))
        self.assertIn("--budget-sec=600", run.call_args.args[0])

    def test_the_janitor_reclaim_does_not_act_on_a_disk_sample_that_failed(self):
        """A df that failed leaves disk_free_gb at zero, and zero free is below
        every threshold.  Without the disk_sample_ok guard this runs a full
        cheap-band reclaim -- deleting app caches and agent state -- on a disk
        that is actually healthy."""
        self.fake_cleaner()
        with patch("vacuum.engine._run_in_own_group", return_value=(0, _report(), "", False)) as run:
            freed, reason, status = self.engine._janitor_cache_reclaim(
                {"disk_sample_ok": False, "disk_free_gb": 0.0}, "normal", dry_run=False
            )
        self.assertEqual((freed, status), (0, StepStatus.SKIPPED))
        self.assertIn("disk sample unavailable", reason)
        self.assertEqual(run.call_count, 0, "nothing is deleted on an unmeasured disk")

    def test_a_hard_mode_janitor_run_still_reclaims_the_disk(self):
        from unittest.mock import patch

        from vacuum.engine import VacuumEngine
        from vacuum.models import TriggerKind

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            cfg = load_config(home=home)
            cfg["hoghunter_clean"] = str(home / "hoghunter-clean")
            cfg["housekeeper_lock"] = str(home / ".housekeeper.lock")
            cfg.setdefault("janitor", {})["low_free_gib"] = 80
            for step_id in steps_for_trigger(cfg, "janitor"):
                cfg.setdefault("steps", {})[step_id] = {"enabled": False}
            cfg["steps"]["janitor_cache_reclaim"] = {"enabled": True}
            engine = VacuumEngine(cfg, home=home)
            with patch(
                "vacuum.engine.sample_mac",
                return_value={"disk_free_gb": 4.0, "swap_used_pct": 99.0, "swap_used_gb": 30.0, "load1": 400.0},
            ), patch("vacuum.engine.janitor_pressure_mode", return_value="hard"), patch.object(
                sys, "platform", "darwin"
            ), patch(
                "vacuum.engine.VacuumEngine._hoghunter_reclaim",
                return_value=(1234, "band=cheap", StepStatus.RAN),
            ):
                record = engine.run(TriggerKind.JANITOR)
        step = next(s for s in record.steps if s.step_id == "janitor_cache_reclaim")
        self.assertEqual(step.status, StepStatus.RAN)
        self.assertEqual(step.bytes_freed, 1234)


# The "cleaner" the chain test below starts: the real scripts/hoghunter-clean,
# loaded as a module and run through its own main(), the way the existing
# contract test loads it.  Only these change: lsof is the stub, with a short
# timeout and grace; Popen.kill and .terminate do nothing (an lsof stuck in the
# kernel ignores every signal); the probe for lsof already stuck on the host
# reads none, so this run reaches the stub; the band is fixed; and the scan is
# one candidate whose open-file check is the real tree_in_use on a sandbox
# folder, so no real rule runs and nothing is ever applied.
_CHAIN_HARNESS_BODY = r'''
import importlib.machinery
import importlib.util
import os
import subprocess
import sys

with open(PIDFILE, "a") as fh:
    fh.write("cleaner %d\n" % os.getpid())


class Unkillable(subprocess.Popen):
    def __init__(self, args, *rest, **kwargs):
        super().__init__(args, *rest, **kwargs)
        if list(args)[:1] == STUB[:1]:
            with open(PIDFILE, "a") as fh:
                fh.write("stub %d\n" % self.pid)

    def kill(self):
        pass

    def terminate(self):
        pass


subprocess.Popen = Unkillable
loader = importlib.machinery.SourceFileLoader("hoghunter_clean_chain", CLEANER)
spec = importlib.util.spec_from_loader(loader.name, loader)
cleaner = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = cleaner
loader.exec_module(cleaner)
real_abandonable = cleaner._run_abandonable


def lsof_is_the_stub(argv, timeout, grace=None, **kwargs):
    if list(argv)[:1] == ["/usr/sbin/lsof"]:
        argv, timeout = STUB, min(timeout, 1.0)
    return real_abandonable(argv, timeout, grace, **kwargs)


def scan(cats=None, skip=(), advance_cursor=False):
    held = cleaner.tree_in_use(SANDBOX)
    return [cleaner.Candidate("chain-test", SANDBOX, 1, "held open" if held else "not held",
                              tier="ask-first", op="report")]


def never_apply(candidate):
    raise AssertionError("the chain test applies nothing")


cleaner._run_abandonable = lsof_is_the_stub
cleaner.LSOF_ABANDON_GRACE_SEC = 0.5
cleaner._count_stuck_lsof = lambda: 0
cleaner.read_band = lambda: cleaner.Band(120.0, 50.0, 0.0, 1.0, False, cpu_idle_pct=90.0)
cleaner.scan = scan
cleaner.apply_candidate = never_apply
sys.exit(cleaner.main(sys.argv[1:]))
'''


def _ucomm(pid: int) -> str:
    """The name the kernel took from the executed file (what budget.py reads), or "" when the pid is gone."""
    row = subprocess.run(["ps", "-o", "ucomm=", "-p", str(pid)], capture_output=True, text=True, timeout=5)
    return row.stdout.strip() if row.returncode == 0 else ""


def _group_members(pgid: int) -> list[int]:
    rows = subprocess.run(["ps", "-axo", "pid=,pgid="], capture_output=True, text=True, timeout=5).stdout
    members = []
    for row in rows.splitlines():
        parts = row.split()
        if len(parts) == 2 and parts[1] == str(pgid) and parts[0].isdigit():
            members.append(int(parts[0]))
    return members


class TestStuckLsofChainOnRealProcesses(_EngineHome):
    """HH-258 end to end on real processes: the engine's own runner
    (_run_in_own_group, through _hoghunter_reclaim) starts a real cleaner
    process, the cleaner starts an lsof that never dies, and the cleaner's
    report must still reach the engine promptly.

    The risk is a leaked descriptor.  If the stuck lsof held the cleaner's
    stdout or stderr, the engine's read would never see the end of it and would
    sit out its whole hard stop, and the wedged report the alerts depend on
    would be lost.  Only lsof is faked: the stub is a long sleep whose
    executable is named lsof, the cleaner cannot signal it, and the engine's
    group SIGKILL passes it by, as SIGKILL passes by an lsof in uninterruptible
    wait."""

    # The engine's hard stop for this run, instead of the 780 s the real
    # budget and grace give, so a regression fails here by name.
    HARD_STOP_SEC = 30
    # The bound the run must finish under.  Measured at about 2 s.
    PROMPT_SEC = 15
    STUB_SECONDS = 300

    def _make_stub(self, folder: Path) -> tuple[str, list[str]]:
        """argv for a long-running process whose executable is named lsof.

        A copy of sleep is tried first.  Where sleep is a multi-call binary
        that runs only under its own name (uutils coreutils on newer Ubuntu), a
        copy of this Python interpreter stands in.  On macOS neither works: a
        copy of /bin/sleep, a platform binary, is killed at exec, and a copy of
        a framework Python exits or shows as Python, so a tiny sleeper is
        compiled with cc when a C compiler is installed.  Each shape must still
        be running after a moment and show as lsof in ps, or the next is tried.
        With none left the test is skipped with the reason and the platform,
        except on macOS with a compiler, where it fails: the chain proof must
        not vanish from the platform the wedge happens on."""
        sleep = shutil.which("sleep") or next(
            (p for p in ("/bin/sleep", "/usr/bin/sleep") if os.path.isfile(p)), None)
        shapes = []
        tried = []
        if sleep is None:
            tried.append("no sleep binary found")
        else:
            shapes.append(("a copy of sleep", os.path.realpath(sleep), [str(self.STUB_SECONDS)]))
        shapes.append(("a copy of the Python interpreter", os.path.realpath(sys.executable),
                       ["-I", "-S", "-c", "import time; time.sleep(%d)" % self.STUB_SECONDS]))
        cc = self._c_compiler()
        if cc is None:
            tried.append("no C compiler to build a sleeper")
        else:
            shapes.append(("a compiled sleeper", None, []))
        for index, (label, source, args) in enumerate(shapes):
            stub = folder / ("stub-%d" % index) / "lsof"
            stub.parent.mkdir()
            try:
                if source is None:
                    code = stub.parent / "sleeper.c"
                    code.write_text("#include <unistd.h>\nint main(void) { sleep(%d); return 0; }\n"
                                    % self.STUB_SECONDS, encoding="utf-8")
                    built = subprocess.run([*cc, "-o", str(stub), str(code)], capture_output=True,
                                           text=True, timeout=120)
                    if built.returncode != 0:
                        tried.append("%s: cc exited %d (%s)" % (label, built.returncode,
                                                                 " ".join(built.stderr.split())[:120]))
                        continue
                else:
                    # Bytes and mode only: copy2 would also copy file flags,
                    # which a normal user cannot set on a copy of a system binary.
                    shutil.copyfile(source, stub)
                    os.chmod(stub, 0o755)
            except (OSError, subprocess.TimeoutExpired) as exc:
                tried.append("%s: %s" % (label, type(exc).__name__))
                continue
            argv = [str(stub), *args]
            probe = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                     stderr=subprocess.DEVNULL)
            try:
                time.sleep(0.3)
                alive = probe.poll() is None
                name = _ucomm(probe.pid) if alive else ""
            finally:
                probe.kill()
                probe.wait()
            if alive and name == "lsof":
                return label, argv
            tried.append("%s: %s" % (label, "shows as %r" % name if alive else "exited"))
        why = "no stub on %s runs as a long-lived lsof: %s" % (sys.platform, "; ".join(tried))
        if sys.platform == "darwin" and cc is not None:
            self.fail(why)
        self.skipTest(why)

    @staticmethod
    def _c_compiler():
        """The argv that runs a C compiler to build the sleeper with, or None.

        On macOS /usr/bin/cc is a shim that offers to install the developer
        tools when they are missing, so xcode-select and xcrun are asked first,
        neither of which offers anything.  The compiler then runs through
        xcrun, which hands it the SDK; the toolchain's own cc, run directly
        from a Python that did not come through xcrun, finds no headers."""
        if sys.platform != "darwin":
            cc = shutil.which("cc")
            return [cc] if cc else None
        try:
            selected = subprocess.run(["/usr/bin/xcode-select", "-p"], capture_output=True, text=True, timeout=20)
            if selected.returncode != 0:
                return None
            found = subprocess.run(["/usr/bin/xcrun", "--find", "cc"], capture_output=True, text=True, timeout=60)
        except (OSError, subprocess.TimeoutExpired):
            return None
        if found.returncode != 0 or not os.path.isfile(found.stdout.strip()):
            return None
        return ["/usr/bin/xcrun", "cc"]

    def test_a_stuck_lsof_under_a_real_cleaner_cannot_cost_the_engine_its_report(self):
        from vacuum import engine as engine_mod
        work = _vacuum_budget
        folder = Path(tempfile.mkdtemp(prefix="hhchain-"))
        self.addCleanup(shutil.rmtree, str(folder), True)
        label, stub = self._make_stub(folder)
        pidfile = folder / "pids"
        sandbox = folder / "sandbox"
        sandbox.mkdir()
        real_kill, real_killpg = os.kill, os.killpg

        def pids(kind: str) -> list[int]:
            try:
                rows = pidfile.read_text(encoding="utf-8").split("\n")
            except OSError:
                return []
            return [int(r.split()[1]) for r in rows if r.startswith(kind + " ")]

        def kill_stubs() -> None:
            # Always, by pid, even when the test failed, and only while the pid
            # is still the stub.
            for pid in pids("stub"):
                if _ucomm(pid) == "lsof":
                    try:
                        real_kill(pid, signal.SIGKILL)
                    except (ProcessLookupError, PermissionError):
                        pass

        self.addCleanup(kill_stubs)

        class SigkillPassesTheStubBy:
            """budget.py's os, except that SIGKILL to a group reaches every
            member but the stub, as SIGKILL cannot end an lsof stuck in the
            kernel.  A hung cleaner is still really killed."""

            def __getattr__(self, name):
                return getattr(os, name)

            def killpg(self, pgid, sig):
                stubs = set(pids("stub"))
                members = _group_members(pgid)
                if sig != signal.SIGKILL or not stubs & set(members):
                    return real_killpg(pgid, sig)
                for pid in members:
                    if pid not in stubs:
                        try:
                            real_kill(pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass

        harness = folder / "harness.py"
        harness.write_text("CLEANER = %r\nSTUB = %r\nPIDFILE = %r\nSANDBOX = %r\n%s" % (
            str(REPO / "scripts" / "hoghunter-clean"), stub, str(pidfile), str(sandbox),
            _CHAIN_HARNESS_BODY), encoding="utf-8")
        launcher = folder / "hoghunter-clean"
        launcher.write_text('#!/bin/sh\nexec %s %s "$@"\n' % (shlex.quote(sys.executable), shlex.quote(str(harness))),
                            encoding="utf-8")
        launcher.chmod(0o755)
        self.cfg["hoghunter_clean"] = str(launcher)

        real_runner = engine_mod._run_in_own_group
        seen = {}

        def runner(cmd, timeout):
            seen["cmd"], seen["timeout"] = cmd, timeout
            started = time.monotonic()
            seen["result"] = real_runner(cmd, timeout)
            seen["elapsed"] = time.monotonic() - started
            return seen["result"]

        children = {}
        with patch.object(self.engine, "_reclaim_budget", return_value=10), \
             patch.object(engine_mod, "_RECLAIM_GRACE_SECONDS", self.HARD_STOP_SEC - 10), \
             patch.object(engine_mod, "_run_in_own_group", runner), \
             patch.object(work, "os", SigkillPassesTheStubBy()), \
             patch.object(work, "_shutdown", False), \
             patch.object(work, "_children", children):
            try:
                freed, reason, status = self.engine._hoghunter_reclaim("cheap")
            except Exception as exc:  # noqa: BLE001 -- named, so a regression reads as what it is
                self.fail("the engine lost the cleaner's report to %s: %s" % (type(exc).__name__, exc))
            self.assertEqual(children, {}, "the engine still holds the cleaner's group")

        self.assertEqual(seen["timeout"], self.HARD_STOP_SEC)
        code, out, err, timed_out = seen["result"]
        self.assertFalse(timed_out, "the engine sat out its %ss hard stop: the cleaner hung on the stuck lsof, "
                                    "or the stuck lsof held the cleaner's output open (stderr tail %r)"
                         % (self.HARD_STOP_SEC, err[-300:]))
        self.assertEqual(code, 0, err[-600:])
        self.assertLess(seen["elapsed"], self.PROMPT_SEC,
                        "the report took %.1fs to come back (stub: %s)" % (seen["elapsed"], label))
        report = json.loads(out)
        self.assertIs(report["lsof_wedged"], True, report)
        self.assertIs(report["lsof_probed"], True, report)
        self.assertIs(report["lsof_answered"], False, report)
        self.assertGreaterEqual(report["stuck_lsof"], 1, report)
        self.assertEqual([c["reason"] for c in report["candidates"]], ["held open"],
                         "a look that did not happen is not an empty room")
        self.assertEqual((freed, status), (0, StepStatus.RAN), reason)
        self.assertTrue(reason.startswith("open-file checks were unavailable because lsof is stuck"), reason)
        self.assertEqual(self.engine._step_stuck_lsof, report["stuck_lsof"])

        # The stub outlived the cleaner, in the cleaner's group, as a stuck lsof
        # does, and the group still counts as stopped.  An empty group would
        # count as stopped too, so the stub is shown to be there first.
        [cleaner_pid], [stub_pid] = pids("cleaner"), pids("stub")
        self.assertEqual(_ucomm(stub_pid), "lsof", "the stub is still running")
        self.assertEqual(os.getpgid(stub_pid), cleaner_pid, "the stub is in the cleaner's group")
        with self.assertRaises(ProcessLookupError, msg="the cleaner itself exited"):
            os.kill(cleaner_pid, 0)
        self.assertTrue(work.group_stopped(cleaner_pid), "a group whose only live member is lsof is stopped")


class TestMaintenanceTimingAndIncomplete(_EngineHome):
    SAMPLE = {"disk_sample_ok": True, "disk_free_gb": 8.0, "load1": 0, "swap_used_pct": 0}

    def test_planning_and_both_checkpoints_count_once_including_failure(self):
        from vacuum.engine import VacuumEngine
        for failed in (False, True):
            with self.subTest(failed=failed):
                now = [0.0]
                def advance(seconds):
                    now[0] += seconds
                def checkpoint(record):
                    advance(2)
                def plan(*args, **kwargs):
                    advance(7)
                    if failed:
                        raise ValueError("invalid synthetic plan")
                    return janitor.RetirePlan(ok=True)
                def dispatch(*args, **kwargs):
                    advance(3)
                    return 100, "synthetic apply", StepStatus.RAN
                engine = VacuumEngine(self.cfg, home=self.home, monotonic=lambda: now[0], on_step=checkpoint)
                with patch("vacuum.engine.sample_mac", return_value=self.SAMPLE), \
                     patch("vacuum.engine.plan_retire_worktrees", side_effect=plan), \
                     patch.object(engine, "_dispatch", side_effect=dispatch):
                    record = engine.run_single_step("janitor_worktree_retire")
                self.assertEqual(len(record.steps), 1)
                step = record.steps[0]
                self.assertEqual(step.duration_ms, 11000 if failed else 14000)
                self.assertEqual(record.overhead_duration_ms, 0)
                self.assertEqual((record.current_step, record.current_target), ("", ""))
                self.assertEqual(step.status, StepStatus.FAILED if failed else StepStatus.RAN)

    def test_outside_sampling_is_measured_as_overhead(self):
        from vacuum.engine import VacuumEngine
        now = [0.0]
        def sample():
            now[0] += 5
            return self.SAMPLE
        def dispatch(*args):
            now[0] += 3
            return 0, "no eligible files", StepStatus.RAN
        engine = VacuumEngine(self.cfg, home=self.home, monotonic=lambda: now[0])
        with patch("vacuum.engine.sample_mac", side_effect=sample), patch.object(engine, "_dispatch", side_effect=dispatch):
            record = engine.run_single_step("pm2_logs")
        self.assertEqual(record.steps[0].duration_ms, 3000)
        self.assertEqual(record.overhead_duration_ms, 5000)

    def test_backwards_monotonic_clock_is_not_hidden_by_overhead_clamp(self):
        self.engine._monotonic = lambda: 1
        record = RunRecord("r", TriggerKind.JANITOR, started_at=1)
        with self.assertRaisesRegex(ValueError, "clock moved backwards"):
            self.engine._finish_record(record, 2)
        self.assertEqual(record.ended_at, 0)

    def test_truncated_scans_retain_work_but_never_report_complete(self):
        self.fake_cleaner()
        for count, freed in ((0, 0), (2, 4096)):
            with self.subTest(count=count):
                report = _report(applied_count=count, actionable_count=count, applied_bytes=freed,
                                 scan_truncated=True, budget_exhausted=True, remaining_count=0)
                with patch.object(sys, "platform", "darwin"), \
                     patch("vacuum.engine.sample_mac", return_value=self.SAMPLE), \
                     patch("vacuum.engine._run_in_own_group", return_value=(0, report, "", False)):
                    record = self.engine.run_single_step("hoghunter_reclaim")
                step = record.steps[0]
                self.assertEqual((record.outcome, record.exit_code, record.bytes_freed), ("partial", 0, freed))
                self.assertEqual(step.status, StepStatus.RAN)
                self.assertTrue(step.incomplete)
                self.assertIn(f"removed {count} of", step.reason)
                self.assertIn("unscanned remainder unknown", step.reason)
                self.assertIn("0 discovered candidates", step.reason)
                self.assertIn("incomplete (hoghunter_reclaim)", record.summary)
                again = RunRecord.from_dict(json.loads(json.dumps(record.as_dict())))
                self.assertTrue(again.steps[0].incomplete)
                self.assertEqual(again.overhead_duration_ms, record.overhead_duration_ms)

    def test_actual_cleaner_json_flags_and_observed_delta_feed_partial_outcome(self):
        # Exercise the actual producer/consumer contract from merged main;
        # all discovery, observations and apply are synthetic, with no scan.
        import importlib.machinery
        import importlib.util
        loader = importlib.machinery.SourceFileLoader("hh208_cleaner_contract", str(REPO / "scripts/hoghunter-clean"))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        cleaner = importlib.util.module_from_spec(spec)
        with patch.dict(sys.modules, {spec.name: cleaner}):
            loader.exec_module(cleaner)
        candidate = cleaner.Candidate("synthetic", str(self.home / "synthetic"), 9_000_000_000, "synthetic")
        def scan(*args, skip=(), advance_cursor=False):
            # The engine's scan() takes advance_cursor so only a clean run
            # moves the scan cursor.  The stub replaces scan() wholesale, so it
            # has to accept the same call shape the engine makes.
            cleaner._SCAN_BUDGET_EXHAUSTED = True
            return [candidate]
        def apply(item):
            item.applied = True
        before = cleaner.Band(8, 99, 0, 0, False, cpu_idle_pct=100)
        after = cleaner.Band(8.25, 99, 0, 0, False, cpu_idle_pct=100)
        output = io.StringIO()
        with patch.object(cleaner, "scan", side_effect=scan), \
             patch.object(cleaner, "apply_candidate", side_effect=apply), \
             patch.object(cleaner, "read_band", side_effect=[before, after]), \
             patch.object(cleaner, "budget_left", return_value=600), \
             patch.object(cleaner.shutil, "which", return_value=None), \
             contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(cleaner.main(["--clean", "--json", "--budget-sec=600"]), 0)
        produced = json.loads(output.getvalue())
        self.assertEqual((produced["scan_truncated"], produced["budget_exhausted"], produced["budget_spent"]),
                         (True, True, False))
        self.assertEqual(produced["remaining_count"], 0)
        self.assertEqual(produced["applied_bytes"], 9_000_000_000)
        self.assertEqual(produced["disk_free_delta_gb"], 0.25)
        self.fake_cleaner()
        with patch.object(sys, "platform", "darwin"), \
             patch("vacuum.engine.sample_mac", return_value=self.SAMPLE), \
             patch("vacuum.engine._run_in_own_group", return_value=(0, output.getvalue(), "", False)):
            record = self.engine.run_single_step("hoghunter_reclaim")
        self.assertEqual(record.outcome, "partial")
        self.assertEqual(record.bytes_freed, 268_435_456)
        self.assertTrue(record.steps[0].incomplete)
        self.assertIn("1 step(s) incomplete", record.summary)

    def test_mixed_failure_and_incomplete_keep_failure_and_byte_evidence(self):
        record = RunRecord("r", TriggerKind.FULL, started_at=1, steps=[
            StepResult("reclaim", "Reclaim", StepStatus.RAN, bytes_freed=1024, incomplete=True),
            StepResult("other", "Other", StepStatus.FAILED, reason="synthetic refusal")])
        record.finish()
        self.assertEqual((record.outcome, record.exit_code, record.bytes_freed), ("partial", 0, 1024))
        self.assertIn("failed (other)", record.summary)
        self.assertIn("incomplete (reclaim)", record.summary)
        record.steps[0] = StepResult("resource_sample", "Sample", StepStatus.RAN, incomplete=True)
        record.finish()
        self.assertEqual((record.outcome, record.exit_code), ("failed", 1))

    def test_old_records_default_to_complete_and_unknown_overhead(self):
        record = RunRecord.from_dict({"run_id": "old", "trigger": "janitor", "started_at": 1,
                                      "steps": [{"step_id": "old", "status": "ran"}]})
        self.assertFalse(record.steps[0].incomplete)
        self.assertIsNone(record.overhead_duration_ms)
        self.assertEqual(record.outcome, "ok")

    def test_incomplete_host_observation_is_visible_without_fabricated_pressure(self):
        sample = {**self.SAMPLE, "sample_complete": False, "disk_sample_ok": False}
        with patch("vacuum.engine.sample_mac", return_value=sample):
            record, hits, cleaned = self.engine.run_watch_tick({}, None)
        self.assertEqual(hits, [])
        self.assertFalse(cleaned)
        self.assertEqual(record.outcome, "partial")
        self.assertTrue(record.steps[0].incomplete)
        self.assertIn("unknown", record.steps[0].reason)

    def test_watch_sample_is_inside_lock_and_counted_once_as_overhead(self):
        from vacuum.engine import VacuumEngine
        now = [0.0]
        def sample():
            self.assertTrue(self.engine.lock_path.is_dir())
            now[0] += 4
            return {**self.SAMPLE, "disk_free_gb": 100}
        self.engine = VacuumEngine(self.cfg, home=self.home, monotonic=lambda: now[0])
        with patch("vacuum.engine.sample_mac", side_effect=sample):
            record, hits, cleaned = self.engine.run_watch_tick({}, None)
        self.assertEqual(record.overhead_duration_ms, 4000)
        self.assertEqual(sum(s.duration_ms for s in record.steps), 0)
        self.assertEqual((hits, cleaned, record.outcome), ([], False, "ok"))

    def test_watch_lock_skip_never_starts_probe_or_advances_cooldown(self):
        from vacuum.lock import HousekeeperLock
        from vacuum.scheduler import run_skipped_for_lock
        state = {"last_clean_at": 100}
        with HousekeeperLock(self.engine.lock_path):
            # Emulate a peer rather than the holder's re-entrant child.
            with patch.dict(os.environ, {"HOUSEKEEPER_LOCK_OWNER": "0"}), \
                 patch("vacuum.engine.sample_mac") as sample:
                record, hits, cleaned = self.engine.run_watch_tick(state, None)
        sample.assert_not_called()
        self.assertTrue(run_skipped_for_lock(record))
        self.assertEqual((hits, cleaned, state), ([], False, {"last_clean_at": 100}))

    def test_nested_watch_observations_merge_once_and_preserve_each_phase(self):
        for step_id in self.cfg["steps"]:
            self.cfg["steps"][step_id] = {"enabled": step_id == "hoghunter_reclaim"}
        for initial_complete in (False, True):
            for after_disk_ok, after_complete in ((False, False), (True, False), (True, True)):
                with self.subTest(initial_complete=initial_complete, after_disk_ok=after_disk_ok,
                                  after_complete=after_complete):
                    before = {**self.SAMPLE, "sample_complete": initial_complete}
                    nested = {**self.SAMPLE, "sample_complete": False}
                    after = {**self.SAMPLE, "sample_complete": after_complete,
                             "disk_sample_ok": after_disk_ok, "disk_free_gb": 9 if after_disk_ok else 0}
                    state = {}
                    with patch("vacuum.engine.sample_mac", side_effect=[before, nested, after]), \
                         patch.object(self.engine, "_dispatch", return_value=(512, "synthetic applied work", StepStatus.RAN)):
                        record, hits, cleaned = self.engine.run_watch_tick(state, None)
                    probes = [s for s in record.steps if s.step_id == "resource_sample"]
                    self.assertEqual(len(probes), 1)
                    self.assertEqual(len(record.steps), 2)
                    self.assertTrue(probes[0].incomplete)
                    for phase in ("watch check", "cleanup preflight", "after cleanup"):
                        self.assertEqual(probes[0].reason.count(phase + ":"), 1)
                    self.assertIn("threshold hit", probes[0].reason)
                    self.assertIn("after cleanup: host observation " + ("complete" if after_complete else "incomplete")
                                  + "; disk reading " + ("available" if after_disk_ok else "unknown"), probes[0].reason)
                    self.assertEqual(state["prev_disk_free_gb"], 9 if after_disk_ok else before["disk_free_gb"])
                    self.assertTrue(hits)
                    self.assertTrue(cleaned)
                    self.assertEqual((record.outcome, record.exit_code, record.bytes_freed), ("partial", 0, 512))
                    self.assertIn("1 step(s) incomplete (resource_sample)", record.summary)

    def test_complete_scan_with_failed_deletes_preserves_partial_and_failed_rules(self):
        self.fake_cleaner()
        for applied, expected_status, expected_outcome, expected_exit in (
                (2, StepStatus.RAN, "partial", 0), (0, StepStatus.FAILED, "failed", 1)):
            with self.subTest(applied=applied):
                report = _report(applied_count=applied, actionable_count=applied + 3, failed_count=3,
                                 applied_bytes=1024 if applied else 0, scan_truncated=False, budget_exhausted=False)
                with patch.object(sys, "platform", "darwin"), \
                     patch("vacuum.engine.sample_mac", return_value=self.SAMPLE), \
                     patch("vacuum.engine._run_in_own_group", return_value=(0, report, "", False)):
                    record = self.engine.run_single_step("hoghunter_reclaim")
                self.assertEqual((record.outcome, record.exit_code), (expected_outcome, expected_exit))
                self.assertEqual(record.bytes_freed, 1024 if applied else 0)
                self.assertEqual(record.steps[0].status, expected_status)
                self.assertTrue(record.steps[0].incomplete, "cleanup incomplete is broader than scan incomplete")
                self.assertIn("3 could not be removed", record.steps[0].reason)
                self.assertNotIn("scan incomplete", record.steps[0].reason)


class TestPressureProbeBudget(unittest.TestCase):
    def test_probe_clamps_to_remaining_shared_deadline_and_uses_owned_runner(self):
        from vacuum import budget, pressure
        now = [0.0]
        deadline = budget.WorkBudget(3, lambda: now[0])
        # run_process is the real owned runner; only its actual spawn is mocked.
        proc = Mock(pid=123, returncode=0)
        proc.communicate.return_value = ("ok", "")
        with budget.scope(deadline), patch.object(pressure.sys, "platform", "darwin"), \
             patch.object(budget, "spawn", return_value=proc), patch.object(budget, "unregister"):
            self.assertEqual(pressure._run(["synthetic"]), "ok")
            proc.communicate.assert_called_once_with(timeout=3)
            now[0] = 4
            self.assertEqual(pressure._run(["synthetic"]), "")
            self.assertEqual(proc.communicate.call_count, 1)

    def test_expired_probe_sample_reports_missing_observations(self):
        from vacuum import budget, pressure
        deadline = budget.WorkBudget(0)
        with budget.scope(deadline), patch.object(pressure.sys, "platform", "darwin"), \
             patch.object(budget, "spawn") as spawn:
            sample = pressure.sample_mac()
        spawn.assert_not_called()
        self.assertFalse(sample["sample_complete"])
        self.assertFalse(sample["disk_sample_ok"])

    def test_unavailable_probe_is_a_missing_observation(self):
        from vacuum import budget, pressure
        with patch.object(pressure.sys, "platform", "darwin"), \
             patch.object(budget, "run_process", side_effect=PermissionError("synthetic refusal")):
            sample = pressure.sample_mac()
        self.assertFalse(sample["sample_complete"])
        self.assertFalse(sample["disk_sample_ok"])

    def test_malformed_disk_sample_is_unknown_instead_of_zero_free_pressure(self):
        from vacuum import pressure
        df = "Filesystem 1024-blocks Used Available Capacity Mounted\n/dev/disk 100 20 invalid 20% /\n"
        with patch.object(pressure.sys, "platform", "darwin"), \
             patch.object(pressure, "_run", side_effect=[df, "total = 0M used = 0M", "load averages: 1 2 3"]):
            sample = pressure.sample_mac()
        self.assertFalse(sample["disk_sample_ok"])
        self.assertFalse(sample["sample_complete"])
        self.assertEqual(evaluate_hits(sample, None, {}), [])


class TestCleanMyMacStep(_EngineHome):
    """The CleanMyMac CLI step is opt-in, invoke-only, and never required:
    off until the owner turns it on, a skip when the CLI is absent, and a
    failure with the tail when a sweep exits non-zero."""

    def engine_with(self, runner):
        from vacuum.engine import VacuumEngine

        return VacuumEngine(self.cfg, home=self.home, runner=runner)

    @staticmethod
    def ok_runner(argv, **kwargs):
        return subprocess.CompletedProcess(argv, 0, stdout="done\n", stderr="")

    def test_off_by_default_and_full_only_when_enabled(self):
        from vacuum.config import STEP_CATALOG, step_enabled, steps_for_trigger

        self.assertIn("cleanmymac_cli", STEP_CATALOG)
        self.assertEqual(STEP_CATALOG["cleanmymac_cli"]["triggers"], ["full"])
        fresh = load_config(home=self.home)
        self.assertFalse(step_enabled(fresh, "cleanmymac_cli"))
        self.assertNotIn("cleanmymac_cli", steps_for_trigger(fresh, "full"))
        fresh.setdefault("steps", {})["cleanmymac_cli"] = {"enabled": True}
        self.assertTrue(step_enabled(fresh, "cleanmymac_cli"))
        self.assertIn("cleanmymac_cli", steps_for_trigger(fresh, "full"))
        self.assertNotIn("cleanmymac_cli", steps_for_trigger(fresh, "janitor"))

    def test_missing_cli_is_a_skip(self):
        engine = self.engine_with(self.ok_runner)
        with patch("vacuum.engine.shutil.which", return_value=None):
            with patch.object(sys, "platform", "darwin"):
                _freed, reason, status = engine._cleanmymac_cli()
        self.assertEqual(status, StepStatus.SKIPPED)
        self.assertIn("not installed", reason)

    def test_success_runs_both_sweeps(self):
        seen = []

        def fake(argv, **kwargs):
            seen.append(list(argv))
            return subprocess.CompletedProcess(argv, 0, stdout="done\n", stderr="")

        engine = self.engine_with(fake)
        with patch("vacuum.engine.shutil.which", return_value="/opt/homebrew/bin/cleanmymac"):
            with patch.object(sys, "platform", "darwin"):
                freed, reason, status = engine._cleanmymac_cli()
        self.assertEqual((freed, status), (0, StepStatus.RAN))
        self.assertEqual(seen, [
            ["cleanmymac", "clean", "junk", "--force"],
            ["cleanmymac", "optimize", "purgeable"],
        ])
        self.assertIn("clean junk --force", reason)

    def test_connected_cli_picked_in_settings_is_the_one_run(self):
        """Settings > Maintenance writes the picked installation to tool_paths; the step runs that file.  A
        relative or non-executable pick is ignored and PATH decides, as before."""
        seen = []

        def fake(argv, **kwargs):
            seen.append(list(argv))
            return subprocess.CompletedProcess(argv, 0, stdout="done\n", stderr="")

        picked = self.home / "bin" / "CleanMyMac_5_CLI"
        picked.parent.mkdir(parents=True)
        picked.write_text("#!/bin/sh\n", encoding="utf-8")
        picked.chmod(0o755)
        self.cfg["tool_paths"] = {"cleanmymac": str(picked)}
        with patch("vacuum.engine.shutil.which", return_value=None):
            with patch.object(sys, "platform", "darwin"):
                _freed, _reason, status = self.engine_with(fake)._cleanmymac_cli()
        self.assertEqual(status, StepStatus.RAN)
        self.assertEqual([argv[0] for argv in seen], [str(picked), str(picked)])

        picked.chmod(0o644)
        for bad in (str(picked), "bin/CleanMyMac_5_CLI"):
            self.cfg["tool_paths"] = {"cleanmymac": bad}
            with patch("vacuum.engine.shutil.which", return_value=None):
                with patch.object(sys, "platform", "darwin"):
                    _freed, reason, status = self.engine_with(fake)._cleanmymac_cli()
            self.assertEqual(status, StepStatus.SKIPPED, bad)
            self.assertIn("not installed", reason)

    def test_nonzero_exit_fails_with_the_tail(self):
        def fake(argv, **kwargs):
            return subprocess.CompletedProcess(argv, 2, stdout="", stderr="line one\nboom\n")

        engine = self.engine_with(fake)
        with patch("vacuum.engine.shutil.which", return_value="/opt/homebrew/bin/cleanmymac"):
            with patch.object(sys, "platform", "darwin"):
                _freed, reason, status = engine._cleanmymac_cli()
        self.assertEqual(status, StepStatus.FAILED)
        self.assertIn("boom", reason)

    def test_never_runs_anything_real(self):
        """No test may launch the real CLI: with no `cleanmymac` on PATH the
        step skips before any runner is touched, and dry runs skip too."""
        from vacuum.engine import VacuumEngine

        engine = VacuumEngine(self.cfg, home=self.home, runner=Mock(side_effect=AssertionError("must not run")))
        with patch("vacuum.engine.shutil.which", return_value=None):
            with patch.object(sys, "platform", "darwin"):
                _freed, _reason, status = engine._cleanmymac_cli()
        self.assertEqual(status, StepStatus.SKIPPED)
        self.cfg.setdefault("steps", {})["cleanmymac_cli"] = {"enabled": True}
        with patch.object(sys, "platform", "darwin"):
            _freed, reason, status = self.engine._dispatch("cleanmymac_cli", False, "cheap", {}, "normal", dry_run=True)
        self.assertEqual(status, StepStatus.SKIPPED)
        self.assertIn("dry run", reason)


class TestStepReasonsArePlural(_EngineHome):
    """The Robotic Vacuum shows each step's reason to a person.  It read "1 threshold hit(s)", "removed 1 of 1
    item(s)" and "truncated 0 log(s)"; each count now takes the right form of its noun."""

    def test_the_helper_picks_the_form_by_the_count(self):
        from vacuum.engine import _plural

        self.assertEqual([_plural(n, "log") for n in (0, 1, 2)], ["0 logs", "1 log", "2 logs"])
        self.assertEqual(_plural(1, "stale temp db"), "1 stale temp db")
        self.assertEqual(_plural(3, "stale temp db"), "3 stale temp dbs")
        self.assertEqual(_plural(2, "entry", "entries"), "2 entries")
        self.assertEqual(_plural(1, "entry", "entries"), "1 entry")

    def test_no_step_reason_hedges_the_plural_in_parentheses(self):
        source = (REPO / "scripts" / "vacuum" / "engine.py").read_text(encoding="utf-8")
        self.assertEqual(re.findall(r"\w\(s\)", source), [])

    def test_the_resource_check_counts_its_threshold_hits(self):
        for hits, expected in (
            ([], "within limits"),
            ([{"metric": "disk_free_gb"}], "1 threshold hit"),
            ([{"metric": "disk_free_gb"}, {"metric": "swap_used_pct"}], "2 threshold hits"),
        ):
            with patch("vacuum.engine.sample_mac", return_value={"disk_free_gb": 8.0}), patch(
                "vacuum.engine.evaluate_hits", return_value=hits
            ):
                # A clean ran a moment ago, so a hit is counted and nothing is cleaned.
                record, _hits, cleaned = self.engine.run_watch_tick({"last_clean_at": time.time()}, None)
            self.assertFalse(cleaned)
            self.assertTrue(record.steps[0].reason.endswith("; " + expected), record.steps[0].reason)

    def test_the_cleaner_reports_its_item_count_in_the_right_form(self):
        self.fake_cleaner()
        for applied, total, expected in (
            (1, 1, "band=cheap: removed 1 of 1 item, "),
            (0, 3, "band=cheap: removed 0 of 3 items, "),
            (0, 0, "band=cheap: removed 0 of 0 items, "),
        ):
            result = (0, _report(applied_count=applied, actionable_count=total, applied_bytes=0), "", False)
            with patch("vacuum.engine._run_in_own_group", return_value=result):
                _freed, reason, _status = self.engine._hoghunter_reclaim("cheap")
            self.assertTrue(reason.startswith(expected), reason)

    def test_the_pm2_log_step_counts_in_the_right_form(self):
        self.assertEqual(self.engine._pm2_logs()[1], "truncated 0 logs in place")

    def test_the_other_counted_steps(self):
        stamp = time.time() - 30 * 86400
        brain = self.home / ".gemini/antigravity/brain"
        for count, expected in ((1, "pruned 1 folder"), (2, "pruned 2 folders")):
            for child in brain.glob("*") if brain.exists() else []:
                shutil.rmtree(child)
            for n in range(count):
                old = brain / f"old{n}"
                old.mkdir(parents=True)
                os.utime(old, (stamp, stamp))
            self.assertEqual(self.engine._antigravity_brain()[1], expected)


class TestRunInOwnGroup(unittest.TestCase):
    def test_normal_exit_returns_code_and_output(self):
        from vacuum.engine import _run_in_own_group

        code, out, err, timed_out = _run_in_own_group(
            [sys.executable, "-c", "import sys; print('out'); print('err', file=sys.stderr); sys.exit(3)"], 30
        )
        self.assertEqual((code, out.strip(), err.strip(), timed_out), (3, "out", "err", False))

    def test_a_timeout_kills_the_child_and_everything_it_started(self):
        from vacuum.engine import _run_in_own_group

        script = (
            "import subprocess, sys, time\n"
            "child = subprocess.Popen(['sleep', '60'])\n"
            "print(child.pid, flush=True)\n"
            "time.sleep(60)\n"
        )
        started = time.time()
        code, out, _err, timed_out = _run_in_own_group([sys.executable, "-c", script], 2)
        self.assertTrue(timed_out)
        self.assertLess(time.time() - started, 30)
        grandchild = int(out.split()[0])

        def alive(pid: int) -> bool:
            # kill(pid, 0) succeeds on a zombie, which a container without an init never reaps.
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return False
            try:
                with open(f"/proc/{pid}/stat", encoding="utf-8") as fh:
                    return fh.read().rsplit(")", 1)[1].split()[0] != "Z"
            except (OSError, IndexError):
                return True

        for _ in range(50):
            if not alive(grandchild):
                break
            time.sleep(0.1)
        else:
            os.kill(grandchild, signal.SIGKILL)
            self.fail("the grandchild outlived its killed parent")


class TestRunInOwnGroupErrors(unittest.TestCase):
    def test_an_error_while_waiting_kills_the_group_and_is_raised(self):
        """Not reported as a budget overrun, and the child and its helpers do not outlive the failed wait."""
        from vacuum.engine import _run_in_own_group

        proc = Mock()
        proc.pid = 4242
        proc.communicate.side_effect = [OSError(errno.EIO, "Input/output error"), ("", "")]
        with patch("vacuum.engine.subprocess.Popen", return_value=proc), patch("vacuum.engine.os.killpg") as killpg, patch("vacuum.budget.group_stopped", return_value=True):
            with self.assertRaises(OSError):
                _run_in_own_group(["/bin/true"], 5)
        self.assertIn(unittest.mock.call(4242, signal.SIGKILL), killpg.call_args_list)

    def test_a_missing_group_is_reaped_without_a_second_pipe_read(self):
        from vacuum.engine import _run_in_own_group

        proc = Mock()
        proc.pid = 4242
        proc.communicate.side_effect = subprocess.TimeoutExpired("x", 1, output=b"partial")
        with patch("vacuum.engine.subprocess.Popen", return_value=proc), patch(
            "vacuum.engine.os.killpg", side_effect=ProcessLookupError
        ):
            code, out, _err, timed_out = _run_in_own_group(["/bin/true"], 1)
        proc.wait.assert_called_once_with(timeout=5)
        self.assertEqual((code, out, timed_out), (-1, "partial", True))

    def test_timeout_does_not_retry_a_broken_pipe_read_or_leave_registry(self):
        from vacuum import budget
        from vacuum.engine import _run_in_own_group
        for read_error in (OSError(errno.EIO, "read failed"), ValueError("closed pipe")):
            proc = Mock()
            proc.pid = 4242
            proc.communicate.side_effect = [subprocess.TimeoutExpired("x", 1, output=b"partial"), read_error]
            with patch("vacuum.engine.subprocess.Popen", return_value=proc), \
                 patch("vacuum.engine.os.killpg"), \
                 patch("vacuum.budget.group_stopped", return_value=True):
                code, out, _err, timed_out = _run_in_own_group(["unused"], 1)
            self.assertEqual((code, out, timed_out), (-1, "partial", True))
            proc.communicate.assert_called_once_with(timeout=1)
            proc.wait.assert_called_once_with(timeout=5)
            self.assertNotIn(proc.pid, budget._children)



class TestSpotlightStep(_EngineHome):
    def setUp(self) -> None:
        super().setUp()
        self.pipe = self.home / "Library/Metadata/CoreSpotlight/DocumentProcessing/PipelineStorage"
        (self.pipe / "store-a" / "Journals").mkdir(parents=True)
        (self.pipe / "store-a" / "Journals" / "j1").write_bytes(b"x" * 1500)
        (self.pipe / "store-a" / "HistoricalReports").mkdir()
        (self.pipe / "store-a" / "HistoricalReports" / "h1").write_bytes(b"y" * 500)
        (self.pipe / "StateStore.db").write_bytes(b"db")

    def denied_listing(self, code):
        real = Path.iterdir
        pipe = self.pipe

        def iterdir(path):
            if path == pipe:
                raise PermissionError(code, os.strerror(code), str(path))
            return real(path)

        return patch.object(Path, "iterdir", iterdir)

    def test_a_macos_refusal_is_a_skip_and_touches_no_daemon(self):
        for code in (errno.EPERM, errno.EACCES):
            with self.denied_listing(code), patch("vacuum.engine.work.run_process") as run:
                freed, reason, status = self.engine._spotlight_journals()
            self.assertEqual((freed, status), (0, StepStatus.SKIPPED), code)
            self.assertIn("Full Disk Access", reason)
            run.assert_not_called()  # the old step ran killall first, then failed
            self.assertTrue((self.pipe / "store-a" / "Journals" / "j1").exists())

    def test_the_refusal_is_not_a_failed_step_or_a_failed_run(self):
        from vacuum.engine import VacuumEngine

        for step_id in self.cfg["steps"]:
            self.cfg["steps"][step_id] = {"enabled": step_id in ("spotlight_journals", "pm2_logs")}
        engine = VacuumEngine(self.cfg, home=self.home)
        with self.denied_listing(errno.EPERM), patch("vacuum.engine.work.run_process"), patch.object(
            sys, "platform", "darwin"
        ), patch("vacuum.engine.sample_mac", return_value={"disk_free_gb": 100.0, "load1": 0.0, "swap_used_pct": 0.0}):
            record = engine.run(TriggerKind.FULL)
        by_id = {s.step_id: s for s in record.steps}
        self.assertEqual(by_id["spotlight_journals"].status, StepStatus.SKIPPED)
        self.assertEqual((record.exit_code, record.outcome), (0, "ok"))

    def test_a_refusal_after_the_probe_is_still_a_skip(self):
        with patch("vacuum.engine.work.run_process"), patch.object(
            Path, "mkdir", side_effect=PermissionError(errno.EPERM, "Operation not permitted")
        ):
            _freed, reason, status = self.engine._spotlight_journals()
        self.assertEqual(status, StepStatus.SKIPPED)
        self.assertIn("Full Disk Access", reason)

    def test_any_other_os_error_is_still_a_failure(self):
        real = Path.iterdir
        pipe = self.pipe

        def iterdir(path):
            if path == pipe:
                raise OSError(errno.EIO, "Input/output error", str(path))
            return real(path)

        with patch.object(Path, "iterdir", iterdir), self.assertRaises(OSError):
            self.engine._spotlight_journals()

    def test_with_access_it_resets_the_journals_and_counts_the_bytes(self):
        with patch("vacuum.engine.work.run_process") as run:
            freed, reason, status = self.engine._spotlight_journals()
        run.assert_called_once()
        self.assertEqual((freed, reason, status), (2000, "journals reset", StepStatus.RAN))
        self.assertFalse((self.pipe / "store-a" / "Journals" / "j1").exists())
        self.assertTrue((self.pipe / "store-a" / "Journals").is_dir(), "an empty Journals folder is put back")
        self.assertFalse((self.pipe / "store-a" / "HistoricalReports").exists())
        self.assertFalse((self.pipe / "StateStore.db").exists())

    def test_missing_folder_is_a_skip(self):
        shutil.rmtree(self.pipe)
        self.assertEqual(self.engine._spotlight_journals()[2], StepStatus.SKIPPED)


class TestFreedBytesAreCounted(_EngineHome):
    """Total bytes freed was 0 on Oct 9 even though antigravity_brain pruned 12 folders."""

    def old(self, path: Path, days: int = 30) -> None:
        stamp = time.time() - days * 86400
        for target in [path, *path.rglob("*")]:
            os.utime(target, (stamp, stamp))

    def test_antigravity_brain(self):
        brain = self.home / ".gemini/antigravity/brain"
        (brain / "old").mkdir(parents=True)
        (brain / "old" / "f").write_bytes(b"z" * 3000)
        (brain / "new").mkdir()
        (brain / "new" / "f").write_bytes(b"z" * 100)
        self.old(brain / "old")
        freed, reason, status = self.engine._antigravity_brain()
        self.assertEqual((freed, reason, status), (3000, "pruned 1 folder", StepStatus.RAN))
        self.assertTrue((brain / "new").exists())

    def test_grok_sessions(self):
        session = self.home / ".grok/sessions/proj/019abcdef0123456789xyz"
        session.mkdir(parents=True)
        (session / "updates.jsonl").write_bytes(b"j" * 2500)
        self.old(session)
        freed, _reason, status = self.engine._grok_sessions(pressure=False)
        self.assertEqual((freed, status), (2500, StepStatus.RAN))
        self.assertFalse(session.exists())

    def test_pm2_logs(self):
        logs = self.home / ".pm2/logs"
        logs.mkdir(parents=True)
        big = logs / "app-out.log"
        with big.open("wb") as fh:
            fh.truncate(51 * 1024 * 1024)
        small = logs / "small.log"
        small.write_bytes(b"s" * 10)
        freed, reason, status = self.engine._pm2_logs()
        self.assertEqual((freed, reason, status), (51 * 1024 * 1024, "truncated 1 log in place", StepStatus.RAN))
        self.assertEqual(big.stat().st_size, 0)
        self.assertEqual(small.stat().st_size, 10)

    def test_vitest_temp_dbs(self):
        tmp = self.home / "T"
        stale = tmp / "agentic-old"
        stale.mkdir(parents=True)
        (stale / "db").write_bytes(b"d" * 700)
        self.old(stale, days=2)
        fresh = tmp / "agentic-new"
        fresh.mkdir()
        with patch("vacuum.engine.subprocess.check_output", return_value=str(tmp) + "/\n"):
            freed, reason, status = self.engine._vitest_temp_dbs()
        self.assertEqual((freed, reason, status), (700, "removed 1 stale temp db", StepStatus.RAN))
        self.assertTrue(fresh.exists())


class TestHistoryRetention(unittest.TestCase):
    """The Mac's Recent Runs line says "N checks today" from history.json, so the file has to reach back past local
    midnight.  The five minute watch tick is a record like any other, so a cap of 200 held about 14 hours."""

    @staticmethod
    def _records_per_day(intervals: dict) -> int:
        return sum(-(-86400 // int(seconds)) for seconds in intervals.values() if int(seconds) > 0)

    def test_default_cap_reaches_back_past_midnight(self):
        with tempfile.TemporaryDirectory() as td:
            cfg = load_config(home=Path(td))
        per_day = self._records_per_day(cfg["intervals_seconds"])
        # A local day is 25 hours long when the clocks go back.  Pressure and manual runs add a few more.
        needed = -(-per_day * 25 // 24) + 20
        self.assertGreaterEqual(
            cfg["history_max_runs"],
            needed,
            f"{per_day} records a day at these intervals; history_max_runs must be at least {needed} or the "
            "Mac's 'checks today' line would count a part of the day",
        )

    def test_the_fallback_matches_the_shipped_policy(self):
        policy = json.loads((REPO / "config" / "robotic-vacuum.json").read_text(encoding="utf-8"))
        self.assertEqual(policy["history_max_runs"], DEFAULT_HISTORY_MAX_RUNS)

    def test_the_shipped_policy_carries_the_reclaim_floors(self):
        """The floors the owner runs with are the floors the repo ships.

        A live override under Application Support is per machine, and a fresh
        clone or a reinstall of the policy drops it, so the shipped policy has
        to hold the same numbers.  Otherwise the Mac goes quietly back to
        waiting until the disk is nearly full before it reclaims anything.
        """
        policy = json.loads((REPO / "config" / "robotic-vacuum.json").read_text(encoding="utf-8"))
        self.assertEqual(policy["janitor"]["low_free_gib"], 100)
        self.assertEqual(policy["janitor"]["pressure_free_gib"], 80)
        self.assertEqual(policy["janitor"]["crit_free_gib"], 45)
        self.assertEqual(policy["lanes"]["retire_min_days"], 3)
        self.assertEqual(policy["resource_watch"]["clean_cooldown_sec"], 1800)
        self.assertEqual(policy["resource_watch"]["clean_cooldown_crit_sec"], 600)
        self.assertEqual(policy["pm2_logs_cap_mb"], 50)

    def _store_source(self) -> str:
        """The Mac store's source, found by content rather than by filename.

        This test reached into Sources/Storage/<name>.swift by a hardcoded name, so renaming the
        file broke it with a FileNotFoundError that said nothing about what it was looking for.
        It is the same class of coupling the Vacuum -> Maintain rename removed everywhere else,
        one layer down: the test pinned a path instead of pinning the behaviour.
        """
        matches = sorted((REPO / "Sources" / "Storage").glob("*.swift"))
        hits = [p for p in matches if "static let maxHistoryRuns" in p.read_text(encoding="utf-8")]
        self.assertEqual(
            len(hits),
            1,
            "exactly one Mac store should declare maxHistoryRuns; found "
            + ", ".join(p.name for p in hits),
        )
        return hits[0].read_text(encoding="utf-8")

    def test_the_mac_reads_at_least_what_the_engine_keeps(self):
        """MaintainStore.maxHistoryRuns bounds the rows the Mac app reads.  Below the cap it would drop the
        oldest rows, and the count would drift low."""
        found = re.search(r"static let maxHistoryRuns = (\d+)", self._store_source())
        self.assertIsNotNone(found, "MaintainStore.maxHistoryRuns not found")
        self.assertGreaterEqual(int(found.group(1)), DEFAULT_HISTORY_MAX_RUNS)

    def test_append_keeps_the_newest_runs_up_to_the_cap(self):
        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            cfg = load_config(home=home)
            cfg["data_dir"] = str(home / "rv")
            cfg["history_max_runs"] = 3
            store = VacuumStore(cfg, home=home)
            for n in range(5):
                record = RunRecord(f"r{n}", TriggerKind.WATCH, started_at=1_760_000_000.0 + n)
                store.append_run(record)
            self.assertEqual([r["run_id"] for r in store.load_history()], ["r2", "r3", "r4"])

    def test_a_config_without_the_key_uses_the_default_cap(self):
        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            cfg = load_config(home=home)
            cfg["data_dir"] = str(home / "rv")
            del cfg["history_max_runs"]
            store = VacuumStore(cfg, home=home)
            for n in range(DEFAULT_HISTORY_MAX_RUNS + 2):
                store.append_run(RunRecord(f"r{n}", TriggerKind.WATCH, started_at=1_760_000_000.0 + n))
            history = store.load_history()
            self.assertEqual(len(history), DEFAULT_HISTORY_MAX_RUNS)
            self.assertEqual(history[-1]["run_id"], f"r{DEFAULT_HISTORY_MAX_RUNS + 1}")


class TestMaintainSurface(unittest.TestCase):
    def test_maintain_py_is_the_canonical_entry(self) -> None:
        maintain = REPO / "scripts" / "maintain.py"
        self.assertTrue(maintain.is_file())
        text = maintain.read_text(encoding="utf-8")
        self.assertIn("def main(", text)

    def test_robotic_vacuum_aliases_maintain(self) -> None:
        shim = (REPO / "scripts" / "robotic-vacuum.py").read_text(encoding="utf-8")
        self.assertIn("maintain.py", shim)

    def test_registry_marks_shims_observed(self) -> None:
        from vacuum.script_registry import bootstrap_registry, is_invokable, load_registry

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            bootstrap_registry(home, REPO, {})
            reg = load_registry(home)
            by_id = {e["id"]: e for e in reg["scripts"]}
            self.assertEqual(by_id["shim_janitor"]["mode"], "observed")
            self.assertFalse(is_invokable(by_id["shim_janitor"]))
            self.assertTrue(is_invokable(by_id["maintain_scheduler"]))

    def test_legacy_data_dir_migrates_to_maintain(self) -> None:
        from vacuum.config import migrate_legacy_support_if_needed

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            legacy = home / "Library/Application Support/HogHunter/RoboticVacuum"
            legacy.mkdir(parents=True)
            (legacy / "status.json").write_text('{"health":"healthy"}', encoding="utf-8")
            new_root = migrate_legacy_support_if_needed(home)
            self.assertTrue((new_root / "status.json").is_file())
            self.assertFalse((legacy / "status.json").exists())

    def test_legacy_migration_continues_after_swift_moved_status(self) -> None:
        from vacuum.config import migrate_legacy_support_if_needed

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            legacy = home / "Library/Application Support/HogHunter/RoboticVacuum"
            maintain = home / "Library/Application Support/HogHunter/Maintain"
            legacy.mkdir(parents=True)
            maintain.mkdir(parents=True)
            (maintain / "status.json").write_text('{"health":"healthy"}', encoding="utf-8")
            (legacy / "scheduler-state.json").write_text(
                '{"last_full":"2026-10-01T00:00:00Z"}', encoding="utf-8"
            )
            new_root = migrate_legacy_support_if_needed(home)
            self.assertTrue((new_root / "scheduler-state.json").is_file())
            self.assertFalse((legacy / "scheduler-state.json").exists())

    def test_load_config_reads_migrated_legacy_config(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            legacy = home / "Library/Application Support/HogHunter/RoboticVacuum"
            legacy.mkdir(parents=True)
            (legacy / "config.json").write_text(
                '{"coolify_ssh_host":"fleet.example","steps":{"coolify_remote":{"enabled":true}}}',
                encoding="utf-8",
            )
            cfg = load_config(home=home)
            self.assertEqual(cfg.get("coolify_ssh_host"), "fleet.example")
            self.assertTrue(cfg["steps"]["coolify_remote"]["enabled"])

    def test_registry_reconciles_coolify_when_host_changes(self) -> None:
        from vacuum.script_registry import bootstrap_registry, load_registry, save_registry

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            bootstrap_registry(home, REPO, {})
            reg = load_registry(home)
            for entry in reg["scripts"]:
                if entry.get("id") == "coolify_remote":
                    entry["mode"] = "observed"
                    entry["owner"] = "stale"
            save_registry(home, reg)
            bootstrap_registry(home, REPO, {"coolify_ssh_host": "coolify.local"})
            reg = load_registry(home)
            coolify = next(e for e in reg["scripts"] if e["id"] == "coolify_remote")
            self.assertEqual(coolify["mode"], "owned")
            self.assertIn("coolify.local", coolify["owner"])

    def test_coolify_remote_stays_off_without_host(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            cfg = load_config(home=Path(td))
            self.assertFalse(cfg["steps"]["coolify_remote"]["enabled"])

    def test_status_includes_maintenance_scripts(self) -> None:
        from vacuum.scheduler import build_status

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            cfg = load_config(home=home)
            store = VacuumStore(cfg, home=home)
            status = build_status(store, cfg)
            self.assertIn("maintenance_scripts", status)
            self.assertTrue(any(row.get("id") == "maintain_scheduler" for row in status["maintenance_scripts"]))


class TestTickWatchdog(unittest.TestCase):
    """launchd will not start a second instance of the job while one is running.

    A tick that wedges therefore stops the maintainer for good, and silently:
    the panel keeps showing the last status it wrote while the disk fills up
    anyway.  Measured 2026-10-19: a launchd tick sat in PyImport_ImportModule
    for 17 minutes and wrote nothing, while the same tick run by hand took
    seven seconds.
    """

    def test_the_watchdog_exits_the_process_when_the_tick_overruns(self):
        import maintain

        with patch.object(maintain.os, "_exit", create=True) as exit_mock, patch.object(maintain.work_budget, "terminate_all", return_value=True):
            with patch.object(maintain.time, "sleep"), patch.object(maintain, "_watchdog_alerts"):
                maintain._watchdog_exit(0.01)
        exit_mock.assert_called_once_with(3)

    def test_watchdog_retains_serialization_until_owned_groups_have_stopped(self):
        import maintain

        events = []
        def terminate():
            events.append("terminate")
            return events.count("terminate") > 1
        with patch.object(maintain.work_budget, "terminate_all", side_effect=terminate), \
             patch.object(maintain.housekeeper_lock, "force_release", side_effect=lambda: events.append("release")), \
             patch.object(maintain.os, "_exit", side_effect=lambda code: events.append("exit")), \
             patch.object(maintain, "_watchdog_alerts", side_effect=lambda: events.append("alerts")), \
             patch.object(maintain.time, "sleep"):
            maintain._watchdog_exit(0.01)
        self.assertEqual(events, ["terminate", "alerts", "terminate", "exit"])

    def _wait_out(self, maintain, stop_after: int, step: float = 1.0):
        """Run the watchdog on a fake clock that moves `step` seconds per sleep, with
        terminate_all failing until the `stop_after`th call.  Returns (stderr, alert times)."""
        clock = [1000.0]
        calls = [0]
        alerts_at = []

        def terminate():
            calls[0] += 1
            return calls[0] >= stop_after

        def sleep(seconds):
            clock[0] += step

        err = io.StringIO()
        with patch.object(maintain.work_budget, "terminate_all", side_effect=terminate), \
             patch.object(maintain.os, "_exit"), \
             patch.object(maintain, "_watchdog_alerts", side_effect=lambda: alerts_at.append(clock[0])), \
             patch.object(maintain.time, "sleep", side_effect=sleep), \
             patch.object(maintain.time, "monotonic", side_effect=lambda: clock[0]), \
             contextlib.redirect_stderr(err):
            maintain._watchdog_exit(0.01)
        return err.getvalue(), alerts_at

    def test_the_waiting_line_is_written_once_a_minute_with_the_time_waited(self):
        """2026-12-03 the line went out once a second for 13 hours (1.7 MB) while
        a stuck lsof kept the group alive.  Once a minute, with how long it has
        waited, says the same thing."""
        import maintain

        err, _alerts = self._wait_out(maintain, stop_after=200)   # 199 failed attempts, about 3 minutes
        lines = [ln for ln in err.splitlines() if "waiting for owned cleanup processes" in ln]
        self.assertEqual(len(lines), 4, lines)
        self.assertIn("(0s so far)", lines[0])
        self.assertIn("(1m so far)", lines[1])
        self.assertIn("(2m so far)", lines[2])
        self.assertTrue(all("lock retained" in ln for ln in lines), lines)
        self.assertEqual(maintain._waited_text(3 * 3600 + 5 * 60 + 9), "3h 05m")

    def test_the_watchdog_checks_the_alerts_when_it_fires_and_hourly_while_it_waits(self):
        """A tick the watchdog stops never reaches its own alert check, and
        launchd starts no other tick while it waits, so on 2026-12-03 nothing
        alive could tell anyone.  The watchdog checks them itself."""
        import maintain

        # The fake clock moves one step during the watchdog's own sleep, so it fires at 1000 + step.
        _err, alerts_at = self._wait_out(maintain, stop_after=1)
        self.assertEqual(alerts_at, [1001.0], "a tick that stopped at once still gets its alert check")
        _err, alerts_at = self._wait_out(maintain, stop_after=2 * 3600 // 60 + 2, step=60.0)
        fired = 1060.0
        self.assertEqual(alerts_at, [fired, fired + 3600, fired + 7200], alerts_at)

    def test_the_watchdog_alert_check_cannot_hold_up_the_barrier(self):
        """The alert check runs in its own thread.  One that never returns (an
        import wedged behind the main thread's import lock) or raises costs the
        watchdog at most the join, never the lock barrier."""
        import maintain

        release = threading.Event()
        try:
            # Bounded, so a regression fails the elapsed-time assertion instead of hanging.
            with patch.object(maintain, "_check_alerts_now", side_effect=lambda: release.wait(30)):
                started = time.monotonic()
                maintain._watchdog_alerts(join_seconds=0.2)
                self.assertLess(time.monotonic() - started, 2.0)
            with patch.object(maintain, "_check_alerts_now", side_effect=RuntimeError("store unreadable")):
                maintain._watchdog_alerts(join_seconds=1.0)
        finally:
            release.set()

    def test_the_watchdog_says_in_the_log_when_it_cannot_check_the_alerts(self):
        """Kody, PR 441: a watchdog that fires while the tick is still inside its
        vacuum imports finds no check to run, and a check that fails is not
        swallowed in silence.  Both are written to the log, and a NameError
        raised inside the check is a failure of the check, not a missing one."""
        import maintain

        saved = maintain._check_alerts_now
        err = io.StringIO()
        del maintain._check_alerts_now
        try:
            with patch.object(maintain.sys, "stderr", err):
                maintain._watchdog_alerts(join_seconds=5.0)
        finally:
            maintain._check_alerts_now = saved
        self.assertIn("could not check the alerts: the tick never finished its imports", err.getvalue())

        for failure, said in ((RuntimeError("store unreadable"), "alert check failed: RuntimeError: store unreadable"),
                              (NameError("name 'x' is not defined"), "alert check failed: NameError")):
            err = io.StringIO()
            with patch.object(maintain, "_check_alerts_now", side_effect=failure), \
                 patch.object(maintain.sys, "stderr", err):
                maintain._watchdog_alerts(join_seconds=5.0)
            self.assertIn(said, err.getvalue())
            self.assertNotIn("never finished its imports", err.getvalue())

    def test_the_watchdog_alert_check_posts_what_evaluate_alerts_says(self):
        import maintain

        due = alerts.AlertDecision(True, "reclaim_stalled", "Disk space is low")
        quiet = alerts.AlertDecision(False, "lsof_stuck", "quiet")
        posted = []
        with patch.object(maintain, "evaluate_alerts", return_value=[due, quiet]), \
             patch.object(maintain, "current_occupancy", return_value=None), \
             patch.object(maintain, "notify_macos", side_effect=lambda title, body: posted.append((title, body))):
            maintain._check_alerts_now(store=Mock(cfg={}))
        self.assertEqual(posted, [("Hog Hunter", "Disk space is low")])

    def test_a_hard_exit_keeps_owner_until_death_then_allows_immediate_recovery(self):
        from vacuum.lock import HousekeeperLock, owner_path_for

        with tempfile.TemporaryDirectory() as td:
            lock_path = Path(td) / ".housekeeper.lock"
            code = (
                "import sys; from pathlib import Path; sys.path.insert(0, sys.argv[1]); "
                "from vacuum.lock import HousekeeperLock; import maintain; "
                "holder = HousekeeperLock(Path(sys.argv[2])); holder.__enter__(); "
                "maintain._watchdog_exit(0.01)"
            )
            child = subprocess.run(
                [sys.executable, "-c", code, str(REPO / "scripts"), str(lock_path)],
                capture_output=True, text=True, timeout=15,
                env={"PATH": os.environ.get("PATH", ""), "HOME": td, "LC_ALL": "C"},
            )
            self.assertEqual(child.returncode, 3, child.stderr)
            self.assertTrue(owner_path_for(lock_path).is_file())
            with HousekeeperLock(lock_path):
                self.assertTrue(lock_path.is_dir())
            self.assertFalse(lock_path.exists())

    def test_a_zero_budget_arms_nothing(self):
        import maintain

        before = threading.active_count()
        maintain._start_tick_watchdog(0)
        self.assertEqual(threading.active_count(), before)

    def test_scheduler_uses_first_watchdog_deadline_even_after_slow_imports(self):
        import maintain
        with patch.object(maintain, "_watchdog_armed", False), \
                patch.object(maintain, "_watchdog_deadline", None), \
                patch.object(maintain.threading, "Thread"), patch.object(maintain, "bootstrap_registry"), \
                patch.object(maintain, "run_scheduler_tick", return_value={}) as run, \
                patch.object(maintain, "VacuumStore") as store_cls:
            with patch.object(maintain.time, "monotonic", return_value=100):
                maintain._start_tick_watchdog(900)
            with patch.object(maintain.time, "monotonic", return_value=215):
                maintain.main(["--tick", "scheduler"])
            run.assert_called_once_with(store_cls.open.return_value, watchdog_deadline=1000)

    def test_the_watchdog_is_armed_for_a_scheduler_tick(self):
        import maintain

        with patch.object(maintain, "_start_tick_watchdog") as arm:
            with patch.object(maintain, "bootstrap_registry"):
                with patch.object(maintain, "run_scheduler_tick", return_value={}):
                    with patch.object(maintain, "VacuumStore") as store_cls:
                        store_cls.open.return_value.cfg = {}
                        maintain.main(["--tick", "scheduler"])
        arm.assert_called_once()
        self.assertGreater(arm.call_args[0][0], 0, "the watchdog needs a budget to fire")

    def test_the_watchdog_budget_outlasts_a_reclaim_step(self):
        """A watch tick that decides to clean runs hoghunter-clean with the
        reclaim budget plus its grace.  A watchdog shorter than that kills
        the tick mid-reclaim, leaving a half-deleted tree and no run record,
        which is the outcome the watchdog exists to prevent."""
        import maintain
        from vacuum import engine

        longest = engine._RECLAIM_BUDGET_SECONDS + engine._RECLAIM_GRACE_SECONDS
        self.assertGreater(
            maintain.TICK_WATCHDOG_SEC, longest,
            "the watchdog must sit above the longest step a tick can legitimately run",
        )

    def test_the_watchdog_is_armed_before_the_vacuum_imports(self):
        """The tick that prompted the watchdog sat in PyImport_ImportModule for
        17 minutes -- during the module-level vacuum imports, before main()
        exists.  A watchdog armed down in main() cannot see that wedge, and
        launchd still refuses to start the next tick.

        HH-285: "before the vacuum imports" has to mean every one of them.  The
        test used to look for the first `from vacuum.alerts import` and passed
        while three other imports of the same package sat above the arm.  A
        tick wedged in one of those, on 2026-12-16, had no watchdog at all.
        The arm is read from the syntax tree, so a comment that names it
        cannot stand in for it."""
        import ast

        source = (REPO / "scripts" / "maintain.py").read_text(encoding="utf-8")
        stdlib = {"__future__", "argparse", "json", "os", "re", "stat", "subprocess", "sys",
                  "threading", "time", "pathlib"}
        arm_line = None
        other_imports: list[tuple[int, str]] = []
        for node in ast.parse(source).body:
            names: list[str] = []
            if isinstance(node, ast.ImportFrom):
                names = [node.module or ""]
            elif isinstance(node, ast.Import):
                names = [alias.name for alias in node.names]
            other_imports += [(node.lineno, name) for name in names if name.split(".")[0] not in stdlib]
            if arm_line is None and any(
                    isinstance(inner, ast.Call) and isinstance(inner.func, ast.Name)
                    and inner.func.id == "_start_tick_watchdog" for inner in ast.walk(node)):
                arm_line = node.lineno
        self.assertIsNotNone(arm_line, "the module no longer arms the watchdog at import time")
        self.assertTrue(other_imports, "the module no longer imports anything of its own")
        above_the_arm = [name for line, name in other_imports if line < arm_line]
        self.assertEqual(
            above_the_arm, [],
            "every import of this repository's code must come after the watchdog is armed",
        )

    def test_a_tick_that_hangs_in_its_first_repo_import_is_stopped_by_the_watchdog(self):
        """The wedge of 2026-12-16, as it happened.  The Maintain runtime sits
        on the external drive, and with the host at load 215 and its swap full
        a launchd tick spent 45 minutes and more inside its first import from
        that folder.  Nothing could stop it: the watchdog was armed only after
        three such imports.  Here the first import never returns, and the tick
        has to die at its limit with exit 3, the way every other overrun does,
        so launchd can start the next one.

        The module runs from a copy beside a `vacuum` package that sleeps, so
        the real package is never imported and the real data folder is never
        touched."""
        with tempfile.TemporaryDirectory() as td:
            scripts = Path(td) / "scripts"
            scripts.mkdir()
            shutil.copyfile(REPO / "scripts" / "maintain.py", scripts / "maintain.py")
            (scripts / "vacuum").mkdir()
            (scripts / "vacuum" / "__init__.py").write_text("import time\ntime.sleep(10 ** 6)\n", encoding="utf-8")
            try:
                child = subprocess.run(
                    [sys.executable, str(scripts / "maintain.py"), "--tick", "scheduler", "--tick-timeout", "1"],
                    capture_output=True, text=True, timeout=30,
                    env={"PATH": os.environ.get("PATH", ""), "HOME": td, "LC_ALL": "C",
                         NO_NOTIFY: "1", "PYTHONDONTWRITEBYTECODE": "1"},
                )
            except subprocess.TimeoutExpired as exc:
                self.fail(f"the tick was still running after {exc.timeout}s: {exc.stderr!r}")
        self.assertEqual(child.returncode, 3, child.stderr)
        self.assertIn("[hoghunter] scheduler tick exceeded 1s; exiting so the next tick can run", child.stderr)
        self.assertIn("could not check the alerts: the tick never finished its imports", child.stderr)
        self.assertNotIn("waiting for owned cleanup processes", child.stderr)
        self.assertEqual(child.stdout, "")

    def test_the_early_copies_match_the_modules_they_stand_in_for(self):
        """The watchdog is armed before the repository can be imported, so
        what it needs from vacuum.config and vacuum.budget is written a second
        time at the top of maintain.py.  A copy nobody checks is a copy that
        drifts: a budget that moved in one place would be a tick killed in the
        middle of its work, the failure the number exists to prevent."""
        import maintain
        from vacuum import config

        self.assertEqual(maintain._TICK_WATCHDOG_SEC, config.TICK_WATCHDOG_SEC)
        self.assertEqual(maintain._build_parser().get_default("tick_timeout"), config.TICK_WATCHDOG_SEC)
        self.assertEqual(maintain._maintain_data_dir(), config.expand_path(config.DEFAULT_DATA_DIR))
        self.assertEqual(maintain._wedge_banner_marker(), config.expand_path(config.DEFAULT_DATA_DIR)
                         / maintain._WEDGE_BANNER_MARKER_NAME)

    def test_the_pre_import_arm_reads_the_budget_off_argv(self):
        """main() cannot arm the watchdog early -- argparse has not run yet --
        so the pre-import arm reads --tick-timeout straight off argv."""
        import maintain

        self.assertIsNone(maintain._argv_tick_timeout(["--status"]))
        self.assertEqual(maintain._argv_tick_timeout(["--tick", "scheduler"]), maintain.TICK_WATCHDOG_SEC)
        self.assertEqual(maintain._argv_tick_timeout(["--tick", "scheduler", "--tick-timeout", "42"]), 42.0)
        self.assertEqual(maintain._argv_tick_timeout(["--tick", "scheduler", "--tick-timeout=42"]), 42.0)
        # 0 disables the watchdog, and a bad value falls back to the default.
        self.assertEqual(maintain._argv_tick_timeout(["--tick", "scheduler", "--tick-timeout", "0"]), 0.0)
        with contextlib.redirect_stderr(io.StringIO()):
            # argparse reports the bad value on the way to raising; the parse
            # is caught inside, so only main() should ever print it.
            self.assertEqual(
                maintain._argv_tick_timeout(["--tick", "scheduler", "--tick-timeout", "soon"]),
                maintain.TICK_WATCHDOG_SEC,
            )

    def test_the_pre_import_arm_agrees_with_main_on_how_to_read_the_flag(self):
        """The pre-import arm has to read --tick-timeout exactly the way main()
        does.  A scan of its own takes the first exact spelling and rejects
        abbreviations, so `--tick scheduler --tick-t 60` gave main() 60s and
        the watchdog 900s -- and because _watchdog_armed stops main() from
        arming again, the watchdog could never correct itself mid-run.

        The comparison is against main()'s real parser, built by the same
        helper main() uses.  A hand-built copy would keep passing while the
        production parsers drifted apart: the copy declared --tick without
        choices and three options where main() declares seven, so a change
        that made --tick-t ambiguous or renamed the flag would break the
        agreement the code exists to guarantee and the test would stay
        green."""
        import maintain

        for argv, expected in (
            (["--tick", "scheduler", "--tick-t", "60"], 60.0),
            (["--tick-timeout", "60", "--tick", "scheduler", "--tick-timeout", "900"], 900.0),
            (["--tick=scheduler", "--tick-timeout=60"], 60.0),
        ):
            with self.subTest(argv=argv):
                self.assertEqual(maintain._argv_tick_timeout(argv), expected)
                # Whatever the pre-import arm picks, main() must not disagree.
                parser = maintain._build_parser()
                self.assertEqual(parser.parse_args(argv).tick_timeout, expected)

    def test_both_parsers_are_built_from_one_definition(self):
        """main() and the pre-import arm must not drift apart.  They are
        separate parser objects -- one is quiet and has no help action, since
        it runs at import time -- but they have to declare the same options
        with the same defaults, or the watchdog and the tick it bounds
        disagree about the budget for the whole run."""
        import maintain

        main_parser = maintain._build_parser()
        arm_parser = maintain._build_parser(quiet=True)
        main_opts = {a.dest: a for a in main_parser._actions}
        arm_opts = {a.dest: a for a in arm_parser._actions}
        # The arm has no help action; every other option must match.
        self.assertEqual(set(arm_opts) - {"help"}, set(main_opts) - {"help"})
        for dest, action in arm_opts.items():
            if dest == "help":
                continue
            self.assertEqual(action.default, main_opts[dest].default, dest)
            self.assertEqual(action.type, main_opts[dest].type, dest)
            self.assertEqual(action.choices, main_opts[dest].choices, dest)

    def test_a_bad_flag_value_prints_nothing_from_the_pre_import_arm(self):
        """The pre-import arm parses before main() has had a chance to report
        a mistake.  argparse's default error() writes a usage block and the
        message to stderr and then exits, so a malformed --tick-timeout
        produced two usage blocks and two identical errors -- and the first
        advertised an option set the arm does not have.  The arm must be
        quiet so main() is the only reporter."""
        import maintain

        buf = io.StringIO()
        with contextlib.redirect_stderr(buf):
            value = maintain._argv_tick_timeout(["--tick", "scheduler", "--tick-timeout", "soon"])
        self.assertEqual(value, maintain.TICK_WATCHDOG_SEC)
        self.assertEqual(buf.getvalue(), "", "the pre-import arm must not print anything")

    def test_a_dry_run_tick_never_arms_the_watchdog(self):
        """--dry-run promises one complete JSON document.  A watchdog armed at
        import time can fire mid-print and exit 3, truncating it, and the
        dry-run early-returns before main() would have armed anything."""
        import maintain

        self.assertIsNone(maintain._argv_tick_timeout(["--dry-run", "--tick", "scheduler"]))
        self.assertEqual(
            maintain._argv_tick_timeout(["--dry-run", "--tick", "scheduler", "--tick-timeout", "5"]),
            None,
            "a dry run must not get a watchdog at all, whatever budget it was given",
        )
        # A real tick beside it still arms.
        self.assertEqual(maintain._argv_tick_timeout(["--tick", "scheduler", "--tick-timeout", "5"]), 5.0)

    def test_a_second_arm_is_a_no_op(self):
        """The watchdog is armed once before the imports and once from main().
        Two threads would both be harmless, but one keeps the exit single."""
        import maintain

        with patch.object(maintain.threading, "Thread") as thread:
            maintain._watchdog_armed = False
            try:
                maintain._start_tick_watchdog(60)
                maintain._start_tick_watchdog(60)
            finally:
                maintain._watchdog_armed = False
        self.assertEqual(thread.call_count, 1)


class TestWatchdogWedgeBanner(unittest.TestCase):
    """HH-262: a tick wedged inside its own vacuum imports never defines the
    alert check, so its watchdog used to write only a log line, and a wedge
    that happens every tick told nobody.  The watchdog now posts one banner of
    its own, with the standard library alone, at most once every six hours
    across ticks.  Every test injects the notifier, the clock, the marker
    and the environment, or replaces what a default would reach.  The one
    that takes every default, as the watchdog does on the Mac, points HOME at
    a temporary folder and replaces the module's `subprocess.run`.  None runs osascript or touches the real
    data folder."""

    T0 = 1_800_000_000.0

    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.root = Path(td.name)
        self.marker = self.root / "Library/Application Support/HogHunter/Maintain/watchdog-wedge-banner.json"
        self.clock = [self.T0]
        self.posted = []

    def notifier(self, title, body):
        self.posted.append((title, body))

    def banner(self, maintain, **overrides):
        """The watchdog's banner with every seam injected."""
        kwargs = dict(notifier=self.notifier, clock=lambda: self.clock[0], marker=self.marker, env={}, platform="darwin")
        kwargs.update(overrides)
        return maintain._wedge_banner(**kwargs)

    def watchdog(self, maintain, join_seconds=5.0, **overrides):
        """One watchdog alert pass with the injected banner.  Returns the log."""
        err = io.StringIO()
        with patch.object(maintain.sys, "stderr", err):
            maintain._watchdog_alerts(join_seconds=join_seconds, banner=lambda: self.banner(maintain, **overrides))
        return err.getvalue()

    @contextlib.contextmanager
    def wedged(self, maintain):
        """The module as the watchdog finds it while the tick is still inside
        its vacuum imports: every name bound below the watchdog's arm is gone,
        so a banner that leans on one of them fails here, not on the Mac."""
        import ast

        tree = ast.parse((REPO / "scripts" / "maintain.py").read_text(encoding="utf-8"))
        names, below = [], False
        for node in tree.body:
            if not below:
                below = isinstance(node, ast.Assign) and any(
                    isinstance(t, ast.Name) and t.id == "_tick_timeout" for t in node.targets)
                continue
            if isinstance(node, (ast.Import, ast.ImportFrom)):
                names += [(a.asname or a.name).split(".")[0] for a in node.names]
            elif isinstance(node, (ast.FunctionDef, ast.ClassDef)):
                names.append(node.name)
            elif isinstance(node, ast.Assign):
                names += [t.id for t in node.targets if isinstance(t, ast.Name)]
        self.assertIn("_check_alerts_now", names)
        self.assertIn("notify_macos", names)
        saved = {n: getattr(maintain, n) for n in names if hasattr(maintain, n)}
        for n in saved:
            delattr(maintain, n)
        try:
            yield
        finally:
            for n, v in saved.items():
                setattr(maintain, n, v)

    def test_the_watchdog_exits_at_once_while_the_tick_is_still_in_its_imports(self):
        """HH-285: the watchdog now covers a tick wedged in its very first repo
        import, where vacuum.budget was never imported.  A tick that never
        imported it started no cleanup process, so there is nothing to wait
        for.  Read as a failed attempt to stop them, as the bare call was
        through its NameError, the watchdog would have printed "waiting for
        owned cleanup processes" for processes that do not exist and held the
        launchd slot for good: the watchdog in place, and the same outage."""
        import maintain

        done = threading.Event()
        patcher = patch.object(maintain.os, "_exit")
        self.addCleanup(patcher.stop)
        exit_mock = patcher.start()
        err = io.StringIO()
        started = time.monotonic()

        def run():
            try:
                maintain._watchdog_exit(0.01)
            finally:
                done.set()

        with self.wedged(maintain), patch.object(maintain.sys, "stderr", err):
            # The real clock and the real sleep: a watchdog that waits sleeps
            # a second per turn, so a regression fails this bound instead of
            # spinning or hanging the suite.
            worker = threading.Thread(target=run, daemon=True)
            worker.start()
            self.assertTrue(done.wait(15), "the watchdog waited for processes the tick never started")
        exit_mock.assert_called_once_with(3)
        self.assertLess(time.monotonic() - started, 15.0)
        self.assertIn("[hoghunter] scheduler tick exceeded 0s; exiting so the next tick can run", err.getvalue())
        self.assertIn("could not check the alerts: the tick never finished its imports", err.getvalue())
        self.assertNotIn("waiting for owned cleanup processes", err.getvalue())

    def test_the_watchdog_posts_a_banner_when_the_tick_never_finished_its_imports(self):
        import maintain
        from vacuum.config import DEFAULT_DATA_DIR, expand_path

        self.assertFalse(self.marker.parent.exists())
        with self.wedged(maintain):
            log = self.watchdog(maintain)
            self.assertEqual(self.posted, [("Hog Hunter", maintain._WEDGE_BANNER_BODY)])
            self.assertIn("could not check the alerts: the tick never finished its imports", log)
            self.assertIn("watchdog posted a banner", log)
            # The next tick wedges the same way 20 minutes later: still one banner.
            self.clock[0] += 20 * 60
            log = self.watchdog(maintain)
        self.assertEqual(len(self.posted), 1)
        self.assertIn("could not check the alerts", log)
        self.assertNotIn("posted a banner", log)
        # The data folder was created, the marker holds the time, and no temporary file is left.
        self.assertEqual(json.loads(self.marker.read_text(encoding="utf-8")), {"posted_at": self.T0})
        self.assertEqual([p.name for p in self.marker.parent.iterdir()], [self.marker.name])
        self.assertEqual(maintain._wedge_banner_marker(), expand_path(DEFAULT_DATA_DIR) / "watchdog-wedge-banner.json")

    def test_the_watchdog_posts_the_banner_through_every_default_as_on_the_mac(self):
        """`_watchdog_exit` calls `_watchdog_alerts()` with no banner, and that
        calls `_wedge_banner()` with every default: the marker from
        vacuum.config's `expand_path` and `DEFAULT_DATA_DIR`, the process
        environment, the platform, the clock and the osascript notifier.  This
        runs exactly that call with every name bound below the arm removed.
        HOME is a temporary folder, and the module's `subprocess.run` is a fake
        that records argv, put in place before the switch is turned on and the
        platform made macOS, so nothing real is posted."""
        import maintain

        calls = []

        def run(argv, **kwargs):
            calls.append((list(argv), kwargs))
            return subprocess.CompletedProcess(argv, 0)

        home = self.root / "home"
        home.mkdir()
        marker = home / "Library" / "Application Support" / "HogHunter" / "Maintain" / "watchdog-wedge-banner.json"
        logs, times = [], []
        with contextlib.ExitStack() as stack:
            stack.enter_context(patch.object(maintain.subprocess, "run", run))
            stack.enter_context(patch.dict(os.environ, {"HOME": str(home)}))
            os.environ.pop("HOGHUNTER_NO_NOTIFY", None)
            stack.enter_context(patch.object(maintain.sys, "platform", "darwin"))
            stack.enter_context(self.wedged(maintain))
            for _ in range(2):
                err = io.StringIO()
                modules = set(sys.modules)
                before = time.time()
                with patch.object(maintain.sys, "stderr", err):
                    maintain._watchdog_alerts()
                times.append((before, time.time()))
                # The thread imported nothing: an import there could wait on the wedged tick's.
                self.assertEqual(set(sys.modules) - modules, set())
                logs.append(err.getvalue().splitlines())
        self.assertEqual(os.environ.get("HOGHUNTER_NO_NOTIFY"), "1")

        could_not = "[hoghunter] watchdog could not check the alerts: the tick never finished its imports"
        self.assertEqual(logs[0], [could_not, "[hoghunter] " + maintain._WEDGE_BANNER_LOG["posted"]])
        self.assertEqual(len(calls), 1)
        argv, kwargs = calls[0]
        self.assertEqual(argv, ["osascript", "-e",
                                f'display notification "{maintain._WEDGE_BANNER_BODY}" with title "Hog Hunter"'])
        self.assertFalse(kwargs.get("shell", False))
        self.assertGreater(kwargs["timeout"], 0)
        self.assertLessEqual(kwargs["timeout"], 10)
        # The marker landed in the Maintain data folder under HOME, and nothing beside it.
        self.assertEqual([p.name for p in marker.parent.iterdir()], [marker.name])
        record = json.loads(marker.read_text(encoding="utf-8"))
        self.assertEqual(set(record), {"posted_at"})
        self.assertGreaterEqual(record["posted_at"], times[0][0])
        self.assertLessEqual(record["posted_at"], times[0][1])
        # The next tick, moments later, posts nothing and says why.
        self.assertEqual(logs[1], [could_not, "[hoghunter] " + maintain._WEDGE_BANNER_LOG["recent"]])
        self.assertEqual(len(calls), 1)

    def test_the_banner_waits_six_hours_between_posts_across_ticks(self):
        import maintain

        self.assertEqual(maintain._WEDGE_BANNER_EVERY_SEC, 6 * 3600)
        self.assertEqual(self.banner(maintain), "posted")
        for later in (1.0, 20 * 60.0, 3 * 3600.0, 6 * 3600.0 - 1):
            self.clock[0] = self.T0 + later
            self.assertEqual(self.banner(maintain), "recent", later)
        self.assertEqual(len(self.posted), 1)
        self.clock[0] = self.T0 + 6 * 3600
        self.assertEqual(self.banner(maintain), "posted")
        self.assertEqual(len(self.posted), 2)
        self.assertEqual(json.loads(self.marker.read_text(encoding="utf-8"))["posted_at"], self.T0 + 6 * 3600)

    def test_a_marker_that_holds_no_usable_time_does_not_silence_the_banner(self):
        """A plain file at the marker's path that is garbage, has no usable
        time, or a time ahead of the clock is not a recent banner: it is
        rewritten and the banner goes out, so nothing in it can silence the
        banner for good.  That holds whatever the parse or the check raises,
        not only the errors json names: an integer too big for a float raises
        OverflowError, and on Python 3.9 (the Mac's system Python) a deeply nested file
        raises RecursionError."""
        import maintain

        self.marker.parent.mkdir(parents=True)
        huge = "1" + "0" * 400
        contents = (
            "not json", "[1, 2]", "{}", '{"posted_at": "soon"}', '{"posted_at": true}',
            '{"posted_at": NaN}', '{"posted_at": Infinity}', b"\xff\xfe not utf-8",
            json.dumps({"posted_at": self.T0 + 3600}),
            # Too big for a float: OverflowError, which the first guard did not catch.
            '{"posted_at": %s}' % huge, '{"posted_at": -%s}' % huge,
            # RecursionError on Python 3.9; Python 3.14 at its default stack reads them as plain bad JSON.
            "[" * 4000, '{"a": ' * 680, '{"posted_at": ' + "[" * 4000,
            "", "null", '"posted_at"', '{"posted_at": null}', '{"posted_at": [%r]}' % self.T0,
            '{"posted_at": 1e999}', '{"posted_at": -1e999}', '{"posted_at": -0.0}',
            "\ufeff" + json.dumps({"posted_at": self.T0 - 60}),
            # A recent time past the byte cap is cut off, so it is not read as one.
            json.dumps({"posted_at": self.T0 - 60, "pad": "x" * 5000}),
        )
        for content in contents:
            self.marker.write_bytes(content if isinstance(content, bytes) else content.encode("utf-8"))
            self.assertEqual(self.banner(maintain), "posted", content[:60])
            self.assertEqual(json.loads(self.marker.read_text(encoding="utf-8")), {"posted_at": self.T0}, content[:60])
        self.assertEqual(len(self.posted), len(contents))

        # Python 3.9's RecursionError, and any other error the parser might
        # raise, stand in here through the parser itself, because Python 3.14
        # at its default stack reads 4,000 brackets without one.
        recent = json.dumps({"posted_at": self.T0 - 60})
        errors = (RecursionError("maximum recursion depth exceeded while decoding a JSON array"),
                  MemoryError(), OverflowError("int too large to convert to float"), RuntimeError("anything"))
        for error in errors:
            self.marker.write_text(recent, encoding="utf-8")
            with patch.object(maintain.json, "loads", side_effect=error):
                outcome = self.banner(maintain)
            self.assertEqual(outcome, "posted", repr(error))
            self.assertEqual(json.loads(self.marker.read_text(encoding="utf-8")), {"posted_at": self.T0}, repr(error))
        # Read with the real parser the same file is a recent banner, so the error is what made it due.
        self.marker.write_text(recent, encoding="utf-8")
        self.assertEqual(self.banner(maintain), "recent")
        self.assertEqual(len(self.posted), len(contents) + len(errors))

        # JSON `true` is not the time 1.  With the clock a minute past 1, the time 1 is recent and `true` is due.
        self.clock[0] = 61.0
        self.marker.write_text('{"posted_at": 1}', encoding="utf-8")
        self.assertEqual(self.banner(maintain), "recent")
        self.marker.write_text('{"posted_at": true}', encoding="utf-8")
        self.assertEqual(self.banner(maintain), "posted")
        self.assertEqual(len(self.posted), len(contents) + len(errors) + 1)

    @unittest.skipIf(hasattr(os, "geteuid") and os.geteuid() == 0, "root opens a mode 000 file")
    def test_an_unreadable_marker_is_due_and_is_replaced(self):
        """A plain marker that cannot be opened (mode 000) is not a recent
        banner, even when it holds a recent time: it is replaced and the
        banner goes out."""
        import maintain

        self.marker.parent.mkdir(parents=True)
        self.marker.write_text(json.dumps({"posted_at": self.T0 - 60}), encoding="utf-8")
        self.assertEqual(self.banner(maintain), "recent")
        self.marker.chmod(0)
        with self.assertRaises(PermissionError):
            self.marker.read_bytes()
        self.assertEqual(self.banner(maintain), "posted")
        self.assertEqual(len(self.posted), 1)
        self.assertEqual(self.marker.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(self.marker.read_text(encoding="utf-8")), {"posted_at": self.T0})
        self.assertEqual([p.name for p in self.marker.parent.iterdir()], [self.marker.name])

    def test_hoghunter_no_notify_suppresses_the_banner_and_reads_or_writes_no_marker(self):
        """A banner the switch turns off reads no marker, looks up none and
        writes none: the reader, the path and the writer all raise if called."""
        import maintain

        reader = Mock(side_effect=AssertionError("a suppressed banner read its marker"))
        writer = Mock(side_effect=AssertionError("a suppressed banner wrote its marker"))
        where = Mock(side_effect=AssertionError("a suppressed banner looked up its marker"))
        with patch.object(maintain, "_wedge_banner_marker_state", reader), \
             patch.object(maintain, "_record_wedge_banner", writer), \
             patch.object(maintain, "_wedge_banner_marker", where):
            for i, value in enumerate(("1", "yes", "true", "anything", " On ")):
                marker = self.root / f"quiet{i}" / "watchdog-wedge-banner.json"
                self.assertEqual(self.banner(maintain, marker=marker, env={"HOGHUNTER_NO_NOTIFY": value}), "suppressed", value)
                self.assertFalse(marker.parent.exists(), value)
            # The process environment and the default marker, as on the Mac.
            with patch.dict(os.environ, {"HOGHUNTER_NO_NOTIFY": "1"}):
                self.assertEqual(maintain._wedge_banner(notifier=self.notifier, clock=lambda: self.T0, platform="darwin"), "suppressed")
        reader.assert_not_called()
        writer.assert_not_called()
        where.assert_not_called()
        self.assertEqual(self.posted, [])
        for i, env in enumerate([{}] + [{"HOGHUNTER_NO_NOTIFY": v} for v in ("", "0", "false", "no", "off", " OFF ", "No")]):
            marker = self.root / f"loud{i}" / "watchdog-wedge-banner.json"
            self.assertEqual(self.banner(maintain, marker=marker, env=env), "posted", env)
        self.assertEqual(len(self.posted), 8)
        with patch.dict(os.environ, {"HOGHUNTER_NO_NOTIFY": "0"}):
            self.assertEqual(maintain._wedge_banner(notifier=self.notifier, clock=lambda: self.T0, marker=self.root / "env0" / "m.json", platform="darwin"), "posted")
        self.assertEqual(len(self.posted), 9)

    def test_every_could_not_check_line_is_followed_by_what_happened_to_the_banner(self):
        """Whatever the banner did, the next log line says so: posted, one
        recorded too recently, turned off, not macOS, refused, posted but not
        recorded, failed, or an outcome the log does not know."""
        import maintain

        could_not = "[hoghunter] watchdog could not check the alerts: the tick never finished its imports"
        expected = {
            "posted": "watchdog posted a banner saying the tick is stuck in its imports",
            "recent": "watchdog posted no banner: one was recorded less than six hours ago",
            "suppressed": "watchdog posted no banner: HOGHUNTER_NO_NOTIFY turns banners off",
            "not_macos": "watchdog posted no banner: this is not macOS",
            "refused": "watchdog posted no banner: its marker is a link or not a plain file",
            "posted_unrecorded": ("watchdog posted a banner saying the tick is stuck in its imports, but could "
                                  "not record it in the Maintain data folder, so the next wedged tick may post another"),
            "failed: OSError: osascript exited 1": "watchdog banner failed: OSError: osascript exited 1",
            "something new": "watchdog banner gave an outcome this log does not know: 'something new'",
            "": "watchdog banner gave an outcome this log does not know: ''",
        }
        with self.wedged(maintain):
            for outcome, said in expected.items():
                err = io.StringIO()
                with patch.object(maintain.sys, "stderr", err):
                    maintain._watchdog_alerts(join_seconds=5.0, banner=Mock(return_value=outcome))
                self.assertEqual(err.getvalue().splitlines(), [could_not, "[hoghunter] " + said], repr(outcome))

            # The real banner's quiet outcomes, through the watchdog.
            self.assertEqual(self.watchdog(maintain).splitlines()[1], "[hoghunter] " + expected["posted"])
            self.clock[0] += 60
            self.assertEqual(self.watchdog(maintain).splitlines(), [could_not, "[hoghunter] " + expected["recent"]])
            log = self.watchdog(maintain, marker=self.root / "off" / "m.json", env={"HOGHUNTER_NO_NOTIFY": "1"})
            self.assertEqual(log.splitlines(), [could_not, "[hoghunter] " + expected["suppressed"]])
            log = self.watchdog(maintain, marker=self.root / "linux" / "m.json", platform="linux")
            self.assertEqual(log.splitlines(), [could_not, "[hoghunter] " + expected["not_macos"]])
        self.assertEqual(len(self.posted), 1)

    def test_the_no_notify_copy_matches_vacuum_alerts(self):
        """maintain.py cannot import vacuum.alerts before the watchdog is armed,
        so it keeps its own copy of the switch.  The copy must mean the same."""
        import maintain

        self.assertEqual(maintain._WEDGE_NO_NOTIFY_ENV, alerts.NO_NOTIFY_ENV)
        self.assertEqual(maintain._WEDGE_NO_NOTIFY_FALSY, alerts._FALSY)
        for env in [{}] + [{alerts.NO_NOTIFY_ENV: v} for v in
                           ("", " ", "0", "1", "false", "False", "no", " No ", "off", "OFF", "on", "yes", "true", "2", "x")]:
            self.assertEqual(maintain._wedge_banner_suppressed(env), alerts.notifications_suppressed(env), env)

    def test_no_banner_while_the_alert_check_exists_whether_it_passes_or_fails(self):
        import maintain

        banner = Mock(return_value="posted")
        for check in (Mock(return_value=[]), Mock(side_effect=RuntimeError("store unreadable"))):
            err = io.StringIO()
            with patch.object(maintain, "_check_alerts_now", check), patch.object(maintain.sys, "stderr", err):
                maintain._watchdog_alerts(join_seconds=5.0, banner=banner)
            check.assert_called_once_with()
            self.assertNotIn("banner", err.getvalue())
        banner.assert_not_called()

    def test_a_notifier_that_raises_or_hangs_cannot_hold_up_the_watchdog(self):
        import maintain

        def boom(title, body):
            raise RuntimeError("osascript exploded")

        # A post that fails is said, not raised, and records nothing, so the next wedged tick tries again.
        self.assertEqual(self.banner(maintain, notifier=boom), "failed: RuntimeError: osascript exploded")
        self.assertFalse(self.marker.parent.exists())
        self.clock[0] += 60
        self.assertEqual(self.banner(maintain), "posted")
        self.assertEqual(len(self.posted), 1)

        uncaught = []
        with self.wedged(maintain), patch.object(threading, "excepthook", uncaught.append):
            log = self.watchdog(maintain, notifier=boom, marker=self.root / "raises" / "m.json")
        self.assertIn("could not check the alerts", log)
        self.assertIn("watchdog banner failed: RuntimeError: osascript exploded", log)
        self.assertEqual(uncaught, [])

        # Even a banner that raises past its own guard is caught in the thread and written to the log.
        err = io.StringIO()
        with self.wedged(maintain), patch.object(threading, "excepthook", uncaught.append), \
             patch.object(maintain.sys, "stderr", err):
            maintain._watchdog_alerts(join_seconds=5.0, banner=Mock(side_effect=OSError("disk gone")))
        self.assertIn("watchdog banner failed: OSError: disk gone", err.getvalue())
        self.assertEqual(uncaught, [])

        release = threading.Event()
        def hang(title, body):
            release.wait(10)

        err = io.StringIO()
        with patch.object(maintain.sys, "stderr", err):
            try:
                with self.wedged(maintain):
                    started = time.monotonic()
                    maintain._watchdog_alerts(
                        join_seconds=0.2,
                        banner=lambda: self.banner(maintain, notifier=hang, marker=self.root / "hangs" / "m.json"))
                    elapsed = time.monotonic() - started
            finally:
                release.set()
                for worker in threading.enumerate():
                    if worker.name == "hoghunter-watchdog-alerts":
                        worker.join(5)
        self.assertLess(elapsed, 2.0)
        # The hung post is recorded once it ends, and the log says so then: the plain posted line, not the
        # posted-but-unrecorded one that begins with the same words (HH-262 pre-merge review).
        self.assertIn("[hoghunter] " + maintain._WEDGE_BANNER_LOG["posted"] + "\n", err.getvalue())
        self.assertNotIn("could not record", err.getvalue())
        self.assertEqual(json.loads((self.root / "hangs" / "m.json").read_text(encoding="utf-8")), {"posted_at": self.clock[0]})

    def test_the_default_notifier_runs_osascript_with_an_argument_list_and_only_on_macos(self):
        import maintain

        calls = []
        def run(argv, **kwargs):
            calls.append((argv, kwargs))
            return subprocess.CompletedProcess(argv, 0)

        maintain._post_wedge_banner("Hog Hunter", 'a "quoted" \\ word', run=run, platform="darwin")
        self.assertEqual(len(calls), 1)
        argv, kwargs = calls[0]
        self.assertEqual(argv, ["osascript", "-e", 'display notification "a \\"quoted\\" \\\\ word" with title "Hog Hunter"'])
        self.assertFalse(kwargs.get("shell", False))
        self.assertGreater(kwargs["timeout"], 0)
        self.assertLessEqual(kwargs["timeout"], 10)
        self.assertLess(kwargs["timeout"], maintain._WATCHDOG_ALERT_JOIN_SEC)

        calls.clear()
        for platform in ("linux", "win32"):
            with self.assertRaises(OSError):
                maintain._post_wedge_banner("Hog Hunter", "x", run=run, platform=platform)
        self.assertEqual(calls, [])

        # The banner uses this notifier when none is injected.
        with patch.object(maintain, "_post_wedge_banner") as default:
            self.assertEqual(maintain._wedge_banner(clock=lambda: self.T0, marker=self.marker, env={}, platform="darwin"), "posted")
        default.assert_called_once_with("Hog Hunter", maintain._WEDGE_BANNER_BODY)

    def test_a_banner_that_did_not_show_is_never_logged_as_posted(self):
        """osascript that times out, is missing or exits non-zero posted no
        banner, so the outcome and the log say it failed, and nothing is
        recorded, so the next wedged tick tries again.  Off macOS nothing is
        recorded or posted at all."""
        import maintain

        cases = (
            (subprocess.TimeoutExpired(["osascript"], 10), "failed: TimeoutError: osascript did not finish in 10s"),
            (FileNotFoundError(2, "No such file or directory"), "failed: FileNotFoundError"),
            (PermissionError(13, "Permission denied"), "failed: PermissionError"),
            (subprocess.CompletedProcess(["osascript"], 1), "failed: OSError: osascript exited 1"),
        )
        for i, (result, said) in enumerate(cases):
            fake = Mock(side_effect=result) if isinstance(result, BaseException) else Mock(return_value=result)
            def notifier(title, body, fake=fake):
                maintain._post_wedge_banner(title, body, run=fake, platform="darwin")
            outcome = self.banner(maintain, notifier=notifier, marker=self.root / f"fails{i}" / "m.json")
            self.assertTrue(outcome.startswith(said), outcome)
            fake.assert_called_once()
            self.assertFalse((self.root / f"fails{i}").exists(), outcome)

        with self.wedged(maintain):
            fake = Mock(return_value=subprocess.CompletedProcess(["osascript"], 1))
            log = self.watchdog(maintain, notifier=lambda t, b: maintain._post_wedge_banner(t, b, run=fake, platform="darwin"))
        self.assertIn("watchdog banner failed: OSError: osascript exited 1", log)
        self.assertNotIn("posted a banner", log)

        self.assertEqual(self.banner(maintain, marker=self.root / "linux" / "m.json", platform="linux"), "not_macos")
        self.assertFalse((self.root / "linux").exists())
        self.assertEqual(self.posted, [])

    def test_a_banner_that_cannot_be_recorded_still_goes_out_and_a_marker_that_is_not_a_file_posts_nothing(self):
        """The banner is posted first and recorded only once it went out
        (HH-262 review, the team's rule for saved data).  When it cannot be
        recorded it still goes out, and the log says the next wedged tick may
        post another: a wedge nobody hears about is the worse failure.  A link
        at the marker's path is never followed, and a link or anything else
        that is not a plain file is left as it is and posts nothing."""
        import maintain

        blocker = self.root / "Maintain"
        blocker.write_text("a file where the data folder should be", encoding="utf-8")
        unwritable = blocker / "watchdog-wedge-banner.json"
        for minutes in (0, 20, 40, 60):
            self.clock[0] = self.T0 + minutes * 60
            self.assertEqual(self.banner(maintain, marker=unwritable), "posted_unrecorded")
        self.assertEqual(len(self.posted), 4)
        with self.wedged(maintain):
            log = self.watchdog(maintain, marker=unwritable)
        self.assertIn("but could not record it in the Maintain data folder", log)
        self.assertEqual(len(self.posted), 5)
        self.assertTrue(blocker.is_file())
        self.posted.clear()

        self.marker.parent.mkdir(parents=True)
        elsewhere = self.root / "elsewhere.json"
        stale = json.dumps({"posted_at": self.T0 - 7 * 3600})
        elsewhere.write_text(stale, encoding="utf-8")
        self.marker.symlink_to(elsewhere)
        self.assertEqual(self.banner(maintain), "refused")
        self.assertTrue(self.marker.is_symlink())
        self.assertEqual(elsewhere.read_text(encoding="utf-8"), stale)
        with self.wedged(maintain):
            log = self.watchdog(maintain)
        self.assertIn("posted no banner: its marker is a link or not a plain file", log)
        self.marker.unlink()
        self.marker.symlink_to(self.root / "missing.json")
        self.assertEqual(self.banner(maintain), "refused")
        self.assertFalse((self.root / "missing.json").exists())
        self.marker.unlink()
        self.marker.mkdir()
        self.assertEqual(self.banner(maintain), "refused")
        self.assertTrue(self.marker.is_dir())
        self.assertEqual(self.posted, [])

    def test_the_marker_is_left_readable_whatever_the_umask(self):
        """HH-262 review (Kody): the process umask applies to the marker's
        open.  The open still succeeds, but under a umask that masks the
        owner's read bit the marker was left unreadable, the next tick read it
        as due, and the six-hour limit did not hold.  Its mode is now set
        after the open."""
        import maintain

        self.marker.parent.mkdir(parents=True)
        for mask in (0o277, 0o377, 0o777):
            self.clock[0] += 7 * 3600
            old = os.umask(mask)
            try:
                self.assertEqual(self.banner(maintain), "posted", oct(mask))
            finally:
                os.umask(old)
            self.assertEqual(self.marker.stat().st_mode & 0o777, 0o600, oct(mask))
            self.clock[0] += 60
            self.assertEqual(self.banner(maintain), "recent", oct(mask))
        self.assertEqual(len(self.posted), 3)

    def test_a_record_removes_temporary_records_a_watchdog_exit_left_behind(self):
        """HH-262 review (Kody): the watchdog stops a tick with os._exit,
        which runs no cleanup, so a record it cut short left its temporary
        file behind for good.  The next record removes those once they are an
        hour old: only the names a record writes, only plain files, never
        through a link.  A failed look for them never fails the record."""
        import maintain

        folder = self.marker.parent
        folder.mkdir(parents=True)
        two_hours_ago = time.time() - 2 * 3600
        old_leftover = folder / f".{self.marker.name}.4242.deadbeef.tmp"
        fresh_leftover = folder / f".{self.marker.name}.4243.cafef00d.tmp"
        other_names = [
            folder / f".{self.marker.name}.4244.deadbeef.tmp.bak",
            folder / f".{self.marker.name}.x.deadbeef.tmp",
            folder / f".{self.marker.name}.4245.DEADBEEF.tmp",
            folder / ".other.json.4246.deadbeef.tmp",
            folder / "partial-run.json.1c0465eaec4843ff817eb9f2d30ea4de.tmp",
        ]
        for path in [old_leftover, fresh_leftover, *other_names]:
            path.write_text("{}", encoding="utf-8")
        target = self.root / "kept-target.json"
        target.write_text("keep", encoding="utf-8")
        link = folder / f".{self.marker.name}.4247.0badf00d.tmp"
        link.symlink_to(target)
        for path in [old_leftover, target, *other_names]:
            os.utime(path, (two_hours_ago, two_hours_ago))
        os.utime(link, (two_hours_ago, two_hours_ago), follow_symlinks=False)

        self.assertEqual(self.banner(maintain), "posted")
        self.assertFalse(old_leftover.exists())
        for path in [fresh_leftover, *other_names]:
            self.assertTrue(path.exists(), path.name)
        self.assertTrue(link.is_symlink())
        self.assertEqual(target.read_text(encoding="utf-8"), "keep")
        self.assertEqual(json.loads(self.marker.read_text(encoding="utf-8")), {"posted_at": self.T0})

        self.clock[0] += 7 * 3600
        with patch.object(maintain.os, "scandir", side_effect=PermissionError(13, "sealed")):
            self.assertEqual(self.banner(maintain), "posted")
        self.assertEqual(json.loads(self.marker.read_text(encoding="utf-8")), {"posted_at": self.clock[0]})
        self.assertEqual(len(self.posted), 2)

    @unittest.skipUnless(hasattr(os, "mkfifo"), "needs mkfifo")
    def test_a_special_file_swapped_in_after_the_first_look_is_still_refused(self):
        """The marker is looked at by name, then opened.  A pipe put in its
        place between the two is caught by a second look at what was opened,
        so it is refused and left alone, never read as an empty marker and
        replaced."""
        import maintain

        self.marker.parent.mkdir(parents=True)
        os.mkfifo(self.marker)
        plain = self.root / "plain.json"
        plain.write_text("{}", encoding="utf-8")
        real_lstat = os.lstat

        def first_look(path, *args, **kwargs):
            # The first look still saw a plain file at the marker's path.
            return real_lstat(plain if Path(path) == self.marker else path, *args, **kwargs)

        with patch.object(maintain.os, "lstat", first_look):
            self.assertEqual(self.banner(maintain), "refused")
        self.assertTrue(self.marker.is_fifo())
        self.assertEqual(self.posted, [])

    def test_the_marker_is_replaced_never_written_in_place(self):
        """The record goes to a temporary file that is renamed over the marker,
        so a reader never sees half of one and a second name for the old file
        keeps what it held."""
        import maintain

        self.marker.parent.mkdir(parents=True)
        old = json.dumps({"posted_at": self.T0 - 7 * 3600})
        self.marker.write_text(old, encoding="utf-8")
        second_name = self.root / "second-name.json"
        os.link(self.marker, second_name)
        self.assertEqual(self.banner(maintain), "posted")
        self.assertEqual(second_name.read_text(encoding="utf-8"), old)
        self.assertEqual(json.loads(self.marker.read_text(encoding="utf-8")), {"posted_at": self.T0})
        self.assertEqual([p.name for p in self.marker.parent.iterdir()], [self.marker.name])

    def test_the_banner_is_two_plain_sentences_with_a_real_sentence_gap(self):
        import maintain

        body = maintain._WEDGE_BANNER_BODY
        self.assertEqual(maintain._WEDGE_BANNER_TITLE, "Hog Hunter")
        self.assertEqual(body.count("\u00a0 "), 1)
        self.assertNotIn("  ", body)
        self.assertEqual(len(re.findall(r"[.!?](?:\u00a0 |$)", body)), 2)
        self.assertIn("stuck", body)
        self.assertIn("log", body)


class TestPartialRunRecord(unittest.TestCase):
    """A tick the watchdog kills still has to report what it reclaimed.

    A finished run is appended to the history when it completes, so a tick
    that was killed mid-work left no record at all: the panel kept showing
    the last completed run and the bytes it had already reclaimed were
    nowhere.  The engine now reports the run as it goes, and the store keeps
    the in-progress copy beside the history.
    """

    def setUp(self) -> None:
        from vacuum.engine import VacuumEngine

        self.home = Path(tempfile.mkdtemp(prefix="hhpartial-"))
        self.addCleanup(shutil.rmtree, str(self.home), True)
        self.cfg = load_config(home=self.home)
        self.cfg["housekeeper_lock"] = str(self.home / ".housekeeper.lock")
        self.cfg["data_dir"] = str(self.home / "rv")
        self.store = VacuumStore(self.cfg, home=self.home)
        self.seen = []
        self.engine = VacuumEngine(self.cfg, home=self.home, on_step=self.seen.append)

    def run_watch(self, dry_run: bool = False):
        """Run a watch tick with the disk sample and the thresholds stubbed."""
        from unittest.mock import patch

        sample = {"disk_free_gb": 100.0, "disk_sample_ok": True, "load1": 1.0}
        with patch("vacuum.engine.sample_mac", return_value=sample):
            with patch("vacuum.engine.evaluate_hits", return_value=[]):
                return self.engine.run_watch_tick({}, None, dry_run=dry_run)

    def test_a_step_reports_the_run_so_far(self):
        record, _hits, _cleaned = self.run_watch()
        self.assertEqual(len(self.seen), 1)
        self.assertEqual(self.seen[0].run_id, record.run_id)
        self.assertEqual(self.seen[0].steps[0].step_id, "resource_sample")

    def test_the_store_keeps_the_in_progress_copy(self):
        self.run_watch()
        self.store.write_partial_run(self.seen[-1])
        partial = self.store.load_partial_run()
        self.assertEqual(partial["run_id"], self.seen[-1].run_id)
        self.assertTrue(partial["steps"])

    def test_a_peer_lock_skip_cannot_erase_or_hide_the_holders_checkpoint(self):
        holder = RunRecord("holder", TriggerKind.FULL, started_at=100)
        holder.current_step = "pressure_apps_deps"
        holder.current_target = "lane/build"
        holder.steps.append(StepResult("cache", "Cache", StepStatus.RAN, bytes_freed=123))
        holder.bytes_freed = 123
        self.store.write_partial_run(holder)
        peer = RunRecord("peer", TriggerKind.WATCH, started_at=200)
        peer.steps.append(StepResult("housekeeper_lock", "Lock", StepStatus.SKIPPED))
        peer.finish()
        self.store.append_run(peer)
        self.store.clear_partial_run(peer.run_id)
        self.assertEqual(self.store.load_partial_run()["run_id"], "holder")
        self.assertIsNone(self.store.last_run_for("watch"))
        with patch("vacuum.alerts.launchd_loaded", return_value=False):
            status = build_status(self.store, self.cfg, now=201)
        self.assertEqual(status["partial_run"]["run_id"], "holder")
        self.assertEqual(status["partial_run"]["current_step"], "pressure_apps_deps")
        self.assertEqual(status["partial_run"]["bytes_freed"], 123)

    def test_legacy_ok_lock_skip_does_not_replace_the_completed_cadence(self):
        done = RunRecord("done", TriggerKind.FULL, started_at=100)
        done.finish()
        self.store.append_run(done)
        peer = RunRecord("peer", TriggerKind.FULL, started_at=200)
        peer.steps.append(StepResult("housekeeper_lock", "Lock", StepStatus.SKIPPED))
        peer.finish()
        peer.outcome = "ok"  # Older writers used ok for this skipped run.
        self.store.append_run(peer)
        self.assertEqual(self.store.last_run_for("full")["run_id"], "done")

    def test_a_dry_run_writes_no_partial_record(self):
        # The dry-run contract: a plan reports what it would do and writes
        # nothing.  A plan has reclaimed nothing, so there is nothing to
        # record.
        self.run_watch(dry_run=True)
        self.assertEqual(self.seen, [])

    def test_a_finished_run_clears_the_partial_record(self):
        record, _hits, _cleaned = self.run_watch()
        self.store.write_partial_run(record)
        self.store.append_run(record)
        self.store.clear_partial_run()
        self.assertEqual(self.store.load_partial_run(), {})

    def test_the_status_shows_the_partial_run(self):
        record, _hits, _cleaned = self.run_watch()
        self.store.write_partial_run(record)
        with patch("vacuum.alerts.launchd_loaded", return_value=False):
            status = build_status(self.store, self.cfg, now=time.time())
        self.assertIsNotNone(status["partial_run"])
        self.assertEqual(status["partial_run"]["run_id"], record.run_id)

    def test_a_finished_run_leaves_no_partial_in_the_status(self):
        record, _hits, _cleaned = self.run_watch()
        self.store.append_run(record)
        self.store.clear_partial_run()
        with patch("vacuum.alerts.launchd_loaded", return_value=False):
            status = build_status(self.store, self.cfg, now=time.time())
        self.assertIsNone(status["partial_run"])

    def test_a_partial_older_than_a_completed_run_is_ignored(self):
        # A run that finishes through a path that never clears the partial
        # copy (the CLI's --run-now) must not be overwritten by a killed tick
        # that came before it.
        import dataclasses

        killed, _hits, _cleaned = self.run_watch()
        self.store.write_partial_run(killed)
        later = dataclasses.replace(killed, run_id="later-run", started_at=killed.started_at + 60)
        self.store.append_run(later)
        with patch("vacuum.alerts.launchd_loaded", return_value=False):
            status = build_status(self.store, self.cfg, now=time.time())
        self.assertIsNone(status["partial_run"])

    def test_a_partial_newer_than_every_completed_run_is_kept(self):
        import dataclasses

        done, _hits, _cleaned = self.run_watch()
        self.store.append_run(done)
        killed = dataclasses.replace(done, run_id="killed-run", started_at=done.started_at + 60)
        self.store.write_partial_run(killed)
        with patch("vacuum.alerts.launchd_loaded", return_value=False):
            status = build_status(self.store, self.cfg, now=time.time())
        self.assertEqual(status["partial_run"]["run_id"], "killed-run")


class TestStoreTemporaryFiles(unittest.TestCase):
    """HH-274: the store's temporary files.

    `_atomic_write` writes `<file>.<32 hex>.tmp` and renames it into place.  A
    write that failed left that file behind, and so does a process that dies
    between the write and the rename (the tick watchdog's `os._exit`), and
    every write picks a new name, so they piled up in the Maintain folder.  A
    failed write now removes its own, and every tick sweeps the ones an hour
    old.
    """

    HEX = "1c0465eaec4843ff817eb9f2d30ea4de"

    def setUp(self) -> None:
        self.home = Path(tempfile.mkdtemp(prefix="hhtemps-"))
        self.addCleanup(shutil.rmtree, str(self.home), True)
        self.cfg = load_config(home=self.home)
        self.cfg["housekeeper_lock"] = str(self.home / ".housekeeper.lock")
        self.cfg["data_dir"] = str(self.home / "rv")
        self.store = VacuumStore(self.cfg, home=self.home)
        self.data = self.store.data_dir
        self.two_hours_ago = time.time() - 2 * 3600

    def temps(self) -> list:
        return sorted(p.name for p in self.data.iterdir() if p.name.endswith(".tmp"))

    def leftover(self, name: str, text: str = "{}", old: bool = True) -> Path:
        path = self.data / name
        path.write_text(text, encoding="utf-8")
        if old:
            os.utime(path, (self.two_hours_ago, self.two_hours_ago))
        return path

    def quiet_tick(self, now: float, **intervals: float) -> None:
        """Set the cadences so only the ones named are due."""
        self.cfg["intervals_seconds"] = {"watch": 99999, "janitor": 99999, "full": 99999, **intervals}
        for kind in ("watch", "janitor", "full"):
            if kind not in intervals:
                self.store.touch_scheduler(f"last_{kind}", now)

    # A write that fails.

    def test_a_write_that_fails_removes_its_temporary_file_and_raises(self):
        """A full disk: the temporary file was created and half written when
        the write failed.  It is removed, the error goes on up, and the old
        file is left as it was."""
        self.store.clear_partial_run()
        before = self.store.partial_run_path.read_text(encoding="utf-8")
        path_cls = type(self.store.partial_run_path)
        real_write_text = path_cls.write_text

        def disk_full(path, text, *args, **kwargs):
            real_write_text(path, text[:7], *args, **kwargs)
            raise OSError(errno.ENOSPC, "No space left on device")

        with patch.object(path_cls, "write_text", disk_full):
            with self.assertRaises(OSError) as raised:
                self.store.write_partial_run(RunRecord("cut", TriggerKind.FULL, started_at=100))
        self.assertEqual(raised.exception.errno, errno.ENOSPC)
        self.assertEqual(self.temps(), [])
        self.assertEqual(self.store.partial_run_path.read_text(encoding="utf-8"), before)

    def test_a_rename_that_fails_removes_its_temporary_file_and_raises(self):
        """The temporary file holds the whole record when the rename fails.  It
        is removed all the same, and the error goes on up."""
        self.store.publish_status({"before": True})
        before = self.store.status_path.read_text(encoding="utf-8")
        path_cls = type(self.store.status_path)
        with patch.object(path_cls, "replace", side_effect=OSError(errno.EXDEV, "Cross-device link")):
            with self.assertRaises(OSError) as raised:
                self.store.publish_status({"after": True})
        self.assertEqual(raised.exception.errno, errno.EXDEV)
        self.assertEqual(self.temps(), [])
        self.assertEqual(self.store.status_path.read_text(encoding="utf-8"), before)

    def test_an_interrupted_write_removes_its_temporary_file_and_frees_the_lock(self):
        """KeyboardInterrupt is not an Exception, and the cleanup runs for it
        too.  The store lock is let go, so the next write goes through."""
        path_cls = type(self.store.state_path)
        with patch.object(path_cls, "replace", side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                self.store.touch_scheduler("last_watch", 100)
        self.assertEqual(self.temps(), [])
        self.assertFalse(self.store.state_path.exists())
        self.store.touch_scheduler("last_watch", 200)
        self.assertEqual(self.store.scheduler_state(), {"last_watch": 200})
        self.assertEqual(self.temps(), [])

    def test_every_file_the_store_writes_is_one_the_sweep_knows(self):
        """The sweep matches the store's own file names only, so a new file
        written through `_atomic_write` has to join `STORE_FILES` or its
        stranded temporary files would never be removed."""
        from vacuum.store import STORE_FILES

        written = []
        real = VacuumStore._atomic_write

        def spy(path, data):
            written.append(Path(path).name)
            real(path, data)

        record = RunRecord("r", TriggerKind.WATCH, started_at=100)
        with patch.object(VacuumStore, "_atomic_write", staticmethod(spy)):
            self.store.append_run(record)
            self.store.write_partial_run(record)
            self.store.clear_partial_run(record.run_id)
            self.store.touch_scheduler("last_watch", 100)
            self.store.merge_scheduler_state({"prev_disk_free_gb": 100.0})
            self.store.publish_status({})
            self.store.save_alert_state({})
            self.store.save_step_toggles({"npm_cache": False})
            self.store.save_config_value("history_max_runs", 50)
            self.store.save_coolify_host("")
        self.assertEqual(set(written), set(STORE_FILES))
        self.assertEqual(self.temps(), [])

    # The sweep.

    def test_the_sweep_removes_only_old_temporary_files_of_the_stores_own_files(self):
        """Only `<store file>.<32 lowercase hex>.tmp`, only plain files, never
        through a link, and only those an hour old.  The wedge banner's own
        temporary files have their own sweeper and are left alone, as are the
        lane doctor's fixed-name one, the store lock and the store's files."""
        from vacuum.store import STALE_TEMP_SECONDS, STORE_FILES

        self.assertEqual(STALE_TEMP_SECONDS, 3600.0)
        stranded = [self.leftover(f"{name}.{self.HEX}.tmp", '{"run_id": "killed"}') for name in STORE_FILES]
        stranded.append(self.leftover(f"partial-run.json.{'0' * 32}.tmp", ""))
        fresh = self.leftover(f"partial-run.json.{'a' * 32}.tmp", old=False)
        kept = [
            self.leftover(name)
            for name in (
                ".watchdog-wedge-banner.json.4242.deadbeef.tmp",
                "lane-doctor-report.json.tmp",
                f"partial-run.json.{self.HEX[:31]}.tmp",
                f"partial-run.json.{self.HEX}0.tmp",
                # Upper case is not what `_atomic_write` writes.  Their hex is
                # used by no other name here, because the Mac's disk ignores
                # case and would make them the same file as a stranded one.
                f"partial-run.json.{'ABCDEF0123456789' * 2}.tmp",
                f"partial-run.json.{'7' * 32}.TMP",
                f"partial-run.json.{self.HEX}.tmp.bak",
                f".partial-run.json.{self.HEX}.tmp",
                f"other.json.{self.HEX}.tmp",
                ".store.lock",
                "partial-run.json",
                "history.json",
            )
        ]
        folder = self.data / f"status.json.{'b' * 32}.tmp"
        folder.mkdir()
        os.utime(folder, (self.two_hours_ago, self.two_hours_ago))
        target = self.home / "outside.json"
        target.write_text("keep", encoding="utf-8")
        os.utime(target, (self.two_hours_ago, self.two_hours_ago))
        link = self.data / f"history.json.{'c' * 32}.tmp"
        link.symlink_to(target)
        os.utime(link, (self.two_hours_ago, self.two_hours_ago), follow_symlinks=False)

        self.assertEqual(self.store.prune_stale_temps(), len(stranded))
        for path in stranded:
            self.assertFalse(path.exists(), path.name)
        for path in [fresh, *kept]:
            self.assertTrue(path.exists(), path.name)
        self.assertTrue(folder.is_dir())
        self.assertTrue(link.is_symlink())
        self.assertEqual(target.read_text(encoding="utf-8"), "keep")
        self.assertEqual(self.store.prune_stale_temps(), 0)

    def test_the_age_limit_and_the_clock_can_be_given(self):
        path = self.leftover(f"config.json.{'d' * 32}.tmp", old=False)
        self.assertEqual(self.store.prune_stale_temps(max_age_seconds=3600), 0)
        self.assertTrue(path.exists())
        later = time.time() + 2 * 3600
        self.assertEqual(self.store.prune_stale_temps(max_age_seconds=3600, now=lambda: later), 1)
        self.assertFalse(path.exists())

    def test_a_sweep_that_cannot_look_or_remove_never_raises(self):
        path = self.leftover(f"alert-state.json.{'e' * 32}.tmp")
        with patch("vacuum.store.os.scandir", side_effect=PermissionError(errno.EACCES, "sealed")):
            self.assertEqual(self.store.prune_stale_temps(), 0)
        with patch("vacuum.store.os.unlink", side_effect=PermissionError(errno.EACCES, "sealed")):
            self.assertEqual(self.store.prune_stale_temps(), 0)
        self.assertTrue(path.exists())
        self.assertEqual(self.store.prune_stale_temps(), 1)

    def test_the_sweep_holds_the_store_lock_and_gives_up_quietly_when_it_is_busy(self):
        """A writer that holds the store lock may be between its temporary
        file and its rename, so the sweep removes nothing until it has the
        lock.  The lock's bounded wait runs out at once here, and the sweep
        says it removed nothing rather than raising."""
        import fcntl as _fcntl

        path = self.leftover(f"scheduler-state.json.{'f' * 32}.tmp")
        with open(self.store._lock_path, "a+", encoding="utf-8") as peer:
            _fcntl.flock(peer.fileno(), _fcntl.LOCK_EX | _fcntl.LOCK_NB)
            try:
                with patch("vacuum.store.time") as clock:
                    clock.monotonic.side_effect = [0.0, 10.0]
                    self.assertEqual(self.store.prune_stale_temps(), 0)
            finally:
                _fcntl.flock(peer.fileno(), _fcntl.LOCK_UN)
        self.assertTrue(path.exists())
        self.assertEqual(self.store.prune_stale_temps(), 1)
        self.assertFalse(path.exists())

    def test_publish_and_alert_writes_hold_the_store_lock(self):
        """`publish_status` and `save_alert_state` used to write without the
        lock, so the sweep could remove a live write's temporary file when
        the write stalled past the age limit.  Both now write under the lock:
        a peer cannot take it while either write is between its temporary
        file and its rename."""
        import fcntl as _fcntl

        held = []
        real = VacuumStore._atomic_write

        def spy(path, data):
            with open(self.store._lock_path, "a+", encoding="utf-8") as peer:
                try:
                    _fcntl.flock(peer.fileno(), _fcntl.LOCK_EX | _fcntl.LOCK_NB)
                except BlockingIOError:
                    held.append(Path(path).name)
                else:
                    _fcntl.flock(peer.fileno(), _fcntl.LOCK_UN)
            real(path, data)

        with patch.object(VacuumStore, "_atomic_write", staticmethod(spy)):
            self.store.publish_status({})
            self.store.save_alert_state({})
        self.assertEqual(held, ["status.json", "alert-state.json"])
        self.assertEqual(self.temps(), [])

    def test_a_failed_sweep_reports_its_reason_to_stderr(self):
        """A sweep that cannot look removes nothing and still never raises,
        but the failure is on stderr now, not swallowed: a sweep that has
        silently stopped working is how the stranded files piled up."""
        path = self.leftover(f"alert-state.json.{'9' * 32}.tmp")
        err = io.StringIO()
        with patch("vacuum.store.os.scandir", side_effect=PermissionError(errno.EACCES, "sealed")), (
            contextlib.redirect_stderr(err)
        ):
            self.assertEqual(self.store.prune_stale_temps(), 0)
        self.assertIn("stale-temp sweep", err.getvalue())
        self.assertIn("PermissionError", err.getvalue())
        self.assertTrue(path.exists())

    def test_a_tick_logs_how_many_the_sweep_removed(self):
        """The tick keeps the sweep's count: a tick whose sweep removed a
        stranded file says so on stderr, so the removals are visible in the
        log the same way a failed sweep's reason is."""
        from vacuum.scheduler import run_scheduler_tick

        now = time.time()
        self.quiet_tick(now)
        stranded = self.leftover(f"partial-run.json.{'4' * 32}.tmp", '{"run_id": "killed"}')
        err = io.StringIO()
        with patch("vacuum.alerts.launchd_loaded", return_value=True), patch(
            "vacuum.alerts.notify_macos"
        ), contextlib.redirect_stderr(err):
            run_scheduler_tick(self.store, now=now)
        self.assertFalse(stranded.exists())
        self.assertIn("stale-temp sweep removed 1 file(s)", err.getvalue())

    # The tick.

    def test_a_tick_sweeps_before_its_run_starts(self):
        from vacuum.scheduler import run_scheduler_tick

        now = time.time()
        self.quiet_tick(now, watch=1)
        stranded = self.leftover(f"partial-run.json.{'1' * 32}.tmp", '{"run_id": "killed"}')
        fresh = self.leftover(f"partial-run.json.{'2' * 32}.tmp", old=False)
        record = RunRecord("w", TriggerKind.WATCH, started_at=now)
        record.finish(0, summary="watch")
        seen_at_run = []

        def run_watch_tick(*_args, **_kwargs):
            seen_at_run.append(stranded.exists())
            return record, [], False

        with patch("vacuum.scheduler.VacuumEngine") as engine_cls, patch(
            "vacuum.alerts.launchd_loaded", return_value=True
        ), patch("vacuum.alerts.notify_macos"):
            engine_cls.return_value.run_watch_tick.side_effect = run_watch_tick
            run_scheduler_tick(self.store, now=now)
        self.assertEqual(seen_at_run, [False])
        self.assertFalse(stranded.exists())
        self.assertTrue(fresh.exists())

    def test_a_sweep_that_fails_never_stops_the_tick(self):
        from vacuum.scheduler import run_scheduler_tick

        now = time.time()
        self.quiet_tick(now)
        with patch.object(self.store, "prune_stale_temps", side_effect=RuntimeError("sweep broke")) as sweep, patch(
            "vacuum.alerts.launchd_loaded", return_value=True
        ), patch("vacuum.alerts.notify_macos"):
            result = run_scheduler_tick(self.store, now=now)
        sweep.assert_called_once_with()
        self.assertIn("status", result)
        self.assertTrue(self.store.status_path.is_file())

    def test_a_dry_run_tick_removes_nothing(self):
        from vacuum.scheduler import run_scheduler_tick

        now = time.time()
        self.quiet_tick(now)
        stranded = self.leftover(f"partial-run.json.{'3' * 32}.tmp")
        with patch("vacuum.alerts.launchd_loaded", return_value=True), patch("vacuum.alerts.notify_macos"):
            result = run_scheduler_tick(self.store, now=now, dry_run=True)
        self.assertTrue(result["dry_run"])
        self.assertTrue(stranded.exists())


class TestTickBudget(unittest.TestCase):
    """The reclaim budget has to fit inside the tick the watchdog kills.

    The two numbers used to be written down in two files, so a change to one
    could leave the other too small -- and a reclaim step that overruns the
    watchdog gets cut off mid-work.  The budget is now derived from the
    watchdog, and these tests hold the two together.
    """

    def test_the_budget_is_derived_from_the_watchdog(self):
        from vacuum.config import TICK_WATCHDOG_SEC
        from vacuum.engine import (
            _RECLAIM_BUDGET_SECONDS,
            _RECLAIM_GRACE_SECONDS,
            _RECLAIM_RESERVE_SECONDS,
        )

        self.assertEqual(
            _RECLAIM_BUDGET_SECONDS,
            int(TICK_WATCHDOG_SEC) - _RECLAIM_GRACE_SECONDS - _RECLAIM_RESERVE_SECONDS,
        )

    def test_the_budget_plus_the_grace_stays_inside_the_watchdog(self):
        from vacuum.config import TICK_WATCHDOG_SEC
        from vacuum.engine import _RECLAIM_BUDGET_SECONDS, _RECLAIM_GRACE_SECONDS

        self.assertLess(
            _RECLAIM_BUDGET_SECONDS + _RECLAIM_GRACE_SECONDS,
            TICK_WATCHDOG_SEC,
            "a reclaim that overruns the watchdog gets cut off mid-work",
        )

    def test_maintain_arms_the_same_watchdog_the_engine_derives_from(self):
        import maintain
        from vacuum.config import TICK_WATCHDOG_SEC

        self.assertEqual(maintain.TICK_WATCHDOG_SEC, TICK_WATCHDOG_SEC)

    def test_the_watchdog_config_is_a_leaf_module(self):
        """maintain.py imports the watchdog number from vacuum.config before
        the watchdog is armed, because the number has to be known to arm it.

        That is only safe while vacuum.config stays a leaf module.  It must
        not pull in the engine, which is where the 17-minute import wedge
        lived, and a wedge there would happen before any watchdog was armed.
        """
        code = (
            "import sys; sys.path.insert(0, %r); import vacuum.config; "
            "print('vacuum.engine' in sys.modules)" % str(REPO / "scripts")
        )
        out = subprocess.run(
            [sys.executable, "-c", code], capture_output=True, text=True, timeout=120
        )
        self.assertEqual(out.stdout.strip(), "False", out.stderr)


class TestTickStoppedReclaim(unittest.TestCase):
    """A reclaim the tick's budget stopped still freed bytes, and the run has
    to say so.

    The cleaner prints its report when it finishes.  A cleaner the tick's
    budget killed never gets there, so the parent used to throw the whole
    step away and the run was recorded as zero bytes freed.  That is how a
    reclaim that really deleted gigabytes looked like a reclaim that did
    nothing at all, on a disk that was visibly full.
    """

    def _engine(self, readings):
        from vacuum.engine import VacuumEngine
        from vacuum.config import load_config

        home = Path(tempfile.mkdtemp(prefix="hhtick-"))
        self.addCleanup(shutil.rmtree, str(home), True)
        cfg = load_config(home=home)
        cfg["housekeeper_lock"] = str(home / ".housekeeper.lock")
        cleaner = home / "hoghunter-clean"
        cleaner.write_text("#!/bin/sh\n", encoding="utf-8")
        cleaner.chmod(0o755)
        cfg["hoghunter_clean"] = str(cleaner)
        left = list(readings)

        def fake_free() -> int:
            return left.pop(0) if len(left) > 1 else left[0]

        return VacuumEngine(cfg, home=home, disk_free=fake_free)

    def test_a_cleaner_the_tick_stopped_reports_what_it_actually_freed(self):
        engine = self._engine([100 * 1024 ** 3, 100 * 1024 ** 3 + 500 * 1024 ** 2])
        with patch("vacuum.engine._run_in_own_group", return_value=(-1, "", "", True)):
            freed, reason, status = engine._hoghunter_reclaim("cheap")
        self.assertEqual(freed, 500 * 1024 ** 2)
        self.assertEqual(status, StepStatus.FAILED)
        self.assertIn("measured", reason)

    def test_a_cleaner_the_tick_stopped_never_reports_a_negative(self):
        """The host can write more while the reclaim works, so the net change
        can be negative.  A negative number reaches the panel as
        "reclaimed -51.2 MB", which reads as a bug."""
        engine = self._engine([100 * 1024 ** 3, 99 * 1024 ** 3])
        with patch("vacuum.engine._run_in_own_group", return_value=(-1, "", "", True)):
            freed, _reason, _status = engine._hoghunter_reclaim("cheap")
        self.assertEqual(freed, 0)

    def test_a_cleaner_the_tick_stopped_is_marked_incomplete(self):
        """The reclaim did not finish, so the run is a partial one even when
        it freed something."""
        engine = self._engine([100 * 1024 ** 3, 101 * 1024 ** 3])
        with patch("vacuum.engine._run_in_own_group", return_value=(-1, "", "", True)):
            engine._hoghunter_reclaim("cheap")
        self.assertTrue(engine._step_incomplete)

    def test_the_disk_measurement_is_injectable(self):
        from vacuum.engine import VacuumEngine
        from vacuum.config import load_config

        home = Path(tempfile.mkdtemp(prefix="hhtick-"))
        self.addCleanup(shutil.rmtree, str(home), True)
        engine = VacuumEngine(load_config(home=home), home=home, disk_free=lambda: 42)
        self.assertEqual(engine._disk_free(), 42)

    def test_a_child_the_tick_stopped_keeps_the_output_it_printed(self):
        """The child was killed because the tick ran out of time.  Its output
        is handed back rather than raising, because raising threw the whole
        step away and the step is what reports the bytes."""
        from vacuum import budget as work
        from vacuum.engine import _run_in_own_group

        # The budget is long enough for the interpreter to start and print,
        # and the child then sleeps, so the timeout closes with the output
        # already written.  A budget shorter than the interpreter's startup
        # would kill it before it printed, and the assertion on the preserved
        # output would fail intermittently.
        with work.scope(work.WorkBudget(1.5)):
            code, out, err, timed_out = _run_in_own_group(
                [sys.executable, "-c", "import time; print('started', flush=True); time.sleep(5)"],
                30,
            )
        self.assertTrue(timed_out)
        self.assertEqual(code, -1)
        self.assertIn("started", out, err)


class TestHousekeeperLock(unittest.TestCase):
    """The lock that keeps two reclaimers off the same files.

    The owner file is what makes a killed holder recoverable at once.  The
    watchdog in scripts/maintain.py exits with os._exit, which skips the
    lock's __exit__, so the lock directory used to survive a killed tick and
    every tick after it reported "peer holds lock" until the two hour stale
    window expired.  The Hog Hunter vacuum had not completed a tick in six
    days because of it.
    """

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.lock_path = Path(self.tmp.name) / ".housekeeper.lock"
        os.environ.pop("HOUSEKEEPER_LOCK_OWNER", None)

    def tearDown(self):
        os.environ.pop("HOUSEKEEPER_LOCK_OWNER", None)
        self.tmp.cleanup()

    def _owner_record(self, pid=None, host=None, start=None):
        """A well formed owner record: the shape this protocol publishes.

        The tests below used to write a bare ``{"pid": ...}``, which is not a
        record any implementation of this protocol accepts:  it names no
        host, no start time and no lock.  A record the readers reject is not
        evidence of anything, so those cases were passing without testing
        what they claimed to test.
        """
        import socket

        from vacuum.lock import _process_start_token

        if pid is None:
            pid = 999999
        if host is None:
            host = socket.gethostname()
        if start is None:
            # A pid that is not alive has no start time of its own, so a
            # placeholder stands in for it:  the record only has to be well
            # formed, and a dead pid is proven gone without reading a token.
            start = _process_start_token(pid) or "Mon Jan  1 00:00:00 2024"
        return {
            "pid": pid,
            "host": host,
            "acquired_at": time.time(),
            "lock": str(self.lock_path),
            "start": start,
        }

    def _write_owner_record(self, **kwargs):
        from vacuum.lock import owner_path_for

        owner_path_for(self.lock_path).write_text(json.dumps(self._owner_record(**kwargs)))

    def _live_process_pid(self):
        """The pid of a live process that is not this one.

        The "our own pid" guard decides the case before the start token is
        ever read, so a reused-pid case needs a holder that is somebody
        else.
        """
        child = subprocess.Popen(["sleep", "30"])

        def cleanup():
            child.terminate()
            try:
                child.wait(timeout=10)
            except subprocess.TimeoutExpired:
                child.kill()

        self.addCleanup(cleanup)
        return child.pid

    def test_exact_utc_token_still_checks_acquisition_time(self):
        from vacuum import lock

        token = "Tue Nov  3 12:00:00 2026"
        started = lock._start_token_epoch(token)
        owner = self._owner_record(pid=12345, start=token)
        self.lock_path.mkdir()
        owner_path = lock.owner_path_for(self.lock_path)
        for recorded, acquired, sane, expected in [
            (token, started - 10, True, True),
            (token, started + 10, True, False),
            (token, started - 10, False, False),
            ("Sun Nov  1 12:00:00 2026", started - 10, False, True),
        ]:
            with self.subTest(acquired=acquired, sane=sane):
                owner["acquired_at"] = acquired
                owner["start"] = recorded
                owner_path.write_text(json.dumps(owner))
                # The acquisition matches its filesystem publication, except
                # for the deliberate invalid-metadata fallback case.
                mtime = acquired if sane else acquired + 100
                os.utime(self.lock_path, (mtime, mtime))
                os.utime(owner_path, (mtime + 1, mtime + 1))
                with patch.object(lock, "_pid_alive", return_value=True), \
                     patch.object(lock, "_process_start_token", return_value=token), \
                     patch.object(lock.time, "time", return_value=started + 100):
                    self.assertEqual(lock._owner_is_gone(owner, self.lock_path, owner_path), expected)

    def test_acquire_writes_an_owner_file_beside_the_lock(self):
        from vacuum.lock import HousekeeperLock, owner_path_for

        with HousekeeperLock(self.lock_path):
            owner = owner_path_for(self.lock_path)
            self.assertTrue(owner.is_file(), "the owner file records who holds the lock")
            data = json.loads(owner.read_text())
            self.assertEqual(data["pid"], os.getpid())

    def test_the_owner_record_has_exactly_the_shape_the_protocol_publishes(self):
        # All four implementations of this protocol publish the SAME shape.
        # A record one of them calls malformed and the other calls usable
        # leaves them with conflicting ownership decisions about one lock.
        from vacuum.lock import HousekeeperLock, owner_path_for

        with HousekeeperLock(self.lock_path):
            data = json.loads(owner_path_for(self.lock_path).read_text())
            self.assertEqual(
                set(data),
                {"pid", "host", "acquired_at", "lock", "start"},
                "every implementation of this protocol publishes the same shape",
            )

    def test_the_owner_record_carries_the_start_time_of_this_process(self):
        # The start time travels with the pid, because a pid the kernel has
        # since handed to somebody else would otherwise look exactly like a
        # live holder.
        from vacuum.lock import HousekeeperLock, _process_start_token, owner_path_for

        with HousekeeperLock(self.lock_path):
            data = json.loads(owner_path_for(self.lock_path).read_text())
            self.assertEqual(
                data["start"],
                _process_start_token(os.getpid()),
                "the record carries the start time of the process that holds the lock",
            )

    def test_the_owner_record_is_private_to_the_user(self):
        # The record names a pid and a host and sits in a shared directory.
        from vacuum.lock import HousekeeperLock, owner_path_for

        with HousekeeperLock(self.lock_path):
            owner = owner_path_for(self.lock_path)
            self.assertEqual(
                owner.stat().st_mode & 0o777,
                0o600,
                "the owner record is private to the user",
            )

    def test_the_lock_directory_stays_empty_for_the_shell_rmdir(self):
        # ~/apps/mac-auto-cleanup.sh releases the lock with a plain rmdir, and
        # rmdir refuses a directory that has anything in it.  An owner file
        # inside the lock would make the shell's release silently fail and
        # leak the lock forever.
        from vacuum.lock import HousekeeperLock, owner_path_for

        with HousekeeperLock(self.lock_path):
            self.assertEqual(list(self.lock_path.iterdir()), [])
            self.assertTrue(owner_path_for(self.lock_path).is_file())

    def test_release_removes_the_owner_file(self):
        from vacuum.lock import HousekeeperLock, owner_path_for

        with HousekeeperLock(self.lock_path):
            pass
        self.assertFalse(owner_path_for(self.lock_path).exists())
        self.assertFalse(self.lock_path.exists())

    def test_a_lock_whose_owner_is_gone_is_taken_over_at_once(self):
        from vacuum.lock import HousekeeperLock

        self.lock_path.mkdir(parents=True)
        # A pid above the system maximum cannot name a live process, so this
        # is what a lock left behind by a killed tick looks like.
        self._write_owner_record(pid=999999)

        with HousekeeperLock(self.lock_path):
            self.assertTrue(self.lock_path.is_dir(), "the dead owner's lock was taken over")

    def test_a_lock_whose_owner_is_alive_is_refused(self):
        from vacuum.lock import HousekeeperLock, LockHeld

        self.lock_path.mkdir(parents=True)
        self._write_owner_record(pid=os.getpid())

        with self.assertRaises(LockHeld):
            with HousekeeperLock(self.lock_path):
                pass

    def test_a_reused_pid_is_taken_over_at_once(self):
        # The kernel hands a pid to somebody else once the original exits, and
        # a reused pid that is ALIVE looks exactly like a live holder.  The
        # start time is what tells the two apart.
        from vacuum.lock import HousekeeperLock

        pid = self._live_process_pid()
        self.lock_path.mkdir(parents=True)
        self._write_owner_record(pid=pid, start="Mon Jan  1 00:00:00 2024")

        with HousekeeperLock(self.lock_path):
            self.assertTrue(
                self.lock_path.is_dir(),
                "a reused pid is taken over at once, not after the stale window",
            )

    def test_a_live_holder_with_the_right_start_time_is_refused(self):
        from vacuum.lock import HousekeeperLock, LockHeld, _process_start_token

        pid = self._live_process_pid()
        self.lock_path.mkdir(parents=True)
        self._write_owner_record(pid=pid, start=_process_start_token(pid))

        with self.assertRaises(LockHeld):
            with HousekeeperLock(self.lock_path):
                pass

    def test_an_owner_record_without_the_start_time_is_not_evidence(self):
        # A record that is not the record this protocol publishes names no
        # holder, so the age rule decides.
        import socket

        from vacuum.lock import HousekeeperLock, LockHeld, owner_path_for

        self.lock_path.mkdir(parents=True)
        owner_path_for(self.lock_path).write_text(
            json.dumps({"pid": 999999, "host": socket.gethostname()})
        )

        with self.assertRaises(LockHeld):
            with HousekeeperLock(self.lock_path):
                pass

    def test_an_owner_record_with_an_unknown_key_is_not_evidence(self):
        from vacuum.lock import HousekeeperLock, LockHeld, owner_path_for

        self.lock_path.mkdir(parents=True)
        record = self._owner_record(pid=999999)
        record["extra"] = "not part of the record"
        owner_path_for(self.lock_path).write_text(json.dumps(record))

        with self.assertRaises(LockHeld):
            with HousekeeperLock(self.lock_path):
                pass

    def test_an_owner_record_with_a_boolean_pid_is_not_evidence(self):
        from vacuum.lock import HousekeeperLock, LockHeld, owner_path_for

        self.lock_path.mkdir(parents=True)
        record = self._owner_record(pid=999999)
        record["pid"] = True
        owner_path_for(self.lock_path).write_text(json.dumps(record))

        with self.assertRaises(LockHeld):
            with HousekeeperLock(self.lock_path):
                pass

    def test_a_fresh_lock_with_no_owner_file_is_not_taken_over(self):
        # The shell holder never writes an owner file, so a missing one is not
        # proof of anything.  The age rule decides.
        from vacuum.lock import HousekeeperLock, LockHeld

        self.lock_path.mkdir(parents=True)
        with self.assertRaises(LockHeld):
            with HousekeeperLock(self.lock_path):
                pass

    def test_a_stale_lock_with_no_owner_file_is_still_taken_over(self):
        from vacuum.lock import HousekeeperLock

        self.lock_path.mkdir(parents=True)
        old = time.time() - (121 * 60)
        os.utime(self.lock_path, (old, old))
        with HousekeeperLock(self.lock_path):
            self.assertTrue(self.lock_path.is_dir())

    def test_force_release_gives_the_lock_back(self):
        from vacuum.lock import HousekeeperLock, force_release, owner_path_for

        lock = HousekeeperLock(self.lock_path)
        lock.__enter__()
        self.assertTrue(self.lock_path.is_dir())

        self.assertTrue(force_release(), "force_release releases the lock this process holds")
        self.assertFalse(self.lock_path.exists())
        self.assertFalse(owner_path_for(self.lock_path).exists())

    def test_force_release_leaves_a_peers_lock_alone(self):
        from vacuum.lock import HousekeeperLock, force_release

        self.lock_path.mkdir(parents=True)
        self._write_owner_record(pid=999999)

        self.assertFalse(force_release(), "a lock this process does not hold is not released")
        self.assertTrue(self.lock_path.is_dir())

    def test_a_leftover_owner_file_does_not_unlock_a_fresh_lock(self):
        # The shell holder never writes an owner file, so an owner file left
        # beside the lock can name a pid that is long gone.  Reading it as the
        # current holder would let a fresh, live lock be taken over.  The
        # owner file only describes the holder when it is STRICTLY newer than
        # the lock directory.
        from vacuum.lock import HousekeeperLock, LockHeld, owner_path_for

        self.lock_path.mkdir(parents=True)
        owner = owner_path_for(self.lock_path)
        self._write_owner_record(pid=999999)
        # The lock directory is newer than the owner file, so the owner file
        # is a leftover from an earlier holder.
        now = time.time()
        os.utime(owner, (now - 600, now - 600))
        os.utime(self.lock_path, (now, now))

        with self.assertRaises(LockHeld):
            with HousekeeperLock(self.lock_path):
                pass

    def test_a_stale_lock_is_moved_aside_and_leaves_nothing_behind(self):
        # The takeover is a rename, not a remove and a create: checking that
        # a lock is stale and then removing it is two steps, and two
        # reclaimers can interleave them so that both end up believing they
        # hold it.  Moving it aside lets only one caller win.
        from vacuum.lock import HousekeeperLock

        self.lock_path.mkdir(parents=True)
        old = time.time() - (121 * 60)
        os.utime(self.lock_path, (old, old))

        with HousekeeperLock(self.lock_path):
            self.assertTrue(self.lock_path.is_dir())
            leftovers = [p for p in Path(self.tmp.name).iterdir() if ".stale-" in p.name]
            self.assertEqual(leftovers, [], "a taken-over stale lock leaves no moved-aside copy")

    def test_a_fresh_lock_that_was_displaced_is_put_back(self):
        # The move acts on whatever is at the path at that instant.  When a
        # peer had already replaced the stale lock, that is the peer's fresh
        # lock, and it is put back rather than removed.
        from vacuum.lock import HousekeeperLock

        self.lock_path.mkdir(parents=True)
        lock = HousekeeperLock(self.lock_path)
        self.assertFalse(lock._takeover(), "a fresh lock is not taken")
        self.assertTrue(self.lock_path.is_dir(), "the displaced fresh lock was put back")

    def test_a_non_empty_lock_is_put_back(self):
        # The lock is a marker: a directory with contents in it is not the
        # marker we made, so it is put back rather than removed.
        from vacuum.lock import HousekeeperLock

        self.lock_path.mkdir(parents=True)
        (self.lock_path / "leftover.txt").write_text("not ours")
        old = time.time() - (121 * 60)
        os.utime(self.lock_path, (old, old))

        lock = HousekeeperLock(self.lock_path)
        self.assertFalse(lock._takeover(), "a lock with contents in it is not taken")
        self.assertTrue(self.lock_path.is_dir())
        self.assertTrue((self.lock_path / "leftover.txt").exists())

    def test_the_put_back_refuses_an_occupied_path_and_leaves_the_peer_alone(self):
        # os.rename onto an existing EMPTY directory SUCCEEDS and replaces it,
        # and the lock marker is an empty directory, so a put-back built on a
        # plain rename replaces a third reclaimer's fresh lock while that
        # reclaimer still believes it holds the lock and sweeps at the same
        # time.  The refusal has to be the atomic one.
        from vacuum.lock import HousekeeperLock

        aside = self.lock_path.with_name(f"{self.lock_path.name}.stale-test")
        aside.mkdir(parents=True)
        self.lock_path.mkdir(parents=True)
        # The peer's lock is an empty marker, and the inode is what tells the
        # two apart: a replaced directory has a new one.
        peer_inode = self.lock_path.stat().st_ino

        lock = HousekeeperLock(self.lock_path)
        lock._put_back(aside)

        self.assertEqual(
            self.lock_path.stat().st_ino,
            peer_inode,
            "the peer's lock must not have been replaced",
        )
        self.assertTrue(aside.is_dir(), "the moved-aside copy stays where it is")

    def test_the_put_back_moves_onto_a_free_path(self):
        from vacuum.lock import HousekeeperLock

        aside = self.lock_path.with_name(f"{self.lock_path.name}.stale-test")
        aside.mkdir(parents=True)

        lock = HousekeeperLock(self.lock_path)
        lock._put_back(aside)

        self.assertTrue(self.lock_path.is_dir())
        self.assertFalse(aside.exists())

    def test_the_put_back_never_goes_through_os_rename(self):
        # os.rename is the primitive that replaces an empty directory, so a
        # put-back that used it would still have the window even with a check
        # in front of it.
        #
        # This is a macOS property.  The atomic no-replace rename is
        # renamex_np, which only macOS has, and the fallback on any other
        # platform is a check followed by a rename.  The lock this file
        # guards runs on the Mac; the suite also runs on Linux in CI, where
        # the assertion below does not hold and the weaker fallback is used.
        from vacuum import lock as lock_module

        if lock_module._renamex_np() is None:
            self.skipTest("the atomic no-replace rename is macOS-only")

        calls = []
        real_rename = lock_module.os.rename

        def spy(src, dst, *args, **kwargs):
            calls.append((str(src), str(dst)))
            return real_rename(src, dst, *args, **kwargs)

        aside = self.lock_path.with_name(f"{self.lock_path.name}.stale-test")
        aside.mkdir(parents=True)
        lock_module.os.rename = spy
        try:
            lock = lock_module.HousekeeperLock(self.lock_path)
            lock._put_back(aside)
        finally:
            lock_module.os.rename = real_rename

        self.assertEqual(calls, [], "the put-back must not go through os.rename")
        self.assertTrue(self.lock_path.is_dir(), "the put-back still moved the copy back")

    def test_the_owner_file_is_only_removed_when_it_names_the_moved_holder(self):
        # The owner file belongs to the holder we moved aside.  Removing it
        # when it names somebody else takes away the new holder's own file.
        from vacuum.lock import HousekeeperLock, owner_path_for

        self.lock_path.mkdir(parents=True)
        owner = owner_path_for(self.lock_path)
        self._write_owner_record(pid=999999)
        old = time.time() - (121 * 60)
        os.utime(self.lock_path, (old, old))

        with HousekeeperLock(self.lock_path):
            data = json.loads(owner.read_text())
            self.assertEqual(data["pid"], os.getpid(), "the new holder's own owner file is in place")

    def test_only_one_of_two_takers_wins_the_stale_lock(self):
        from vacuum.lock import HousekeeperLock, LockHeld

        self.lock_path.mkdir(parents=True)
        old = time.time() - (121 * 60)
        os.utime(self.lock_path, (old, old))

        with HousekeeperLock(self.lock_path):
            # The re-entrancy token would let a second attempt through, so it
            # is cleared to model a second, independent reclaimer.
            os.environ.pop("HOUSEKEEPER_LOCK_OWNER", None)
            with self.assertRaises(LockHeld):
                with HousekeeperLock(self.lock_path):
                    pass

    def test_a_fresh_lock_whose_owner_died_a_minute_ago_is_taken_over(self):
        # A tick killed a minute ago leaves a *fresh* directory behind.  The
        # age rule alone would refuse it, and the vacuum would keep reporting
        # "peer holds lock" until the two hour window expired -- which is the
        # six day wedge the owner file was added to undo.
        from vacuum.lock import HousekeeperLock, owner_path_for

        self.lock_path.mkdir(parents=True)
        self._write_owner_record(pid=999999)

        with HousekeeperLock(self.lock_path):
            self.assertTrue(self.lock_path.is_dir(), "the dead owner's fresh lock was taken over")

    def test_an_owner_file_with_an_unreadable_pid_does_not_break_the_acquire(self):
        # The owner file is read by a peer that wants to know whether the
        # holder is still alive.  A pid that cannot be read is no owner at
        # all, and reading it must not raise out of the lock.
        from vacuum.lock import HousekeeperLock, LockHeld, owner_path_for

        self.lock_path.mkdir(parents=True)
        record = self._owner_record(pid=999999)
        record["pid"] = "not-a-pid"
        owner_path_for(self.lock_path).write_text(json.dumps(record))

        with self.assertRaises(LockHeld):
            with HousekeeperLock(self.lock_path):
                pass

    def test_an_owner_file_with_an_unreadable_pid_does_not_break_the_release(self):
        from vacuum.lock import HousekeeperLock, owner_path_for

        lock = HousekeeperLock(self.lock_path)
        lock.__enter__()
        record = self._owner_record(pid=os.getpid())
        record["pid"] = None
        owner_path_for(self.lock_path).write_text(json.dumps(record))
        lock.__exit__(None, None, None)
        self.assertFalse(self.lock_path.exists())

    def test_the_owner_file_is_published_with_a_replace(self):
        # The owner file is published with a replace rather than written in
        # place, so a reader never sees half of it.
        from vacuum import lock as lock_module

        owner = lock_module.owner_path_for(self.lock_path)
        owner.parent.mkdir(parents=True, exist_ok=True)
        calls = []
        real_replace = lock_module.os.replace

        def spy(src, dst, *args, **kwargs):
            calls.append((str(src), str(dst)))
            return real_replace(src, dst, *args, **kwargs)

        lock_module.os.replace = spy
        try:
            lock_module._write_owner(owner, self.lock_path)
        finally:
            lock_module.os.replace = real_replace

        self.assertTrue(calls, "the owner file is published with a replace")
        src, dst = calls[-1]
        self.assertEqual(dst, str(owner))
        self.assertEqual(Path(src).parent, owner.parent, "the temp file is beside the owner file")
        self.assertFalse(Path(src).exists(), "the temp file is gone")
        self.assertEqual(json.loads(owner.read_text())["pid"], os.getpid())

    def test_a_failed_owner_publish_leaves_the_owner_file_untouched(self):
        from vacuum import lock as lock_module

        owner = lock_module.owner_path_for(self.lock_path)
        owner.parent.mkdir(parents=True, exist_ok=True)
        owner.write_text(json.dumps({"pid": 1, "host": "keep-me"}))

        real_replace = lock_module.os.replace

        def boom(src, dst, *args, **kwargs):
            raise OSError("publish failed")

        lock_module.os.replace = boom
        try:
            lock_module._write_owner(owner, self.lock_path)
        finally:
            lock_module.os.replace = real_replace

        self.assertEqual(
            json.loads(owner.read_text()).get("host"),
            "keep-me",
            "a failed publish must leave the owner file exactly as it was",
        )

    def test_a_lock_held_on_another_host_is_not_taken_over_at_once(self):
        # A pid only means something on the machine that owns it, so a lock
        # held on another host may only be taken over once the stale window
        # has passed.
        from vacuum.lock import HousekeeperLock, LockHeld

        self.lock_path.mkdir(parents=True)
        self._write_owner_record(pid=999999, host="some-other-machine")

        with self.assertRaises(LockHeld):
            with HousekeeperLock(self.lock_path):
                pass

    def test_a_lock_whose_owner_is_gone_on_this_host_is_still_taken_over_at_once(self):
        from vacuum.lock import HousekeeperLock

        self.lock_path.mkdir(parents=True)
        self._write_owner_record(pid=999999)

        with HousekeeperLock(self.lock_path):
            self.assertTrue(self.lock_path.is_dir(), "a dead holder on this host is taken over")

    def test_a_failed_removal_leaves_the_owner_file_so_the_lock_is_still_recoverable(self):
        # The lock directory goes first and the owner file second.  The
        # other order strands the lock: a removal that fails after the
        # owner file is gone leaves a lock that nobody owns and that
        # nothing can take over until the whole stale window has passed.
        from vacuum.lock import HousekeeperLock, owner_path_for

        with HousekeeperLock(self.lock_path):
            (self.lock_path / "leftover.txt").write_text("not ours")

        # The lock directory has something in it, so it cannot be removed.
        self.assertTrue(self.lock_path.is_dir())
        self.assertTrue(
            owner_path_for(self.lock_path).is_file(),
            "a lock that could not be removed keeps its owner file",
        )

    def test_a_takeover_that_replaces_the_canonical_lock_between_the_check_and_the_removal_keeps_the_new_holders_lock(self):
        # The check and the removal are two steps, and a takeover can slip
        # between them: the check says "this is the lock I took", a new
        # holder replaces the path with its own lock, and the removal then
        # takes the NEW holder's lock away while that holder goes on
        # believing it holds the lock.
        from vacuum import lock as lock_module

        lock = lock_module.HousekeeperLock(self.lock_path)
        lock.__enter__()

        real_rmdir = lock_module.os.rmdir
        injected = {"done": False}

        def spy(path):
            if not injected["done"]:
                injected["done"] = True
                # The takeover: a new holder replaces the canonical lock
                # with its own, right here in the window.
                self.lock_path.mkdir(parents=True, exist_ok=True)
                lock_module.owner_path_for(self.lock_path).write_text(
                    json.dumps({
                        "pid": 999999,
                        "host": socket.gethostname(),
                        "acquired_at": time.time(),
                        "lock": str(self.lock_path),
                        "start": "Mon Jan  1 00:00:00 2024",
                    })
                )
            return real_rmdir(path)

        lock_module.os.rmdir = spy
        try:
            lock.__exit__(None, None, None)
        finally:
            lock_module.os.rmdir = real_rmdir

        self.assertTrue(
            self.lock_path.is_dir(),
            "the new holder's lock must not be lost by the release",
        )
        owner = lock_module.owner_path_for(self.lock_path)
        self.assertTrue(owner.is_file(), "the new holder's owner file must survive too")
        self.assertEqual(json.loads(owner.read_text())["pid"], 999999)


# A contender that tries to take the housekeeper lock the way a peer does.
# It writes a marker first, so the parent knows it is running, and it
# reports whether it got the lock.  It never releases the lock it took: the
# question is whether the lock survived the race.
CONTENDER_SCRIPT = """
import json, os, sys
from pathlib import Path
sys.path.insert(0, sys.argv[3])
from vacuum.lock import HousekeeperLock, LockHeld
lock_path = Path(sys.argv[1])
report = Path(sys.argv[2])
Path(sys.argv[4]).write_text("started")
result = {"acquired": False, "error": None}
try:
    lock = HousekeeperLock(lock_path)
    lock.__enter__()
    result["acquired"] = True
except LockHeld as exc:
    result["error"] = str(exc)
except Exception as exc:
    result["error"] = repr(exc)
report.write_text(json.dumps(result))
os._exit(0)
"""

# A process that takes the mutation guard and holds it for a while, the way
# the shell side does while it is clearing the lock.
GUARD_HOLDER_SCRIPT = """
import fcntl, os, sys, time
path = sys.argv[1]
ready = sys.argv[2]
seconds = float(sys.argv[3])
fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
open(ready, "w").write("held")
time.sleep(seconds)
fcntl.flock(fd, fcntl.LOCK_UN)
os.close(fd)
"""


class TestHousekeeperLockGuard(unittest.TestCase):
    """The mutation guard that every writer of the housekeeper protocol shares.

    The same guard is taken by HogHunter's Python lock and Swift lock, and
    by AFC's `mac-auto-cleanup.sh` and `mac-resource-watch.py`.  It is a
    plain file beside the lock directory, held with an exclusive `flock`
    over the whole critical section, and it is never deleted.

    The tests here use a REAL second process, because the whole point of
    the guard is that it works across processes.
    """

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.lock_path = Path(self.tmp.name) / ".housekeeper.lock"
        self.guard_path = self.lock_path.with_name(self.lock_path.name + ".guard")
        os.environ.pop("HOUSEKEEPER_LOCK_OWNER", None)

    def tearDown(self):
        os.environ.pop("HOUSEKEEPER_LOCK_OWNER", None)
        self.tmp.cleanup()

    def _child_env(self) -> dict:
        env = dict(os.environ)
        env.pop("HOUSEKEEPER_LOCK_OWNER", None)
        return env

    def test_the_guard_is_a_sibling_file_beside_the_lock(self):
        from vacuum.lock import HousekeeperLock

        with HousekeeperLock(self.lock_path):
            self.assertTrue(self.guard_path.is_file(), "the guard is a plain file")
            self.assertFalse(self.guard_path.is_dir(), "the guard is not a directory")
            self.assertEqual(self.guard_path.parent, self.lock_path.parent)
            self.assertEqual(self.guard_path.name, self.lock_path.name + ".guard")
            self.assertEqual(
                list(self.lock_path.iterdir()),
                [],
                "the guard is a sibling, never inside the lock",
            )

    def test_the_guard_file_is_never_deleted(self):
        from vacuum.lock import HousekeeperLock

        with HousekeeperLock(self.lock_path):
            self.assertTrue(self.guard_path.is_file())
        self.assertTrue(
            self.guard_path.is_file(),
            "the guard file is never deleted: deleting it would split the flock",
        )

    def test_a_contender_cannot_publish_an_owner_file_while_the_guard_is_held(self):
        # The guard is the cross-process mutex for the whole housekeeper
        # protocol.  A contender that tries to take the lock while another
        # process holds the guard has to wait, and it must not publish an
        # owner file while it waits.
        import fcntl

        from vacuum.lock import HousekeeperLock, owner_path_for

        self.guard_path.parent.mkdir(parents=True, exist_ok=True)
        report = Path(self.tmp.name) / "contender.json"
        started = Path(self.tmp.name) / "contender.started"
        fd = os.open(str(self.guard_path), os.O_RDWR | os.O_CREAT, 0o600)
        child = None
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            child = subprocess.Popen(
                [
                    sys.executable,
                    "-c",
                    CONTENDER_SCRIPT,
                    str(self.lock_path),
                    str(report),
                    str(REPO / "scripts"),
                    str(started),
                ],
                env=self._child_env(),
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )
            deadline = time.time() + 30
            while time.time() < deadline and not started.exists():
                time.sleep(0.02)
            self.assertTrue(started.exists(), "the contender started")
            # Give the contender time to reach the guard.
            time.sleep(0.5)
            self.assertFalse(
                owner_path_for(self.lock_path).exists(),
                "a contender must not publish an owner file while the guard is held",
            )
            self.assertFalse(report.exists(), "a contender must wait for the guard")
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)
        if child is not None:
            try:
                child.wait(timeout=30)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait(timeout=10)
        self.assertTrue(
            report.exists(),
            "the contender goes through once the guard is free",
        )
        data = json.loads(report.read_text())
        self.assertTrue(data["acquired"], data)

    def test_the_release_waits_for_a_guard_another_process_holds(self):
        # The release holds the guard across its ownership check and its
        # removal, so a peer that holds the guard holds the release up.
        from vacuum.lock import HousekeeperLock

        self.guard_path.parent.mkdir(parents=True, exist_ok=True)
        # The lock is taken first, so the only thing the release has to wait
        # for is the guard.
        lock = HousekeeperLock(self.lock_path)
        lock.__enter__()
        ready = Path(self.tmp.name) / "holder.ready"
        holder = subprocess.Popen(
            [sys.executable, "-c", GUARD_HOLDER_SCRIPT, str(self.guard_path), str(ready), "2"],
            env=self._child_env(),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        try:
            deadline = time.time() + 30
            while time.time() < deadline and not ready.exists():
                time.sleep(0.02)
            self.assertTrue(ready.exists(), "the other process holds the guard")

            started = time.time()
            lock.__exit__(None, None, None)
            elapsed = time.time() - started
        finally:
            try:
                holder.wait(timeout=30)
            except subprocess.TimeoutExpired:
                holder.kill()
                holder.wait(timeout=10)
        self.assertGreaterEqual(
            elapsed,
            1.0,
            "the release must wait for the guard another process holds",
        )


class TestCadenceSelection(unittest.TestCase):
    """One cadence per tick.

    A tick used to run every due cadence back to back in the same process.
    Measured on this host 2026-10-21: watch took 279s and janitor 117s, and
    a full reclaim has a 600s budget plus a 180s grace, so a tick with all
    three due wanted 1176s against a 900s watchdog.  The watchdog killed the
    tick, and the kill leaked the housekeeper lock.
    """

    def _store(self, td: str, intervals: dict) -> "VacuumStore":
        home = Path(td)
        data = home / "rv"
        data.mkdir(parents=True)
        cfg = load_config(home=home)
        cfg["data_dir"] = str(data)
        cfg["intervals_seconds"] = intervals
        return VacuumStore(cfg, home=home)

    def test_only_one_cadence_is_selected(self):
        from vacuum.scheduler import select_cadences

        with tempfile.TemporaryDirectory() as td:
            store = self._store(td, {"watch": 1, "janitor": 1, "full": 1})
            now = time.time()
            selected = select_cadences(store, store.cfg, now=now)
            self.assertEqual(len(selected), 1, selected)

    def test_the_most_overdue_cadence_wins(self):
        from vacuum.scheduler import select_cadences

        with tempfile.TemporaryDirectory() as td:
            store = self._store(td, {"watch": 300, "janitor": 1800, "full": 14400})
            now = time.time()
            # The watch ran a moment ago, the janitor long ago, the full never.
            store.touch_scheduler("last_watch", now - 310)
            store.touch_scheduler("last_janitor", now - 3600)
            store.touch_scheduler("last_full", now - 40000)
            selected = select_cadences(store, store.cfg, now=now)
            self.assertEqual(selected, ["full"], selected)

    def test_a_tie_goes_to_the_longest_interval(self):
        # The four-hourly full reclaim must not be pushed aside by the
        # five-minute watch every time the two come due together.
        from vacuum.scheduler import select_cadences

        with tempfile.TemporaryDirectory() as td:
            store = self._store(td, {"watch": 300, "janitor": 1800, "full": 14400})
            now = time.time()
            store.touch_scheduler("last_watch", now - 300)
            store.touch_scheduler("last_janitor", now - 1800)
            store.touch_scheduler("last_full", now - 14400)
            selected = select_cadences(store, store.cfg, now=now)
            self.assertEqual(selected, ["full"], selected)

    def test_a_cadence_that_is_not_due_is_not_selected(self):
        from vacuum.scheduler import select_cadences

        with tempfile.TemporaryDirectory() as td:
            store = self._store(td, {"watch": 300, "janitor": 1800, "full": 14400})
            now = time.time()
            store.touch_scheduler("last_watch", now)
            store.touch_scheduler("last_janitor", now)
            store.touch_scheduler("last_full", now)
            self.assertEqual(select_cadences(store, store.cfg, now=now), [])

    def test_a_skipped_cadence_stays_due_and_grows_more_overdue(self):
        # Nothing waits long: a cadence the tick did not run keeps its
        # overdue time growing, so it is the next one to be picked.  The
        # simulation below walks the real intervals and asserts that every
        # cadence gets a turn, so no one of them is starved.
        from vacuum.scheduler import overdue_seconds, select_cadences

        with tempfile.TemporaryDirectory() as td:
            store = self._store(td, {"watch": 300, "janitor": 1800, "full": 14400})
            now = time.time()
            store.touch_scheduler("last_watch", now - 300)
            store.touch_scheduler("last_janitor", now - 1800)
            store.touch_scheduler("last_full", now - 14400)

            # The full reclaim has been waiting longest and has the longest
            # interval, so it is the one that runs.
            self.assertEqual(select_cadences(store, store.cfg, now=now), ["full"])

            ran = []
            clock = now
            for _ in range(120):
                clock += 300
                selected = select_cadences(store, store.cfg, now=clock)
                if not selected:
                    continue
                kind = selected[0]
                ran.append(kind)
                store.touch_scheduler(f"last_{kind}", clock)

            self.assertIn("watch", ran, "the watch tick keeps running")
            self.assertIn("janitor", ran, "the janitor is not starved by the watch")
            self.assertIn("full", ran, "the full reclaim is not starved")
            # The janitor is due every 1800s and a tick is 300s, so it must
            # run at least once in a 120 tick window.
            self.assertGreaterEqual(ran.count("janitor"), 1, ran)
            self.assertGreaterEqual(ran.count("full"), 1, ran)

    def test_the_dry_run_reports_the_cadence_the_real_tick_would_pick(self):
        from vacuum.scheduler import run_dry_tick

        with tempfile.TemporaryDirectory() as td:
            store = self._store(td, {"watch": 1, "janitor": 1, "full": 1})
            now = time.time()
            result = run_dry_tick(store, now=now)
            self.assertEqual(len(result["selected"]), 1, result["selected"])
            self.assertEqual(len(result["records"]), 1, "the dry run plans one cadence, like the real tick")


class TestCadenceOccupancy(unittest.TestCase):
    """One cadence per tick, and what that means for the cadences it leaves behind.

    A tick runs at most one cadence.  The other due cadences wait their
    turn, and a cadence that is waiting is not a cadence that has failed:
    the alert layer must not send an overdue banner for it, and the status
    must not call it overdue either.  The two surfaces read the same fact,
    so they must not disagree about it.
    """

    INTERVALS = {"watch": 300, "janitor": 1800, "full": 14400}

    def _store(self, td: str) -> "VacuumStore":
        home = Path(td)
        data = home / "rv"
        data.mkdir(parents=True)
        cfg = load_config(home=home)
        cfg["data_dir"] = str(data)
        cfg["intervals_seconds"] = dict(self.INTERVALS)
        cfg["housekeeper_lock"] = str(home / ".housekeeper.lock")
        return VacuumStore(cfg, home=home)

    def _watch_run(self, store: VacuumStore, ended_at: float, failed: bool = False) -> None:
        """A finished watch run, the way the history keeps it."""
        step = StepResult(
            "resource_sample",
            "Resource sample",
            StepStatus.FAILED if failed else StepStatus.RAN,
            reason="no answer" if failed else "",
        )
        record = RunRecord(
            run_id="watch-1",
            trigger=TriggerKind.WATCH,
            started_at=ended_at - 1,
            ended_at=ended_at,
            steps=[step],
        )
        if failed:
            record.exit_code = 1
            record.outcome = RunOutcome.FAILED.value
        store.append_run(record)

    def _scenario(self, store: VacuumStore, now: float, watch_failed: bool = False) -> None:
        """A watch cadence that is overdue, and a janitor that occupies the tick.

        The watch last ran well over its own interval ago, so it is
        overdue by the rule the alert layer uses, and it is due now.  The
        janitor is due as well and more overdue, so it is the cadence that
        takes the tick and the watch is the one that waits.
        """
        self._watch_run(store, ended_at=now - 1000, failed=watch_failed)
        store.touch_scheduler("last_watch", now - 1000)
        store.touch_scheduler("last_janitor", now - 3600)
        store.touch_scheduler("last_full", now)

    def _tick(self, store: VacuumStore, now: float):
        """Run one tick with the engine stubbed out, and return the result."""
        from vacuum.scheduler import run_scheduler_tick

        def fake_run(self, trigger, band="cheap", dry_run=False):
            record = RunRecord(run_id="tick-1", trigger=trigger, started_at=now, ended_at=now)
            record.steps = [StepResult("housekeeper_lock", "Housekeeper lock", StepStatus.SKIPPED)]
            return record

        with patch("vacuum.engine.VacuumEngine.run", fake_run):
            with patch("vacuum.alerts.notify_macos") as notify:
                with patch("vacuum.alerts.launchd_loaded", return_value=True):
                    result = run_scheduler_tick(store, now=now)
        return result, notify

    def _messages(self, notify) -> list:
        return [call.args[1] for call in notify.call_args_list]

    def test_the_full_cadence_reclaims_with_the_band_the_floors_call_for(self):
        """The full cadence used to reclaim in the safe band no matter how low
        the disk sat.  The band reads a sample taken this tick: at or below
        the pressure floor the run takes the full band; above it, the safe
        band.  A persisted figure never decides it -- it can be arbitrarily
        old when the watch was not due or a df failed -- and a failed probe
        keeps the safe band rather than act on an unmeasured disk."""
        from vacuum.scheduler import run_scheduler_tick

        cases = (
            ({"disk_sample_ok": True, "disk_free_gb": 12.0}, 90.0, "full"),   # stale-high prev must not keep it cheap
            ({"disk_sample_ok": True, "disk_free_gb": 79.9}, None, "full"),   # no persisted reading at all
            ({"disk_sample_ok": True, "disk_free_gb": 60.0}, None, "full"),
            ({"disk_sample_ok": True, "disk_free_gb": 90.0}, 12.0, "cheap"),  # stale-low prev must not force full
            ({"disk_sample_ok": False, "disk_free_gb": 0.0}, 12.0, "cheap"),  # failed probe: never act on an unmeasured number
        )
        for sample, prev, want in cases:
            with tempfile.TemporaryDirectory() as td:
                store = self._store(td)
                store.cfg.setdefault("janitor", {})["pressure_free_gib"] = 80
                now = time.time()
                store.touch_scheduler("last_watch", now)
                store.touch_scheduler("last_janitor", now)
                store.touch_scheduler("last_full", now - 20000)
                if prev is not None:
                    store.merge_scheduler_state({"prev_disk_free_gb": prev})
                bands = {}

                def fake_run(self, trigger, band="cheap", dry_run=False):
                    bands[trigger] = band
                    record = RunRecord(run_id="tick-1", trigger=trigger, started_at=now, ended_at=now)
                    record.steps = [StepResult("housekeeper_lock", "Housekeeper lock", StepStatus.SKIPPED)]
                    return record

                full_sample = {"at": int(now), "sample_complete": True, "load1": 0.0,
                               "swap_used_pct": 0.0, "swap_used_gb": 0.0, **sample}
                with patch("vacuum.engine.VacuumEngine.run", fake_run):
                    with patch("vacuum.scheduler.sample_mac", return_value=full_sample):
                        with patch("vacuum.alerts.notify_macos"):
                            with patch("vacuum.alerts.launchd_loaded", return_value=True):
                                run_scheduler_tick(store, now=now)
                self.assertEqual(bands.get(TriggerKind.FULL), want, (sample, prev))

    def test_a_cadence_another_cadence_occupied_is_not_reported_overdue(self):
        with tempfile.TemporaryDirectory() as td:
            store = self._store(td)
            now = time.time()
            self._scenario(store, now)
            _result, notify = self._tick(store, now)
            messages = self._messages(notify)
            self.assertFalse(
                any("pressure check" in m for m in messages),
                f"a cadence that waited its turn must not be reported overdue: {messages}",
            )

    def test_a_cadence_whose_last_run_failed_is_still_reported_overdue(self):
        # A cadence that broke is not a cadence that waited.  The banner has
        # to keep saying so.
        with tempfile.TemporaryDirectory() as td:
            store = self._store(td)
            now = time.time()
            self._scenario(store, now, watch_failed=True)
            _result, notify = self._tick(store, now)
            messages = self._messages(notify)
            self.assertTrue(
                any("pressure check" in m for m in messages),
                f"a cadence whose last run failed must still be reported: {messages}",
            )

    # MARK: - The status the panel reads

    def test_the_status_does_not_call_a_skipped_cadence_overdue(self):
        with tempfile.TemporaryDirectory() as td:
            store = self._store(td)
            now = time.time()
            self._scenario(store, now)
            result, _notify = self._tick(store, now)
            status = result["status"]
            self.assertNotEqual(
                status["health"],
                "overdue",
                "the panel must not call a waiting cadence overdue while the banner stays quiet",
            )

    def test_the_status_publishes_a_next_run_that_is_not_in_the_past(self):
        # The published next run must never be a time that has gone by: the
        # panel shows it, and a time in the past reads as "this never runs".
        with tempfile.TemporaryDirectory() as td:
            store = self._store(td)
            now = time.time()
            self._scenario(store, now)
            result, _notify = self._tick(store, now)
            status = result["status"]
            self.assertGreater(
                float(status["next_run_at"]["watch"]),
                now,
                "the published next run of a waiting cadence must not be in the past",
            )

    def test_the_status_still_calls_a_failed_cadence_overdue(self):
        with tempfile.TemporaryDirectory() as td:
            store = self._store(td)
            now = time.time()
            self._scenario(store, now, watch_failed=True)
            result, _notify = self._tick(store, now)
            status = result["status"]
            self.assertEqual(
                status["health"],
                "overdue",
                "a cadence whose last run failed must still be reported overdue",
            )

    def test_the_status_records_the_cadence_that_occupied_the_tick(self):
        with tempfile.TemporaryDirectory() as td:
            store = self._store(td)
            now = time.time()
            self._scenario(store, now)
            result, _notify = self._tick(store, now)
            occupancy = result["status"]["tick_occupancy"]
            self.assertEqual(occupancy["occupied"], "janitor", occupancy)
            self.assertIn("watch", occupancy["skipped"], occupancy)
            self.assertIn("occupied the tick", occupancy["skipped"]["watch"], occupancy)


class TestOccupancyClaimFallback(unittest.TestCase):
    """A reader that joined no tick still has to see the same truth.

    The tick hands the occupancy to the surfaces it builds.  Every other
    reader -- the status command, and a manual run that publishes a status
    afterwards -- has to learn it from the store, and it has to learn the
    same thing, or the panel and the banner disagree about the same fact.
    The claim expires, because a scheduler that stopped ticking is a
    different thing from a cadence that is waiting its turn.
    """

    INTERVALS = {"watch": 300, "janitor": 1800, "full": 14400}

    def _store(self, td: str) -> "VacuumStore":
        home = Path(td)
        data = home / "rv"
        data.mkdir(parents=True)
        cfg = load_config(home=home)
        cfg["data_dir"] = str(data)
        cfg["intervals_seconds"] = dict(self.INTERVALS)
        cfg["housekeeper_lock"] = str(home / ".housekeeper.lock")
        return VacuumStore(cfg, home=home)

    def _watch_run(self, store: VacuumStore, ended_at: float) -> None:
        step = StepResult("resource_sample", "Resource sample", StepStatus.RAN)
        record = RunRecord(
            run_id="watch-1",
            trigger=TriggerKind.WATCH,
            started_at=ended_at - 1,
            ended_at=ended_at,
            steps=[step],
        )
        store.append_run(record)

    def _scenario(self, store: VacuumStore, now: float) -> None:
        """A watch cadence that is overdue, and a janitor that occupies the tick."""
        self._watch_run(store, ended_at=now - 1000)
        store.touch_scheduler("last_watch", now - 1000)
        store.touch_scheduler("last_janitor", now - 3600)
        store.touch_scheduler("last_full", now)

    def _tick(self, store: VacuumStore, now: float):
        from vacuum.scheduler import run_scheduler_tick

        def fake_run(self, trigger, band="cheap", dry_run=False):
            record = RunRecord(run_id="tick-1", trigger=trigger, started_at=now, ended_at=now)
            record.steps = [StepResult("housekeeper_lock", "Housekeeper lock", StepStatus.SKIPPED)]
            return record

        with patch("vacuum.engine.VacuumEngine.run", fake_run):
            with patch("vacuum.alerts.notify_macos"):
                with patch("vacuum.alerts.launchd_loaded", return_value=True):
                    return run_scheduler_tick(store, now=now)

    def test_a_reader_that_joined_no_tick_does_not_call_a_waiting_cadence_overdue(self):
        with tempfile.TemporaryDirectory() as td:
            store = self._store(td)
            now = time.time()
            self._scenario(store, now)
            self._tick(store, now)
            status = build_status(store, store.cfg)
            self.assertNotEqual(
                status["health"],
                "overdue",
                "a reader that joined no tick must not call a waiting cadence overdue",
            )

    def test_a_reader_that_joined_no_tick_publishes_a_next_run_that_is_not_in_the_past(self):
        with tempfile.TemporaryDirectory() as td:
            store = self._store(td)
            now = time.time()
            self._scenario(store, now)
            self._tick(store, now)
            status = build_status(store, store.cfg)
            self.assertGreater(
                float(status["next_run_at"]["watch"]),
                now,
                "the published next run of a waiting cadence must not be in the past",
            )

    def test_an_expired_claim_brings_the_overdue_report_back(self):
        # A claim that a cadence was waiting only stays believable while a
        # tick could still arrive to service it.  Once it expires, the
        # cadence reads overdue again, because that is what a scheduler that
        # stopped ticking looks like.
        with tempfile.TemporaryDirectory() as td:
            store = self._store(td)
            now = time.time()
            self._scenario(store, now)
            self._tick(store, now)
            occupancy = dict(store.scheduler_state().get("tick_occupancy") or {})
            occupancy["at"] = now - 100000
            store.merge_scheduler_state({"tick_occupancy": occupancy})
            status = build_status(store, store.cfg)
            self.assertEqual(
                status["health"],
                "overdue",
                "an expired claim must not keep a cadence quiet forever",
            )

    def test_the_alert_reader_agrees_with_the_status_reader(self):
        # The alert reader builds its view the way the command line does,
        # from the claim in the store, and it has to reach the same answer
        # the status reader reaches.
        from vacuum.scheduler import current_occupancy, occupancy_view

        with tempfile.TemporaryDirectory() as td:
            store = self._store(td)
            now = time.time()
            self._scenario(store, now)
            self._tick(store, now)
            view = occupancy_view(store, current_occupancy(store, store.cfg))
            with patch("vacuum.alerts.launchd_loaded", return_value=True):
                decisions = evaluate_alerts(view, store.cfg)
            messages = [d.message for d in decisions if d.should_notify]
            self.assertFalse(
                any("pressure check" in m for m in messages),
                f"a cadence that waited its turn must not raise a banner: {messages}",
            )

    def test_a_fresh_claim_outlives_a_tick_that_ran_late(self):
        # The claim survives two tick periods, so a tick that ran late does
        # not make a waiting cadence look overdue.
        from vacuum.scheduler import current_occupancy, occupancy_claim_lifetime

        with tempfile.TemporaryDirectory() as td:
            store = self._store(td)
            now = time.time()
            self._scenario(store, now)
            self._tick(store, now)
            occupancy = dict(store.scheduler_state().get("tick_occupancy") or {})
            occupancy["at"] = now - (occupancy_claim_lifetime(store.cfg) - 1)
            store.merge_scheduler_state({"tick_occupancy": occupancy})
            self.assertIsNotNone(
                current_occupancy(store, store.cfg, now=now),
                "a claim inside its lifetime must still be believable",
            )
# A fixed host sample, so nothing here reads the disk or the load of the machine the tests run on.
SAMPLE = {
    "at": 1_800_000_000,
    "disk_sample_ok": True,
    "disk_free_gb": 100.0,
    "disk_used_pct": 50.0,
    "swap_total_gb": 0.0,
    "swap_used_gb": 0.0,
    "swap_used_pct": 0.0,
    "load1": 0.0,
    "load5": 0.0,
    "load15": 0.0,
}


class _RunStepCase(unittest.TestCase):
    """A store in a throwaway home, with the housekeeper lock and the data dir inside it.

    Everything here is hermetic: the home is a temp folder, the host sample is a fixed dictionary, and the
    dispatcher is stubbed, so no step can reach this Mac and nothing is deleted anywhere.
    """

    def setUp(self) -> None:
        self.home = Path(tempfile.mkdtemp(prefix="hhrunstep-"))
        self.addCleanup(shutil.rmtree, str(self.home), True)
        data = self.home / "rv"
        data.mkdir()
        self.cfg = load_config(home=self.home)
        self.cfg["data_dir"] = str(data)
        self.cfg["housekeeper_lock"] = str(self.home / ".housekeeper.lock")
        self.store = VacuumStore(self.cfg, home=self.home)
        self.dispatched: list[str] = []

    def stub_dispatch(self, status: StepStatus = StepStatus.RAN):
        """A dispatcher that records the step ids it is asked for and does nothing else."""
        calls: list[str] = self.dispatched

        def fake_dispatch(engine, step_id, *args, **kwargs):
            calls.append(step_id)
            return 0, "stubbed", status

        return fake_dispatch

    def run_cli(self, argv: list[str]) -> tuple[int, str, str]:
        """Run maintain.main() against the throwaway store.  Returns (exit code, stdout, stderr)."""
        import maintain
        from vacuum.engine import VacuumEngine

        out, err = io.StringIO(), io.StringIO()
        with patch.object(maintain.VacuumStore, "open", return_value=self.store):
            with patch.object(maintain, "bootstrap_registry"):
                with patch("vacuum.script_registry.bootstrap_registry"):
                    with patch("vacuum.alerts.launchd_loaded", return_value=True):
                        with patch("vacuum.engine.sample_mac", return_value=SAMPLE):
                            with patch.object(VacuumEngine, "_dispatch", self.stub_dispatch()):
                                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                                    code = maintain.main(argv)
        return code, out.getvalue(), err.getvalue()

    def assert_nothing_written(self) -> None:
        """No history, no status, no scheduler state."""
        self.assertFalse(self.store.history_path.exists(), "history was written")
        self.assertFalse(self.store.status_path.exists(), "status was written")
        self.assertEqual(self.store.scheduler_state(), {}, "scheduler state was written")


class TestRunStepCli(_RunStepCase):
    """`maintain.py --run-step STEP_ID` runs exactly one step, so a server-scoped page can reach it.

    The scope of the Hog Hunter panel is display-only for servers, so the one step that acts on a remote
    host (coolify_remote) could not be run from it.  This is the entry point the Mac side calls.
    """

    def test_an_unknown_step_exits_two_and_writes_nothing(self) -> None:
        code, out, err = self.run_cli(["--run-step", "not_a_step"])
        self.assertEqual(code, 2)
        self.assertIn("Unknown maintain step: not_a_step", err)
        self.assertEqual(out, "")
        self.assertEqual(self.dispatched, [], "an unknown step must not run anything")
        self.assert_nothing_written()

    def test_a_step_whose_toggle_is_off_exits_two_and_names_the_step(self) -> None:
        self.store.cfg["steps"]["pm2_logs"] = {"enabled": False}
        code, out, err = self.run_cli(["--run-step", "pm2_logs"])
        self.assertEqual(code, 2)
        self.assertIn("Cap oversized PM2 logs", err)
        self.assertIn("off", err)
        self.assertEqual(out, "")
        self.assertEqual(self.dispatched, [], "a step that is off must not run")
        self.assert_nothing_written()

    def test_a_step_that_ships_off_is_refused_until_the_owner_turns_it_on(self) -> None:
        """coolify_remote ships off, and it is the step the server-scoped page needs."""
        self.assertFalse(step_enabled(self.store.cfg, "coolify_remote"))
        code, out, err = self.run_cli(["--run-step", "coolify_remote"])
        self.assertEqual(code, 2)
        self.assertIn("Remote server maintenance is off", err)
        self.assertEqual(out, "")
        self.assertEqual(self.dispatched, [])
        self.assert_nothing_written()

    def test_an_enabled_step_runs_that_one_step_and_is_appended_to_history(self) -> None:
        code, out, err = self.run_cli(["--run-step", "pm2_logs", "--json"])
        self.assertEqual(code, 0, err)
        self.assertEqual(self.dispatched, ["pm2_logs"], "exactly one step, the one that was named")
        history = self.store.load_history()
        self.assertEqual(len(history), 1)
        record = history[0]
        self.assertEqual([s["step_id"] for s in record["steps"]], ["pm2_logs"])
        self.assertEqual(record["trigger"], "manual")
        self.assertTrue(self.store.status_path.exists(), "the status must be published")
        payload = json.loads(out)
        self.assertEqual(payload["run_id"], record["run_id"])

    def test_a_step_turned_on_runs(self) -> None:
        self.store.cfg["steps"]["coolify_remote"] = {"enabled": True}
        code, _out, err = self.run_cli(["--run-step", "coolify_remote"])
        self.assertEqual(code, 0, err)
        self.assertEqual(self.dispatched, ["coolify_remote"])

    def test_a_dry_run_writes_nothing(self) -> None:
        code, out, err = self.run_cli(["--run-step", "pm2_logs", "--dry-run"])
        self.assertEqual(code, 0, err)
        payload = json.loads(out)
        self.assertTrue(payload["dry_run"])
        self.assertEqual([r["steps"][0]["step_id"] for r in payload["records"]], ["pm2_logs"])
        self.assert_nothing_written()

    def test_a_single_step_run_does_not_advance_the_scheduler_clock(self) -> None:
        """A manual step is not a cadence, so it must not make one look like it has already run."""
        self.store.touch_scheduler("last_full", 1000.0)
        before = self.store.scheduler_state()
        code, _out, err = self.run_cli(["--run-step", "pm2_logs"])
        self.assertEqual(code, 0, err)
        self.assertEqual(self.store.scheduler_state(), before)
        self.assertEqual(self.store.scheduler_state().get("last_full"), 1000.0)

    def test_run_step_and_run_now_cannot_be_combined(self) -> None:
        with self.assertRaises(SystemExit) as caught:
            self.run_cli(["--run-step", "pm2_logs", "--run-now", "full"])
        self.assertEqual(caught.exception.code, 2)
        self.assertEqual(self.dispatched, [])

    def test_a_dry_run_still_refuses_the_other_flags(self) -> None:
        with self.assertRaises(SystemExit) as caught:
            self.run_cli(["--run-step", "pm2_logs", "--dry-run", "--status"])
        self.assertEqual(caught.exception.code, 2)
        self.assertEqual(self.dispatched, [])


class TestRunSingleStep(_RunStepCase):
    """The engine side of the single-step run: the lock, one step, and nothing else."""

    def engine(self):
        from vacuum.engine import VacuumEngine

        return VacuumEngine(self.cfg, home=self.home)

    def test_it_runs_only_the_named_step(self) -> None:
        from vacuum.engine import VacuumEngine

        engine = self.engine()
        with patch("vacuum.engine.sample_mac", return_value=SAMPLE):
            with patch.object(VacuumEngine, "_dispatch", self.stub_dispatch()):
                record = engine.run_single_step("pm2_logs")
        self.assertEqual(self.dispatched, ["pm2_logs"])
        self.assertEqual([s.step_id for s in record.steps], ["pm2_logs"])
        self.assertEqual(record.exit_code, 0)

    def test_a_step_that_is_off_is_skipped_and_never_dispatched(self) -> None:
        from vacuum.engine import VacuumEngine

        engine = self.engine()
        self.cfg["steps"]["pm2_logs"] = {"enabled": False}
        with patch("vacuum.engine.sample_mac", return_value=SAMPLE):
            with patch.object(VacuumEngine, "_dispatch", self.stub_dispatch()):
                record = engine.run_single_step("pm2_logs")
        self.assertEqual(self.dispatched, [])
        self.assertEqual(record.steps[0].status, StepStatus.SKIPPED)
        self.assertEqual(record.exit_code, 2)

    def test_a_heavy_step_skipped_under_extreme_load_is_not_a_successful_run(self) -> None:
        """Nothing ran, so the run is not a success:  the exit code has to say so.

        A heavy step is refused when the host is under extreme load, and the refusal is
        a skip rather than a failure.  The run still ends with an exit code of zero,
        which is how `maintain.py --run-step` told the owner that nothing had run.
        """
        from vacuum.engine import VacuumEngine

        engine = self.engine()
        self.cfg["steps"]["janitor_worktree_retire"] = {"enabled": True}
        with patch("vacuum.engine.sample_mac", return_value=SAMPLE):
            with patch("vacuum.engine.janitor_pressure_mode", return_value="hard"):
                with patch.object(VacuumEngine, "_dispatch", self.stub_dispatch()):
                    record = engine.run_single_step("janitor_worktree_retire")
        self.assertEqual(self.dispatched, [])
        self.assertEqual(record.steps[0].status, StepStatus.SKIPPED)
        self.assertNotEqual(record.exit_code, 0)
        self.assertIn("host under extreme load", record.summary)

    def test_the_cli_reports_a_load_skipped_step_as_a_failure(self) -> None:
        """`--run-step` hands back the run's exit code, so a load skip must not read as success."""
        import maintain
        from vacuum.engine import VacuumEngine

        self.cfg["steps"]["janitor_worktree_retire"] = {"enabled": True}
        out, err = io.StringIO(), io.StringIO()
        with patch.object(maintain.VacuumStore, "open", return_value=self.store):
            with patch.object(maintain, "bootstrap_registry"):
                with patch("vacuum.script_registry.bootstrap_registry"):
                    with patch("vacuum.alerts.launchd_loaded", return_value=True):
                        with patch("vacuum.engine.sample_mac", return_value=SAMPLE):
                            with patch("vacuum.engine.janitor_pressure_mode", return_value="hard"):
                                with patch.object(VacuumEngine, "_dispatch", self.stub_dispatch()):
                                    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                                        code = maintain.main(["--run-step", "janitor_worktree_retire"])
        self.assertNotEqual(code, 0)
        self.assertEqual(self.dispatched, [])

    def test_a_peer_holding_the_lock_is_reported_as_skipped(self) -> None:
        from vacuum.engine import VacuumEngine

        engine = self.engine()
        Path(self.cfg["housekeeper_lock"]).mkdir(parents=True)
        with patch("vacuum.engine.sample_mac", return_value=SAMPLE):
            with patch.object(VacuumEngine, "_dispatch", self.stub_dispatch()):
                record = engine.run_single_step("pm2_logs")
        self.assertEqual(self.dispatched, [])
        self.assertEqual(record.summary, "skipped; peer holds lock")
        self.assertEqual([s.step_id for s in record.steps], ["housekeeper_lock"])
        self.assertEqual(record.exit_code, 0)

    def test_a_dry_run_hands_the_step_the_plan_only_flag(self) -> None:
        """The dispatcher takes (pressure, band, sample, mode, dry_run), so the last argument is the flag."""
        from vacuum.engine import VacuumEngine

        engine = self.engine()
        seen: list[tuple[str, object]] = []

        def fake_dispatch(engine_self, step_id, *args, **kwargs):
            seen.append((step_id, args[-1]))
            return 0, "dry run; no changes", StepStatus.SKIPPED

        with patch("vacuum.engine.sample_mac", return_value=SAMPLE):
            with patch.object(VacuumEngine, "_dispatch", fake_dispatch):
                record = engine.run_single_step("pm2_logs", dry_run=True)
        self.assertEqual(seen, [("pm2_logs", True)])
        self.assertEqual(record.steps[0].status, StepStatus.SKIPPED)


def load_tests(loader, tests, pattern):
    """CI runs this file, including lane and hermetic server maintenance coverage."""
    import importlib.util

    path = Path(__file__).resolve().parent / "test-vacuum-lanes.py"
    spec = importlib.util.spec_from_file_location("test_vacuum_lanes", path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    tests.addTests(loader.loadTestsFromModule(module))
    server_path = Path(__file__).resolve().parent / "server-maintenance" / "test_maintain.py"
    server_spec = importlib.util.spec_from_file_location("test_server_maintenance", server_path)
    server_module = importlib.util.module_from_spec(server_spec)
    sys.modules[server_spec.name] = server_module
    server_spec.loader.exec_module(server_module)
    tests.addTests(loader.loadTestsFromModule(server_module))
    return tests


if __name__ == "__main__":
    unittest.main()
