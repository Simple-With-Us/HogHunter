#!/usr/bin/env python3
"""Hermetic: every root/command/active-file probe is replaced; no SSH or Docker."""
import importlib.util
import contextlib
import fcntl
import io
import json
import os
import re
import shutil
from pathlib import Path
from types import SimpleNamespace
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("server_maintain", HERE / "maintain.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
sys.path.insert(0, str(HERE.parent))
from vacuum.engine import VacuumEngine, parse_server_maintenance_result
from vacuum.models import StepStatus


class MaintenanceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        (self.root / "run").mkdir()
        self.commands = []
        self.pressure = {"free_bytes": 10 * 1024**3, "total_bytes": 100 * 1024**3, "used_percent": 90}
        self.now = 2000000000
        self.tool = m.Maintenance(root=self.root, runner=self.runner, disk=lambda: dict(self.pressure),
                                  active_files=lambda: set(), clock=lambda: self.now, audit=lambda _: None)
        self.tool.process_start = lambda pid: 1234
        self.tool.lane_git_identity = lambda: (os.geteuid(), os.getegid(), [])

    def runner(self, argv, **_):
        self.commands.append(argv)
        return 0, ""

    def linked_lane(self, repo, slug):
        lane = self.tool.path(f"/mnt/fleet-extra/apps/lanes/{repo}/{slug}")
        lane_git = self.tool.path(f"/mnt/fleet-extra/Code/{repo}/.git/worktrees/{slug}")
        lane.mkdir(parents=True, exist_ok=True)
        lane_git.mkdir(parents=True, exist_ok=True)
        marker = lane / ".git"
        marker.write_text(f"gitdir: {lane_git}\n")
        (lane_git / "gitdir").write_text(f"{marker}\n")
        (lane_git / "commondir").write_text("../..\n")
        return lane

    def cache(self, name="old.deb"):
        directory = self.root / "var/cache/apt/archives"
        directory.mkdir(parents=True, exist_ok=True)
        (directory / "lock").touch()
        path = directory / name
        path.write_bytes(b"cache")
        return path

    def test_reserved_blocks_cannot_hide_pressure_on_either_device(self):
        # 76% of the physical blocks used, 80% of user-accessible capacity used.
        fs = SimpleNamespace(f_blocks=200, f_bfree=48, f_bavail=38, f_frsize=1024**3)
        with patch.object(m.os, "statvfs", return_value=fs), \
                patch.object(m.os.path, "ismount", return_value=True), \
                patch.object(self.tool, "device_of", side_effect=lambda p: 1 if p == self.root else 2):
            root = self.tool.measure_disk()
            extra = self.tool.measure_fleet_extra()
        for disk in (root, extra):
            self.assertEqual(disk["used_percent"], 80)
            self.assertEqual(disk["reserved_bytes"], 10 * 1024**3)
            self.assertEqual(disk["free_bytes"], 38 * 1024**3)
        self.pressure.update(free_bytes=60 * 1024**3, used_percent=40)
        self.tool.measure_fleet_extra = lambda: extra
        self.assertTrue(self.tool.execute(mode="scan")["fleet_extra_pressure"])

    def test_free_space_floor_is_inclusive_on_both_devices(self):
        self.tool.measure_fleet_extra = lambda: None
        self.pressure.update(free_bytes=m.PRESSURE_FREE_BYTES, used_percent=40)
        self.assertTrue(self.tool.execute(mode="scan")["pressure"])
        extra = dict(self.pressure)
        self.pressure["free_bytes"] += 1
        self.assertFalse(self.tool.execute(mode="scan")["pressure"])
        self.tool.measure_fleet_extra = lambda: extra
        self.assertTrue(self.tool.execute(mode="scan")["pressure"])

    def test_fleet_extra_pressure_triggers_scheduled_run(self):
        # Root healthy, fleet-extra full: the run must not skip, because
        # the volume that fills is fleet-extra, not root.
        self.pressure.update(free_bytes=60 * 1024**3, used_percent=40)
        extra = {"mount": "/mnt/fleet-extra", "free_bytes": 10 * 1024**3,
                 "total_bytes": 100 * 1024**3, "used_percent": 90}
        self.tool.measure_fleet_extra = lambda: dict(extra)
        result = self.tool.execute()
        self.assertTrue(result["pressure"])
        self.assertTrue(result["fleet_extra_pressure"])
        self.assertEqual(result["fleet_extra"]["used_percent"], 90)
        self.assertIn("fleet_extra_observed_free_delta_bytes", result)

    def test_no_fleet_extra_mount_keeps_root_only_contract(self):
        self.tool.measure_fleet_extra = lambda: None
        result = self.tool.execute()
        self.assertNotIn("fleet_extra", result)
        self.assertTrue(result["pressure"])

    def fake_devices(self, overrides):
        # Mocked filesystem data: the named paths report the given device,
        # every other path keeps the fixture's real device.
        real_device_of = self.tool.device_of
        def device_of(path):
            rel = str(path)
            if str(self.root) in rel and str(path) == str(self.root):
                return real_device_of(path)
            for fragment, device in overrides.items():
                if rel.endswith(fragment) or f"/{fragment}/" in rel[len(str(self.root)):]:
                    return device
            return real_device_of(path)
        self.tool.device_of = device_of

    def test_target_on_a_different_real_device_is_acted_on_under_that_device(self):
        # The directory name says root filesystem; the intended device is
        # derived as a different one, so the mismatch is recorded, and the
        # target is still acted on -- but its bytes are accounted to the
        # device that really holds them, never to the intended device.
        # (Decided 2026-12-04: refuse-on-mismatch made every strategy
        # that legitimately lives on its own filesystem, such as
        # stale-tmp on a /tmp tmpfs, a permanent no-op.)
        p = self.cache()
        size = p.stat().st_size
        real_device = self.root.stat().st_dev
        self.tool.intended_device = lambda absolute: 424242
        result = self.tool.execute("run", ["package-cache"], True)
        self.assertFalse(p.exists())
        item = result["strategies"][0]
        self.assertEqual(item["candidate_count"], 1)
        self.assertEqual(item["removed_count"], 1)
        self.assertEqual(item["filesystem_devices"], [real_device])
        self.assertEqual(item["reclaimable_bytes_by_filesystem"], {str(real_device): size})
        mismatches = item["filesystem_mismatches"]
        self.assertEqual(len(mismatches), 1)
        self.assertEqual(mismatches[0]["path"], "/var/cache/apt/archives")
        self.assertEqual(mismatches[0]["real_device"], real_device)
        self.assertEqual(mismatches[0]["intended_device"], 424242)
        self.assertEqual(result["filesystem_mismatches"], mismatches)
        self.assertEqual(result["reclaimable_bytes_by_filesystem"],
                         item["reclaimable_bytes_by_filesystem"])

    def test_walk_root_whose_final_hop_lands_on_another_device_is_walked_under_it(self):
        # A fleet-extra path whose final hop lands on a different device:
        # the mismatch is reported, and the walk proceeds under the real
        # device's accounting instead of skipping the root outright.
        target = self.make_file("mnt/fleet-extra/Code/repo/.git/objects/pack/tmp_pack_abc123")
        real_device = self.root.stat().st_dev
        self.tool.intended_device = lambda absolute: 424242
        candidates = self.tool.walk_files("git-tmp-pack")
        self.assertEqual([name for name, _ in candidates], [str(target)])
        mismatches = [r for r in self.tool.filesystem_mismatches if r["strategy"] == "git-tmp-pack"]
        self.assertEqual(len(mismatches), 1)
        self.assertEqual(mismatches[0]["path"], "/mnt/fleet-extra/Code")
        self.assertEqual(mismatches[0]["real_device"], real_device)
        self.assertEqual(mismatches[0]["intended_device"], 424242)
        result = self.tool.execute("run", ["git-tmp-pack"], True)
        self.assertFalse(target.exists())
        self.assertEqual(result["strategies"][0]["removed_count"], 1)

    def test_same_device_target_is_unchanged_and_bytes_follow_the_real_device(self):
        p = self.cache()
        result = self.tool.execute("scan", ["package-cache"], manual=True)
        item = result["strategies"][0]
        self.assertEqual(item["candidate_count"], 1)
        self.assertEqual(item["reclaimable_bytes"], p.stat().st_size)
        self.assertEqual(item["filesystem_devices"], [self.root.stat().st_dev])
        self.assertEqual(item["reclaimable_bytes_by_filesystem"],
                         {str(self.root.stat().st_dev): p.stat().st_size})
        self.assertEqual(result["reclaimable_bytes_by_filesystem"],
                         item["reclaimable_bytes_by_filesystem"])
        self.assertEqual(result["filesystem_mismatches"], [])
        self.assertNotIn("filesystem_mismatches", item)

    def test_inventory_exception_keeps_recorded_mismatches(self):
        # A mismatch recorded before inventory raises still reaches the
        # result; the evidence is the point of the report.
        self.cache()
        def exploding_files(strategy):
            self.tool.record_mismatch(strategy, "/var/cache/apt/archives", 424242,
                                      self.root.stat().st_dev, self.root / "var/cache/apt/archives")
            raise m.StopWork("directory inventory limit")
        self.tool.files = exploding_files
        result = self.tool.execute("run", ["package-cache"], True)
        self.assertEqual(len(result["filesystem_mismatches"]), 1)
        item = result["strategies"][0]
        self.assertEqual(item["filesystem_mismatches"], result["filesystem_mismatches"])

    def test_symlinked_fleet_extra_mount_is_measured_by_its_resolved_path(self):
        # ismount answers False for any symlink, so detection must run on
        # the resolved path or a symlinked fleet anchor is never measured.
        volume = self.root / "fleetvol"
        volume.mkdir()
        link = self.root / "mnt/fleet-extra"
        link.parent.mkdir(parents=True)
        link.symlink_to(volume)
        self.fake_devices({"mnt/fleet-extra": 424242})
        with patch.object(m.os.path, "ismount", lambda p: "fleetvol" in str(p)):
            extra = self.tool.measure_fleet_extra()
        self.assertIsNotNone(extra)
        self.assertEqual(extra["device"], 424242)
        self.assertEqual(extra["mount"], "/mnt/fleet-extra")

    def test_fleet_extra_name_resolving_to_root_device_is_not_the_fleet_volume(self):
        # The mount name is present but the resolved path lands on the root
        # device, so reporting it as fleet-extra would credit the wrong disk.
        (self.root / "mnt/fleet-extra").mkdir(parents=True)
        with patch.object(m.os.path, "ismount", lambda _: True):
            self.assertIsNone(self.tool.measure_fleet_extra())

    def test_healthy_does_not_inventory_run_or_lock(self):
        self.pressure.update(free_bytes=60 * 1024**3, used_percent=40)
        self.tool.files = lambda _: self.fail("healthy path scanned filesystem")
        # Idle lane retirement is the one scheduled exception (HH-286), tested on its own.
        result = self.tool.execute(strategies=[s for s in m.STRATEGIES if s != "fleet-lane-retire"])
        self.assertEqual(result["status"], "skipped")
        self.assertEqual(list((self.root / "run").iterdir()), [])
        self.assertEqual(self.commands, [])

    def test_dry_run_has_no_lock_or_deletion(self):
        p = self.cache()
        result = self.tool.execute("run", ["package-cache"], dry_run=True)
        self.assertEqual(result["status"], "planned")
        self.assertTrue(p.exists())
        self.assertEqual(list((self.root / "run").iterdir()), [])

    def test_healthy_legacy_scan_plan_run_and_scheduled_still_skip_without_inventory(self):
        self.pressure.update(free_bytes=60 * 1024**3, used_percent=40)
        self.tool.files = lambda _: self.fail("automatic healthy path inventoried")
        self.tool.docker_candidates = self.tool.files
        for mode in ("scan", "plan", "run", "scheduled"):
            result = self.tool.execute(mode, ["package-cache"], confirm=True)
            self.assertEqual(result["status"], "skipped")
            self.assertFalse(result["pressure"])
            self.assertNotIn("manual", result)
            self.assertEqual(result["strategies"], [])
        self.assertEqual(list((self.root / "run").iterdir()), [])

    def test_explicit_manual_healthy_scan_and_plan_are_read_only(self):
        self.pressure.update(free_bytes=60 * 1024**3, used_percent=40)
        p = self.cache()
        self.tool.audit = lambda _: self.fail("read-only manual scan wrote audit")
        for mode in ("scan", "plan"):
            result = self.tool.execute(mode, ["package-cache"], manual=True)
            self.assertEqual(result["status"], "planned")
            self.assertTrue(result["manual"])
            self.assertFalse(result["pressure"])
            self.assertEqual(result["candidate_count"], 1)
            self.assertFalse(result["lock"]["acquired"])
            self.assertTrue(p.exists())
        self.assertEqual(list((self.root / "run").iterdir()), [])

    def test_explicit_manual_healthy_run_removes_only_fixture_and_requires_confirmation(self):
        self.pressure.update(free_bytes=60 * 1024**3, used_percent=40)
        p = self.cache()
        self.assertEqual(self.tool.execute("run", ["package-cache"], manual=True)["status"], "failed")
        self.assertTrue(p.exists())
        result = self.tool.execute("run", ["package-cache"], confirm=True, manual=True)
        self.assertEqual(result["status"], "ran")
        self.assertTrue(result["manual"])
        self.assertEqual(result["removed_file_bytes"], 5)
        self.assertEqual(result["observed_free_delta_bytes"], 0)
        self.assertTrue(result["lock"]["released"])
        self.assertFalse(p.exists())

    def test_manual_refuses_scheduled_unknown_duplicate_or_empty_selectors_without_work(self):
        self.tool.files = lambda _: self.fail("invalid manual request inventoried")
        for mode, selectors in [("scheduled", ["package-cache"]), ("run", []),
                                ("run", ["unknown"]), ("scan", ["package-cache"] * 2)]:
            self.assertEqual(self.tool.execute(mode, selectors, confirm=True, manual=True)["status"], "failed")
        self.assertEqual(self.tool.execute("scan", ["package-cache"], manual=1)["status"], "failed")
        self.assertEqual(list((self.root / "run").iterdir()), [])

    def test_manual_run_cannot_bypass_live_or_uncertain_shared_lock(self):
        self.pressure.update(free_bytes=60 * 1024**3, used_percent=40)
        p = self.cache()
        self.assertTrue(self.tool.acquire_lock())
        self.assertEqual(self.tool.execute("run", ["package-cache"], confirm=True, manual=True)["status"], "skipped")
        (self.tool.lock / "dispatch.json").write_text("{}")
        self.assertEqual(self.tool.execute("run", ["package-cache"], confirm=True, manual=True)["status"], "partial")
        self.assertTrue(p.exists())

    def test_manual_busy_stays_empty_but_uncertain_lock_accounts_for_selections(self):
        selected = ["package-cache", "rotated-logs", "docker-build-cache"]
        def acquire():
            self.tool.lock_state = "busy"
            return False
        self.tool.acquire_lock = acquire
        busy = self.tool.execute("run", selected, confirm=True, manual=True)
        self.assertEqual(busy["status"], "skipped")
        self.assertEqual(busy["strategies"], [])
        self.assertEqual(busy["reason"], "shared remote cleanup lock busy; no work started")
        self.assertEqual(busy["lock"], {"path": "/run/fleet-housekeeper.lock", "acquired": False})
        def uncertain():
            self.tool.lock_state = "unknown"
            return False
        self.tool.acquire_lock = uncertain
        result = self.tool.execute("run", selected, confirm=True, manual=True)
        self.assertEqual(result["status"], "partial")
        self.assertEqual([row["id"] for row in result["strategies"]], selected)
        self.assertTrue(all(not row["inventory_complete"] and row["status"] == "partial"
                            and row["candidate_count"] == row["removed_count"] == row["attempted_count"] == 0
                            for row in result["strategies"]))

    def test_manual_stop_before_first_inventory_accounts_for_all_requested_work(self):
        selected = ["package-cache", "rotated-logs"]
        self.tool.files = lambda _: self.fail("stopped request inventoried")
        for cancelled in (False, True):
            self.tool.cancelled = cancelled
            with patch.object(self.tool, "check", side_effect=m.StopWork("synthetic stop")):
                result = self.tool.execute("scan", selected, manual=True)
            self.assertEqual(result["status"], "cancelled" if cancelled else "partial")
            self.assertEqual([row["id"] for row in result["strategies"]], selected)
            self.assertTrue(all(row["inventory_complete"] is False and row["candidate_count"] == 0
                                and "not attempted" in row["reason"] for row in result["strategies"]))
            self.assertEqual(result["cancellation"]["requested"], cancelled)

    def test_manual_cancellation_after_applied_work_preserves_known_and_unattempted_rows(self):
        cache = self.cache()
        selected = ["package-cache", "rotated-logs", "docker-build-cache"]
        remove = self.tool.remove_files
        def remove_then_cancel(*args, **kwargs):
            count = remove(*args, **kwargs)
            self.tool.cancelled = True
            return count
        self.tool.remove_files = remove_then_cancel
        events = []
        self.tool.audit = events.append
        result = self.tool.execute("run", selected, confirm=True, manual=True)
        self.assertEqual(result["status"], "cancelled")
        self.assertFalse(cache.exists())
        self.assertEqual(result["removed_file_bytes"], 5)
        self.assertEqual([row["id"] for row in result["strategies"]], selected)
        first, *unattempted = result["strategies"]
        self.assertTrue(first["inventory_complete"])
        self.assertEqual((first["status"], first["removed_count"]), ("ran", 1))
        self.assertTrue(all(row["inventory_complete"] is False and row["status"] == "partial" for row in unattempted))
        self.assertEqual(events[-1]["event"], "finished")
        self.assertEqual(events[-1]["strategies"], result["strategies"])

    def test_manual_inventory_failure_is_unknown_but_completed_empty_inventory_is_known(self):
        def files(strategy):
            if strategy == "package-cache":
                raise OSError("synthetic inventory failure")
            return []
        self.tool.files = files
        result = self.tool.execute("run", ["package-cache", "rotated-logs"], confirm=True, manual=True)
        self.assertEqual(result["status"], "failed")
        self.assertEqual([(row["id"], row["status"], row["inventory_complete"]) for row in result["strategies"]],
                         [("package-cache", "failed", False), ("rotated-logs", "skipped", True)])

    def test_busy_final_observation_failure_is_partial_with_unknown_full_coverage(self):
        def busy():
            self.tool.lock_state = "busy"
            return False
        self.tool.acquire_lock = busy
        with patch.object(self.tool, "disk", side_effect=[dict(self.pressure), OSError("synthetic disk failure")]):
            result = self.tool.execute("run", ["package-cache"], confirm=True, manual=True)
        self.assertEqual(result["status"], "partial")
        self.assertEqual(len(result["strategies"]), 1)
        self.assertFalse(result["strategies"][0]["inventory_complete"])

    def test_cli_rejects_manual_scheduled_before_constructing_tool(self):
        with patch.object(sys, "argv", ["hoghunter-maintain", "scheduled", "--manual"]), \
                patch.object(m, "Maintenance", side_effect=AssertionError("invalid CLI constructed tool")), \
                contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as error:
                m.main()
        self.assertEqual(error.exception.code, 2)

    def test_cli_explicit_manual_runs_only_synthetic_healthy_fixture(self):
        self.pressure.update(free_bytes=60 * 1024**3, used_percent=40)
        p = self.cache()
        stdout = io.StringIO()
        with patch.object(sys, "argv", ["hoghunter-maintain", "run", "--manual", "--strategy", "package-cache", "--confirm"]), \
                patch.object(m, "Maintenance", return_value=self.tool), patch.object(m.os, "geteuid", return_value=0), \
                patch.object(m.signal, "signal"), contextlib.redirect_stdout(stdout):
            self.assertEqual(m.main(), 0)
        result = json.loads(stdout.getvalue())
        self.assertEqual(result["status"], "ran")
        self.assertTrue(result["manual"])
        self.assertFalse(p.exists())

    def test_confirmation_and_duplicate_unknown_strategy_refused(self):
        for strategies, confirm in [(["package-cache"], False), (["x"], True), (["package-cache"] * 2, True)]:
            self.assertEqual(self.tool.execute("run", strategies, confirm)["status"], "failed")
        self.assertEqual(list((self.root / "run").iterdir()), [])

    def test_run_measures_removed_files_without_claiming_host_delta(self):
        p = self.cache()
        result = self.tool.execute("run", ["package-cache"], True)
        self.assertFalse(p.exists())
        self.assertEqual(result["removed_file_bytes"], 5)
        self.assertEqual(result["reclaimed_bytes"], 0)
        self.assertEqual(result["status"], "ran")
        self.assertTrue(result["lock"]["released"])
        self.assertFalse(self.tool.lock.exists())

    def test_active_symlink_hardlink_recent_and_keep_are_preserved(self):
        p = self.cache()
        s = p.stat()
        self.tool.active_files = lambda: {(s.st_dev, s.st_ino)}
        self.assertEqual(self.tool.execute("run", ["package-cache"], True)["status"], "skipped")
        self.assertTrue(p.exists())
        self.tool.active_files = lambda: set()
        os.link(p, p.with_name("hard.deb"))
        p.with_name("symlink.deb").symlink_to(p)
        self.assertEqual(self.tool.files("package-cache"), [])
        p.with_name("hard.deb").unlink()
        self.tool.clock = lambda: 0
        self.assertEqual(self.tool.files("package-cache"), [])
        self.tool.clock = lambda: self.now
        p.with_name(".JANITOR-KEEP").touch()
        self.assertEqual(self.tool.files("package-cache"), [])

    def test_changed_file_and_unknown_active_inventory_fail_closed(self):
        p = self.cache()
        candidates = self.tool.files("package-cache")
        p.write_text("changed")
        self.assertEqual(self.tool.remove_files("package-cache", candidates), 0)
        self.tool.active_files = lambda: (_ for _ in ()).throw(PermissionError())
        self.assertEqual(self.tool.execute("run", ["package-cache"], True)["status"], "failed")
        self.assertTrue(p.exists())

    def test_only_rotated_non_audit_logs_are_eligible(self):
        directory = self.root / "var/log/fleet-backup"
        directory.mkdir(parents=True)
        for name in ["backup.log", "backup.log.1.gz", "audit.log.1.gz", "auth.log.1.gz", "security.log.1.gz", "data.db.tmp"]:
            (directory / name).touch()
        self.assertEqual([name for name, _ in self.tool.files("rotated-logs")], ["backup.log.1.gz"])

    def make_file(self, relative, data=b"x"):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    def test_git_tmp_pack_only_old_pack_files_are_eligible(self):
        pack = "mnt/fleet-extra/Code/repo/.git/objects/pack/tmp_pack_abc123"
        eligible = self.make_file(pack)
        self.make_file("mnt/fleet-extra/Code/repo/.git/objects/pack/pack-abc.idx")
        self.make_file("mnt/fleet-extra/Code/repo/tmp_pack_stray")
        self.make_file("mnt/fleet-extra/Code/repo/.git/objects/tmp_pack_wrong_level")
        self.assertEqual([name for name, _ in self.tool.walk_files("git-tmp-pack")], [str(eligible)])
        self.tool.clock = lambda: 0
        self.assertEqual(self.tool.walk_files("git-tmp-pack"), [])

    def test_git_tmp_pack_open_file_is_skipped_on_run(self):
        target = self.make_file("mnt/fleet-extra/Code/repo/.git/objects/pack/tmp_pack_open")
        s = target.stat()
        self.tool.active_files = lambda: {(s.st_dev, s.st_ino)}
        result = self.tool.execute("run", ["git-tmp-pack"], True)
        self.assertEqual(result["strategies"][0]["removed_count"], 0)
        self.assertTrue(target.exists())
        self.tool.active_files = lambda: set()
        result = self.tool.execute("run", ["git-tmp-pack"], True)
        self.assertEqual(result["strategies"][0]["removed_count"], 1)
        self.assertFalse(target.exists())
        self.assertEqual(self.commands, [])

    def test_node_package_cache_sweeps_only_fixed_cache_roots(self):
        npm = self.make_file("root/.npm/_cacache/content-v2/sha512/ab/cd/entry", b"npmcache")
        pnpm = self.make_file("mnt/fleet-extra/.local/share/pnpm/store/v3/files/00/entry", b"pnpmcache")
        outside = self.make_file("root/.npm/package.json", b"keepme")
        names = [name for name, _ in self.tool.walk_files("node-package-cache")]
        self.assertEqual(names, sorted([str(npm), str(pnpm)]))
        result = self.tool.execute("run", ["node-package-cache"], True)
        self.assertEqual(result["strategies"][0]["removed_count"], 2)
        self.assertFalse(npm.exists())
        self.assertFalse(pnpm.exists())
        self.assertTrue(outside.exists())
        self.assertEqual(self.commands, [])

    def test_agent_tmp_dirs_only_old_idle_trees_are_eligible(self):
        scratch = self.make_file("tmp/agentic-vitest-1cb86-mx7u9gcp/run/inner.js", b"scratch")
        self.make_file("tmp/agentic-vitest-1cb86-mx7u9gcp/run/deep/result.json", b"{}")
        self.assertEqual([name for name, _ in self.tool.dir_trees("agent-tmp-dirs")],
                         [str(scratch.parent.parent)])
        self.tool.clock = lambda: 0
        self.assertEqual(self.tool.dir_trees("agent-tmp-dirs"), [])

    def test_agent_tmp_dirs_denylist_symlink_fresh_and_nonregular_refused(self):
        self.make_file("tmp/afc-mcp1/old.txt")
        self.make_file("tmp/systemd-private-system/system/old.conf")
        self.make_file("tmp/snap-private-tmp/old.txt")
        self.make_file("tmp/snap.store/old.txt")
        self.make_file("tmp/.X11-unix/X0")
        target = self.root / "tmp/afc-open/old.txt"
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(b"x")
        (self.root / "tmp/afc-link").symlink_to(target.parent)
        fresh = self.make_file("tmp/asx/just-written.txt")
        import os as _os
        _os.utime(fresh, (self.now - 100, self.now - 100))
        pipe = self.root / "tmp/afc-fifo/pipe"
        pipe.parent.mkdir(parents=True, exist_ok=True)
        _os.mkfifo(pipe)
        names = [name for name, _ in self.tool.dir_trees("agent-tmp-dirs")]
        self.assertEqual(sorted(names), sorted([str(self.root / "tmp/afc-mcp1"),
                                                str(target.parent)]))

    def test_agent_tmp_dirs_report_only_in_run_mode(self):
        self.make_file("tmp/afc-main-2808/out.log", b"log")
        result = self.tool.execute("run", ["agent-tmp-dirs"], True)
        item = result["strategies"][0]
        self.assertEqual(item["status"], "report-only")
        self.assertEqual(item["removed_count"], 0)
        self.assertEqual(item["candidate_count"], 1)
        self.assertTrue((self.root / "tmp/afc-main-2808/out.log").exists())
        self.assertEqual(self.commands, [])

    def test_agent_tmp_dirs_whose_dir_is_a_process_cwd_is_not_reported(self):
        directory = self.root / "tmp/afc-cwd-held"
        directory.mkdir(parents=True, exist_ok=True)
        (directory / "old.txt").write_bytes(b"x")
        s = directory.stat()
        self.tool.active_files = lambda: {(s.st_dev, s.st_ino)}
        self.assertEqual(self.tool.dir_trees("agent-tmp-dirs"), [])
        self.tool.active_files = lambda: set()
        self.assertEqual(len(self.tool.dir_trees("agent-tmp-dirs")), 1)

    def test_agent_tmp_dirs_is_in_scheduled_defaults(self):
        result = self.tool.execute()
        ids = [item["id"] for item in result["strategies"]]
        self.assertIn("agent-tmp-dirs", ids)

    def test_agent_tmp_dirs_remove_dir_trees_removes_idle_tree_when_activated(self):
        directory = self.make_file("tmp/afc-activated/run/old.txt", b"payload")
        self.make_file("tmp/afc-activated/run/nested/deep.txt", b"deep")
        m.AGENT_TMP_DIRS_REPORT_ONLY = False
        self.addCleanup(setattr, m, "AGENT_TMP_DIRS_REPORT_ONLY", True)
        candidates = self.tool.dir_trees("agent-tmp-dirs")
        removed = self.tool.remove_dir_trees("agent-tmp-dirs", candidates)
        self.assertEqual(removed, 2)
        self.assertFalse(directory.parent.parent.exists())

    def test_agent_tmp_dirs_remove_dir_trees_skips_when_a_file_turned_fresh(self):
        fresh = self.make_file("tmp/afc-turned-fresh/run/old.txt", b"payload")
        m.AGENT_TMP_DIRS_REPORT_ONLY = False
        self.addCleanup(setattr, m, "AGENT_TMP_DIRS_REPORT_ONLY", True)
        import time as _time
        candidates = self.tool.dir_trees("agent-tmp-dirs")
        import os as _os
        _os.utime(fresh, (self.now - 100, self.now - 100))
        removed = self.tool.remove_dir_trees("agent-tmp-dirs", candidates)
        self.assertEqual(removed, 0)
        self.assertTrue(fresh.exists())

    def test_stale_tmp_apt_crash_and_journal_archived_selection(self):
        tmp = self.make_file("tmp/stale-file")
        self.make_file("tmp/nested/inner")
        crash = self.make_file("var/crash/app.crash")
        self.make_file("var/crash/notes.txt")
        archived = self.make_file("var/log/journal/machine/system@0001-0002.journal~")
        active = self.make_file("var/log/journal/machine/system.journal")
        self.assertEqual([name for name, _ in self.tool.files("stale-tmp")], ["stale-file"])
        self.assertEqual([name for name, _ in self.tool.files("apt-crash")], ["app.crash"])
        self.assertEqual([name for name, _ in self.tool.walk_files("journal-archived")], [str(archived)])
        result = self.tool.execute("run", ["stale-tmp", "apt-crash", "journal-archived"], True)
        self.assertEqual([item["removed_count"] for item in result["strategies"]], [1, 1, 1])
        self.assertFalse(tmp.exists())
        self.assertFalse(crash.exists())
        self.assertFalse(archived.exists())
        self.assertTrue(active.exists())
        self.assertEqual(self.commands, [])

    def test_new_strategies_are_in_scheduled_defaults_without_docker_images(self):
        result = self.tool.execute()
        ids = [item["id"] for item in result["strategies"]]
        for strategy in ("git-tmp-pack", "node-package-cache", "stale-tmp", "apt-crash", "journal-archived",
                         "fleet-scratch", "fleet-agent-cache", "fleet-lane-deps"):
            self.assertIn(strategy, ids)
        self.assertNotIn("docker-images", ids)
        self.assertFalse(any("image" in part for command in self.commands for part in command))

    def test_buildx_relative_human_duration_last_used_at_is_supported(self):
        self.assertEqual(self.tool.buildx_age_seconds("Less than a second ago"), 0)
        self.assertEqual(self.tool.buildx_age_seconds("About a minute ago"), 0)
        self.assertEqual(self.tool.buildx_age_seconds("6 hours ago"), 6 * 3600)
        self.assertEqual(self.tool.buildx_age_seconds("8 days ago"), 8 * 86400)
        self.assertEqual(self.tool.buildx_age_seconds("2 weeks ago"), 14 * 86400)
        self.assertEqual(self.tool.buildx_age_seconds("a month ago"), 28 * 86400)
        for bad in ("", "unknown", "just now", None, 42):
            with self.assertRaises(ValueError):
                self.tool.buildx_age_seconds(bad)
        records = [
            dict(ID="old1234567890", Reclaimable=True, Mutable=False, Shared=False, Type="regular",
                 LastUsedAt="2 weeks ago", Size="1.5MB"),
            dict(ID="fresh12345678", Reclaimable=True, Mutable=False, Shared=False, Type="regular",
                 LastUsedAt="6 hours ago", Size="10GB"),
            dict(ID="about1234567890", Reclaimable=True, Mutable=False, Shared=False, Type="regular",
                 LastUsedAt="About a day ago", Size="5GB"),
            dict(ID="weird1234567890", Reclaimable=True, Mutable=False, Shared=False, Type="regular",
                 LastUsedAt="sometime last decade", Size="5GB"),
            dict(ID="null1234567890", Reclaimable=True, Mutable=False, Shared=False, Type="regular",
                 LastUsedAt=None, Size="5GB"),
        ]
        # 2026-12-05 minus 6 hours is <7d; missing/unrecognized LastUsedAt records are skipped instead
        # of aborting valid old records; "About a week ago" stays strictly under 7d so rounded
        # go-units strings cannot prune recent cache records; "About a month ago" is eligible.
        records.append(dict(ID="aboutw123456789", Reclaimable=True, Mutable=False, Shared=False, Type="regular",
                            LastUsedAt="About a week ago", Size="7GB"))
        records.append(dict(ID="aboutm123456789", Reclaimable=True, Mutable=False, Shared=False, Type="regular",
                            LastUsedAt="About a month ago", Size="8GB"))
        self.tool.runner = lambda argv: (0, "Driver: docker\nEndpoint: default\n" if argv[-1] == "inspect" else "\n".join(map(json.dumps, records)))
        self.assertEqual(self.tool.docker_candidates("docker-build-cache"), ["old1234567890", "aboutm123456789"])

    def test_git_tmp_pack_finds_nested_repos_and_uses_seven_day_floor(self):
        # Dense source tree and non-repo documentation files must not consume WALK_LIMIT or hide pack
        # tmp files; nested repos up to max_depth are found, and the 7-day floor protects SMB writes.
        target = self.make_file("mnt/fleet-extra/Code/repo/.git/objects/pack/tmp_pack_1234", b"packdata")
        nested = self.make_file("mnt/fleet-extra/Code/org/subrepo/.git/objects/pack/tmp_pack_nested", b"nest")
        recent = self.make_file("mnt/fleet-extra/Code/repo/.git/objects/pack/tmp_pack_fresh", b"fresh")
        for i in range(15):
            self.make_file(f"mnt/fleet-extra/Code/repo/src/dir{i}/file.ts", b"code")
            self.make_file(f"mnt/fleet-extra/Code/Docs/doc-{i}.md", b"doc")
        os.utime(recent, (self.now - 3 * 86400, self.now - 3 * 86400))
        with patch.object(m, "WALK_LIMIT", 10):
            candidates = self.tool.walk_files("git-tmp-pack")
        self.assertEqual([p for p, _ in candidates], [str(nested), str(target)])

    def test_walk_limit_overflow_fails_only_that_strategy_closed(self):
        for i in range(5):
            self.make_file(f"root/.npm/_cacache/sub/{i}.dat", b"x")
        deb = self.cache()
        with patch.object(m, "WALK_LIMIT", 2):
            result = self.tool.execute("run", ["node-package-cache", "package-cache"], True)
        self.assertEqual(result["status"], "partial")
        by_id = {row["id"]: row for row in result["strategies"]}
        self.assertEqual(by_id["node-package-cache"]["status"], "failed")
        self.assertEqual(by_id["package-cache"]["status"], "ran")
        self.assertFalse(deb.exists())

    def test_fleet_scratch_and_agent_cache_reclaim_and_attribute_bytes_by_filesystem(self):
        scratch = self.make_file("mnt/fleet-extra/apps/scratch/old.json", b"scratch")
        agent_tmp = self.make_file("mnt/fleet-extra/agent-cache/tmp/junk.log", b"tmp")
        pip_cache = self.make_file("mnt/fleet-extra/agent-cache/cache/pip/wheel.whl", b"wheeldata")
        git_keep = self.make_file("mnt/fleet-extra/apps/scratch/repo/.git/config", b"git")
        wt_marker = self.make_file("mnt/fleet-extra/apps/scratch/worktree/.git", b"gitdir: /somewhere\n")
        wt_file = self.make_file("mnt/fleet-extra/apps/scratch/worktree/notes.txt", b"keepwt")
        kept = self.make_file("mnt/fleet-extra/apps/scratch/protected/file.txt", b"keep")
        (kept.parent / ".janitor-keep").touch()
        with patch.object(m, "SCRATCH_REPORT_ONLY", False):
            result = self.tool.execute("run", ["fleet-scratch", "fleet-agent-cache"], True)
        self.assertEqual(result["status"], "ran")
        self.assertFalse(scratch.exists())
        self.assertFalse(agent_tmp.exists())
        self.assertFalse(pip_cache.exists())
        self.assertTrue(git_keep.exists())
        self.assertTrue(wt_marker.exists())
        self.assertTrue(wt_file.exists())
        self.assertTrue(kept.exists())
        dev_key = str(self.root.stat().st_dev)
        expected_bytes = len(b"scratch") + len(b"tmp") + len(b"wheeldata")
        self.assertEqual(result["removed_file_bytes"], expected_bytes)
        self.assertEqual(result["removed_file_bytes_by_filesystem"], {dev_key: expected_bytes})

    def test_agent_files_and_installed_tools_are_never_removed(self):
        """HH-311:  scratch is only reported, and only pip's cache is cleaned."""
        kept = [self.make_file(f"mnt/fleet-extra/{name}", b"x") for name in (
            "apps/scratch/claude/work/photo.jpg", "agent-cache/tmp/session/notes.txt", "scratch/input.csv",
            "agent-cache/cache/ms-playwright/chromium-1259/chrome-linux64/chrome",
            "agent-cache/cache/uv/archive-v0/pkg/module.py", "agent-cache/cache/prisma/engines/query-engine",
            "agent-cache/cache/node-gyp/22.0.0/include/node/node.h")]
        result = self.tool.execute("run", ["fleet-scratch", "fleet-agent-cache"], True)
        by_id = {row["id"]: row for row in result["strategies"]}
        self.assertEqual(by_id["fleet-scratch"]["status"], "report-only")
        self.assertEqual(by_id["fleet-scratch"]["removed_count"], 0)
        self.assertEqual(by_id["fleet-agent-cache"]["removed_count"], 0)
        for path in kept:
            self.assertTrue(path.exists(), f"should keep {path}")

    def test_fleet_lane_deps_safety_guards_cargo_symlinks_and_hardlinks(self):
        lane = self.linked_lane("BotFleet", "codex-old-lane")
        nm_file = lane / "node_modules/pkg/index.js"
        nm_file.parent.mkdir(parents=True)
        nm_file.write_bytes(b"singlelink")
        bin_dir = lane / "node_modules/.bin"
        bin_dir.mkdir(parents=True)
        (bin_dir / "tool").symlink_to("../pkg/index.js")
        # Hardlinked file inside pnpm node_modules must be unlinked but credit 0 bytes
        store_file = self.make_file("mnt/fleet-extra/.pnpm-store/v3/shared", b"shared1234567890")
        os.link(store_file, lane / "node_modules/pkg/shared.js")
        # Cargo target WITH sibling Cargo.toml -> eligible; WITHOUT Cargo.toml -> kept
        (lane / "Cargo.toml").write_text("[package]\nname='x'\n")
        cargo_obj = lane / "target/debug/out"
        cargo_obj.parent.mkdir(parents=True)
        cargo_obj.write_bytes(b"bin")
        non_cargo = self.make_file("mnt/fleet-extra/apps/lanes/Other/ag-a/target/data.txt", b"keep")
        self.linked_lane("Other", "ag-a")
        # Nested .git inside node_modules -> entire dep dir refused
        bad_lane = self.linked_lane("Other", "ag-nested")
        nested_git = bad_lane / "node_modules/vendor/.git/HEAD"
        nested_git.parent.mkdir(parents=True)
        nested_git.write_text("ref: main\n")
        # Primary clone (.git is dir, not file) -> refused
        clone_lane = self.root / "mnt/fleet-extra/apps/lanes/Other/primary-clone"
        (clone_lane / ".git").mkdir(parents=True)
        clone_nm = clone_lane / "node_modules/x.js"
        clone_nm.parent.mkdir(parents=True)
        clone_nm.write_bytes(b"clone")

        result = self.tool.execute("run", ["fleet-lane-deps"], True)
        self.assertEqual(result["status"], "ran")
        self.assertEqual(result["candidate_count"], 2)
        self.assertEqual(result["strategies"][0]["candidate_count"], 2)
        self.assertEqual(result["strategies"][0]["removed_count"], 2)
        self.assertFalse((lane / "node_modules").exists())
        self.assertFalse((lane / "target").exists())
        self.assertTrue(store_file.exists())
        self.assertTrue(non_cargo.exists())
        self.assertTrue(nested_git.exists())
        self.assertTrue(clone_nm.exists())
        expected_bytes = len(b"singlelink") + len(b"bin")
        self.assertEqual(result["removed_file_bytes"], expected_bytes)

    def test_interrupted_lane_cleanup_preserves_partial_evidence(self):
        target = self.linked_lane("App", "interrupted") / "node_modules"
        target.mkdir()
        for name in ("a", "z"):
            (target / name).write_bytes(b"fixture")
        real_unlink = os.unlink

        def interrupted(name, *args, **kwargs):
            if name == "a":
                raise OSError("file changed")
            return real_unlink(name, *args, **kwargs)

        with patch.object(m.os, "unlink", side_effect=interrupted):
            result = self.tool.execute("run", ["fleet-lane-deps"], True)
        self.assertEqual(result["status"], "partial")
        self.assertEqual(result["strategies"][0]["status"], "partial")
        self.assertEqual(result["removed_file_bytes"], 7)
        self.assertFalse((target / "z").exists())
        self.assertTrue((target / "a").exists())

    def test_partial_lane_unlinks_are_not_reported_as_a_skip(self):
        lane = self.linked_lane("App", "partial")
        target = lane / "node_modules"
        target.mkdir()
        (target / "package").write_bytes(b"fixture")
        real_rmdir = os.rmdir

        def held(name, *args, **kwargs):
            if name == "node_modules":
                raise OSError("directory still in use")
            return real_rmdir(name, *args, **kwargs)

        with patch.object(m.os, "rmdir", side_effect=held):
            result = self.tool.execute("run", ["fleet-lane-deps"], True)
        self.assertEqual(result["status"], "partial")
        self.assertEqual(result["strategies"][0]["status"], "partial")
        self.assertEqual(result["strategies"][0]["removed_count"], 0)
        self.assertEqual(result["removed_file_bytes"], 7)
        self.assertTrue(target.is_dir())

    def test_partial_lane_unlink_and_failed_inventory_still_report_partial(self):
        target = self.linked_lane("App", "mixed") / "node_modules"
        target.mkdir()
        (target / "package").write_bytes(b"fixture")
        real_rmdir = os.rmdir

        def held(name, *args, **kwargs):
            if name == "node_modules":
                raise OSError("directory still in use")
            return real_rmdir(name, *args, **kwargs)

        with patch.object(m.os, "rmdir", side_effect=held), \
                patch.object(self.tool, "files", side_effect=OSError("inventory unavailable")):
            result = self.tool.execute("run", ["rotated-logs", "fleet-lane-deps"], True)
        self.assertEqual([s["status"] for s in result["strategies"]], ["failed", "partial"])
        self.assertEqual(result["removed_file_bytes"], 7)
        self.assertEqual(result["status"], "partial")

    def test_fleet_lane_deps_skips_tracked_trees_and_git_probe_failures(self):
        lane = self.linked_lane("BotFleet", "codex-tracked")
        tracked = lane / "node_modules/vendor/index.js"
        tracked.parent.mkdir(parents=True)
        tracked.write_bytes(b"tracked")
        self.tool.runner = lambda argv, **_: (0, "node_modules/vendor/index.js\0")
        self.assertEqual(self.tool.lane_deps_candidates(), [])
        self.tool.runner = lambda argv, **_: (128, "")
        self.assertEqual(self.tool.lane_deps_candidates(), [])
        self.tool.runner = lambda argv, **_: (0, "")
        self.assertEqual(len(self.tool.lane_deps_candidates()), 1)

    def test_lane_git_requires_reciprocal_binding_and_expected_owner(self):
        lane = self.linked_lane("App", "first")
        other_lane = self.linked_lane("App", "second")
        other_repo = self.linked_lane("Other", "first")
        marker = lane / ".git"
        valid = marker.read_text()
        target = lane / "node_modules"
        expected_identity = self.tool.lane_git_identity()
        with patch.object(self.tool, "runner", return_value=(0, "")) as runner:
            self.assertFalse(self.tool.has_tracked_files(lane, target))
            self.assertEqual(runner.call_args.kwargs, {"identity": expected_identity})
            runner.reset_mock()
            for other in (other_lane, other_repo):
                marker.write_text((other / ".git").read_text())
                self.assertTrue(self.tool.has_tracked_files(lane, target))
            marker.write_text(valid)
            self.tool.lane_git_identity = lambda: (os.geteuid() + 1, os.getegid(), [])
            self.assertTrue(self.tool.has_tracked_files(lane, target))
            runner.assert_not_called()

    def test_lane_git_preserves_non_ascii_literal_paths_and_refuses_failed_recheck(self):
        lane = self.linked_lane("App", "first")
        relative = "日本語[docs]/node_modules"
        dep = self.make_file(f"mnt/fleet-extra/apps/lanes/App/first/{relative}/index.js", b"x")
        # Scan: ls-files, check-ignore, status.  Removal: status, then the ls-files recheck that fails.
        answers = [(0, ""), (0, ""), (0, ""), (0, ""), (128, "")]
        with patch.object(self.tool, "runner", side_effect=answers) as runner:
            result = self.tool.execute("run", ["fleet-lane-deps"], True)
        self.assertEqual(result["candidate_count"], 1)
        self.assertEqual(result["strategies"][0]["removed_count"], 0)
        self.assertTrue(dep.exists())
        self.assertEqual(runner.call_count, len(answers))
        for call in runner.call_args_list:
            self.assertEqual(call.kwargs["identity"], self.tool.lane_git_identity())
            if "status" not in call.args[0]:
                self.assertEqual(call.args[0][-2:], ["--", "./" + relative])

    def test_real_git_distinguishes_ignored_tracked_and_untracked_work(self):
        repo = self.tool.path("/mnt/fleet-extra/Code/App")
        lane = self.tool.path("/mnt/fleet-extra/apps/lanes/App/first")
        repo.mkdir(parents=True)
        lane.parent.mkdir(parents=True)
        def git(root, *args):
            subprocess.run(["/usr/bin/git", "-C", str(root), "-c", "user.name=Test",
                            "-c", "user.email=test@example.invalid", *args], check=True,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           env={"HOME": str(self.root), "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1"})
        git(repo, "init")
        (repo / ".gitignore").write_text("dist/\nnode_modules/\n")
        git(repo, "add", ".gitignore")
        git(repo, "commit", "-m", "fixture")
        git(repo, "worktree", "add", "--detach", str(lane))
        # Exercise the production subprocess environment without needing root.
        self.tool.runner = lambda argv, **_: self.tool.command(argv, identity=(None, None, None))
        for name in ("dist", ":日本語[docs]/node_modules", ".venv"):
            target = lane / name
            target.mkdir(parents=True)
            (target / "work").write_text("retain unless ignored")
            self.assertEqual(self.tool.lane_tree_blocked_by_git(lane, target), name == ".venv")
            git(lane, "--literal-pathspecs", "add", "--force", "--", name + "/work")
            self.assertTrue(self.tool.lane_tree_blocked_by_git(lane, target))

    @unittest.skipUnless(sys.platform == "linux" and os.geteuid() == 0, "requires root on Linux")
    def test_command_drops_uid_gid_and_supplementary_groups(self):
        account = m.pwd.getpwnam("nobody")
        code, result = self.tool.command(
            [sys.executable, "-c", "import os; print(os.getuid(), os.getgid(), os.getgroups())"],
            identity=(account.pw_uid, account.pw_gid, []),
        )
        self.assertEqual(code, 0)
        self.assertEqual(result.strip(), f"{account.pw_uid} {account.pw_gid} []")

    def test_lane_deps_manual_selector_completes_only_that_lane(self):
        self.linked_lane("App", "ours")
        self.linked_lane("App", "other")
        chosen = self.make_file("mnt/fleet-extra/apps/lanes/App/ours/node_modules/a.js", b"1")
        other = self.make_file("mnt/fleet-extra/apps/lanes/App/other/node_modules/a.js", b"2")
        with patch.object(m, "LANE_DEPS_WALK_LIMIT", 2):
            result = self.tool.execute("run", ["fleet-lane-deps"], True, manual=True, lane_scope="App/ours")
        self.assertEqual(result["status"], "ran")
        self.assertEqual(result["strategies"][0]["scope"], {"kind": "lane", "lane": "App/ours"})
        self.assertFalse(chosen.exists())
        self.assertTrue(other.exists())
        for scope in ("../ours", "App/missing", "App/other/node_modules"):
            invalid = self.tool.execute("scan", ["fleet-lane-deps"], manual=True, lane_scope=scope)
            self.assertEqual(invalid["status"], "failed")
        self.assertEqual(self.tool.execute("run", ["fleet-lane-deps"], True, lane_scope="App/other")["status"], "failed")
        self.assertTrue(other.exists())

    def test_lane_deps_scheduled_rotates_through_shards_and_keeps_incomplete_scope(self):
        selectors = ("App/number-one", "App/number-two")
        for selector in selectors:
            self.linked_lane(*selector.split("/"))
        paths = [self.make_file(f"mnt/fleet-extra/apps/lanes/{selector}/node_modules/a.js", b"1")
                 for selector in selectors]
        initial_cycle = self.now // (86400 * m.LANE_DEPS_SHARDS)
        assignments = []
        for cycle in (initial_cycle, initial_cycle + 1):
            indexes = []
            shards = [self.tool.lane_dep_shard(selector, cycle) for selector in selectors]
            assignments.append(shards)
            for shard in range(m.LANE_DEPS_SHARDS):
                self.now = (cycle * m.LANE_DEPS_SHARDS + shard) * 86400
                probe = self.tool.execute("scheduled", ["fleet-lane-deps"], dry_run=True)
                scope = probe["strategies"][0]["scope"]
                indexes.append(scope["index"])
                self.assertEqual(scope["cycle"], cycle)
                self.assertEqual(probe["candidate_count"], shards.count(scope["index"]))
            self.assertEqual(indexes, list(range(m.LANE_DEPS_SHARDS)))
        self.assertNotEqual(*assignments)
        self.now = ((initial_cycle + 1) * m.LANE_DEPS_SHARDS + assignments[-1][0]) * 86400
        with patch.object(m, "LANE_DEPS_WALK_LIMIT", 1):
            result = self.tool.execute("scheduled", ["fleet-lane-deps"])
        self.assertEqual(result["status"], "partial")
        self.assertFalse(result["strategies"][0]["inventory_complete"])
        self.assertTrue(all(path.exists() for path in paths))

    def test_fleet_lane_deps_matches_lanes_rule_and_requires_git_ignore_for_dist_build(self):
        self.linked_lane("BotFleet", "ag-lanes-rule")
        mypy_file = self.make_file("mnt/fleet-extra/apps/lanes/BotFleet/ag-lanes-rule/.mypy_cache/x.json", b"m")
        ruff_file = self.make_file("mnt/fleet-extra/apps/lanes/BotFleet/ag-lanes-rule/.ruff_cache/x", b"r")
        untracked_build = self.make_file("mnt/fleet-extra/apps/lanes/BotFleet/ag-lanes-rule/build/hand.txt", b"h")
        ignored_dist = self.make_file("mnt/fleet-extra/apps/lanes/BotFleet/ag-lanes-rule/dist/bundle.js", b"d")
        # Linux makes no DerivedData, so a folder of that name is somebody's copy (HH-300).
        # The walk does not enter it either, so a build or dist folder inside the copy stays too.
        derived = [self.make_file("mnt/fleet-extra/apps/lanes/BotFleet/ag-lanes-rule/DerivedData/" + name, b"p")
                   for name in ("fix.patch", "build/out.js", "dist/bundle.js")]

        def git_stub(argv, **_):
            if "check-ignore" in argv:
                return (0, "") if argv[-1].startswith(("./dist", "./DerivedData")) else (1, "")
            return (0, "")

        self.tool.runner = git_stub
        result = self.tool.execute("run", ["fleet-lane-deps"], True)
        self.assertEqual(result["status"], "ran")
        self.assertEqual(result["strategies"][0]["removed_count"], 1)
        self.assertFalse(ignored_dist.exists())
        self.assertEqual([f.exists() for f in derived], [True, True, True])
        self.assertTrue(mypy_file.exists())
        self.assertTrue(ruff_file.exists())
        self.assertTrue(untracked_build.exists())

    def test_fleet_lane_deps_handles_over_limit_pnpm_subdirs_without_partial_abort(self):
        # A node_modules or .pnpm subdirectory with >= LIMIT (1000) entries
        # must still delete completely without triggering self.protected()'s
        # 1000-entry directory cap mid-deletion.
        lane = self.linked_lane("BotFleet", "codex-dense-pnpm")
        pnpm_dir = lane / "node_modules/.pnpm"
        pnpm_dir.mkdir(parents=True)
        for i in range(15):
            (pnpm_dir / f"pkg-{i}.txt").write_bytes(b"p")
        with patch.object(m, "LIMIT", 10):
            result = self.tool.execute("run", ["fleet-lane-deps"], True)
        self.assertEqual(result["status"], "ran")
        self.assertFalse((lane / "node_modules").exists())
        # Ancestor lane .janitor-keep and nested .janitor-keep inside node_modules still protect
        keep_lane = self.linked_lane("BotFleet", "codex-kept-pnpm")
        kept_file = keep_lane / "node_modules/.pnpm/kept.txt"
        kept_file.parent.mkdir(parents=True)
        kept_file.write_bytes(b"k")
        (keep_lane / "node_modules/.JANITOR-KEEP").touch()
        with patch.object(m, "LIMIT", 10):
            res2 = self.tool.execute("run", ["fleet-lane-deps"], True)
        self.assertEqual(res2["status"], "skipped")
        self.assertTrue(kept_file.exists())

    def test_fleet_scratch_skips_node_modules_and_isolates_per_root_walk_limit(self):
        # node_modules inside scratch must be skipped, and each SCRATCH_ROOTS entry
        # has its own walk counter rather than sharing across roots.
        for i in range(8):
            self.make_file(f"mnt/fleet-extra/apps/scratch/proj/node_modules/p{i}.js", b"nm")
        for i in range(3):
            self.make_file(f"mnt/fleet-extra/apps/scratch/old-{i}.txt", b"s")
        for i in range(3):
            self.make_file(f"mnt/fleet-extra/agent-cache/tmp/tmp-{i}.log", b"t")
        with patch.object(m, "WALK_LIMIT", 5), patch.object(m, "SCRATCH_REPORT_ONLY", False):
            result = self.tool.execute("run", ["fleet-scratch"], True)
        self.assertEqual(result["status"], "ran")
        self.assertEqual(result["strategies"][0]["removed_count"], 6)
        self.assertTrue((self.root / "mnt/fleet-extra/apps/scratch/proj/node_modules/p0.js").exists())

    def test_fleet_scratch_preserves_recovery_archives_databases_and_bins(self):
        tar_gz = self.make_file("mnt/fleet-extra/apps/scratch/codex/botfleet-pr761-recovery.tar.gz", b"tar")
        tar_zst = self.make_file("mnt/fleet-extra/apps/scratch/save.tar.zst", b"zst")
        tar_br = self.make_file("mnt/fleet-extra/apps/scratch/archive.tar.br", b"br")
        db_file = self.make_file("mnt/fleet-extra/apps/scratch/state.sqlite", b"db")
        wal_file = self.make_file("mnt/fleet-extra/apps/scratch/state.sqlite-wal", b"wal")
        jrn_file = self.make_file("mnt/fleet-extra/apps/scratch/state.sqlite3-journal", b"jrn")
        db_wal = self.make_file("mnt/fleet-extra/apps/scratch/app.db-wal", b"dbwal")
        recovery_note = self.make_file("mnt/fleet-extra/apps/scratch/recovery-notes.txt", b"note")
        bin_tool = self.make_file("mnt/fleet-extra/apps/scratch/bin/helper", b"bin")
        shim_tool = self.make_file("mnt/fleet-extra/apps/scratch/bin-shim/shim", b"shim")
        junk = self.make_file("mnt/fleet-extra/apps/scratch/temp-output.log", b"junk")
        with patch.object(m, "SCRATCH_REPORT_ONLY", False):
            result = self.tool.execute("run", ["fleet-scratch"], True)
        self.assertEqual(result["status"], "ran")
        self.assertFalse(junk.exists())
        for kept_path in (tar_gz, tar_zst, tar_br, db_file, wal_file, jrn_file, db_wal, recovery_note, bin_tool, shim_tool):
            self.assertTrue(kept_path.exists(), f"should keep {kept_path}")

    def test_fleet_agent_cache_isolates_walk_limit_per_root_while_node_cache_stays_aggregate(self):
        # fleet-agent-cache gives each root its own WALK_LIMIT budget, while
        # node-package-cache preserves the single aggregate WALK_LIMIT across roots.
        uv_files = [self.make_file(f"mnt/fleet-extra/agent-cache/pip/u{i}.whl", b"u") for i in range(4)]
        pip_files = [self.make_file(f"mnt/fleet-extra/agent-cache/cache/pip/p{i}.whl", b"p") for i in range(4)]
        npm_a = [self.make_file(f"root/.npm/_cacache/a{i}.dat", b"a") for i in range(4)]
        npm_b = [self.make_file(f"home/jay/.npm/_cacache/b{i}.dat", b"b") for i in range(4)]
        with patch.object(m, "WALK_LIMIT", 5):
            result = self.tool.execute("run", ["fleet-agent-cache", "node-package-cache"], True)
        self.assertEqual(result["status"], "partial")
        by_id = {row["id"]: row for row in result["strategies"]}
        self.assertEqual(by_id["fleet-agent-cache"]["status"], "ran")
        self.assertEqual(by_id["fleet-agent-cache"]["removed_count"], 8)
        self.assertEqual(by_id["node-package-cache"]["status"], "failed")
        self.assertTrue(all(not f.exists() for f in uv_files + pip_files))
        self.assertTrue(all(f.exists() for f in npm_a + npm_b))

    def test_walk_files_caches_protected_per_directory(self):
        for i in range(10):
            self.make_file(f"root/.npm/_cacache/bucket/{i}.dat", b"x")
        calls = []
        real_protected = self.tool.protected

        def counted_protected(path):
            calls.append(path)
            return real_protected(path)

        with patch.object(self.tool, "protected", side_effect=counted_protected):
            candidates = self.tool.walk_files("node-package-cache")
        self.assertEqual(len(candidates), 10)
        bucket = self.tool.path("/root/.npm/_cacache/bucket")
        self.assertEqual(calls.count(bucket), 1)

    def lane_with_deps(self, slug, files=1, repo="App"):
        self.linked_lane(repo, slug)
        return [self.make_file(f"mnt/fleet-extra/apps/lanes/{repo}/{slug}/node_modules/f{i}.js", b"12") for i in range(files)]

    def fleet_extra_at(self, percent):
        self.tool.measure_fleet_extra = lambda: {"mount": "/mnt/fleet-extra", "free_bytes": int((100 - percent) * 1024**3),
                                                 "total_bytes": 100 * 1024**3, "used_percent": percent}

    def test_fleet_lane_deps_lane_over_its_cap_defers_only_itself(self):
        small = self.lane_with_deps("a-first")
        large = self.lane_with_deps("b-second", files=10)
        last = self.lane_with_deps("c-third")
        with patch.object(m, "LANE_DEPS_WALK_LIMIT", 6):
            scan = self.tool.execute("scan", ["fleet-lane-deps"], manual=True)
            run = self.tool.execute("run", ["fleet-lane-deps"], True)
        row = scan["strategies"][0]
        self.assertEqual((scan["status"], row["status"], row["candidate_count"]), ("partial", "partial", 2))
        self.assertTrue(row["inventory_complete"])
        self.assertEqual(row["lanes"], {"checked": 2, "deferred": 1})
        self.assertEqual(row["reclaimable_bytes"], 4)
        self.assertFalse(scan["reclaimable_complete"])
        self.assertIn("1 lanes were not fully checked", row["reason"])
        self.assertEqual((run["status"], run["strategies"][0]["removed_count"]), ("partial", 2))
        self.assertFalse(any(f.exists() for f in small + last))
        self.assertTrue(all(f.exists() for f in large))

    def test_fleet_lane_deps_total_over_one_lanes_cap_still_completes(self):
        # HH-295: the whole tree held more than the shared cap, so a volume at
        # 96% reported "no eligible candidates" while 17 GB was reclaimable.
        files = [f for i in range(8) for f in self.lane_with_deps(f"lane-{i}", files=3)]
        with patch.object(m, "LANE_DEPS_WALK_LIMIT", 6):
            result = self.tool.execute("run", ["fleet-lane-deps"], True)
        self.assertEqual((result["status"], result["strategies"][0]["removed_count"]), ("ran", 8))
        self.assertEqual(result["strategies"][0]["lanes"], {"checked": 8, "deferred": 0})
        self.assertFalse(any(f.exists() for f in files))

    def test_fleet_lane_deps_without_one_finished_lane_reports_no_inventory(self):
        files = self.lane_with_deps("only", files=10)
        deb = self.cache()
        with patch.object(m, "LANE_DEPS_WALK_LIMIT", 6):
            scan = self.tool.execute("scan", ["fleet-lane-deps", "package-cache"], manual=True)
            run = self.tool.execute("run", ["fleet-lane-deps"], True)
        row = {r["id"]: r for r in scan["strategies"]}["fleet-lane-deps"]
        self.assertEqual((row["status"], row["inventory_complete"], row["candidate_count"]), ("partial", False, 0))
        self.assertNotIn("reclaimable_bytes", row)
        self.assertFalse(scan["reclaimable_complete"])
        self.assertEqual((run["status"], run["strategies"][0]["removed_count"]), ("partial", 0))
        self.assertTrue(all(f.exists() for f in files + [deb]))

    def test_scheduled_pressure_covers_every_lane_and_rotates_the_start(self):
        slugs = [f"lane-{i}" for i in range(12)]
        for slug in slugs:
            self.lane_with_deps(slug)
        self.fleet_extra_at(82)
        first = []
        for slot in range(m.LANE_DEPS_SHARDS):
            self.now = 2000000000 // m.LANE_DEPS_SLOT * m.LANE_DEPS_SLOT + slot * m.LANE_DEPS_SLOT
            probe = self.tool.execute("scheduled", ["fleet-lane-deps"], dry_run=True)
            row = probe["strategies"][0]
            self.assertEqual((row["scope"]["kind"], row["candidate_count"]), ("fleet-rotation", len(slugs)))
            first.append(row["scope"]["index"])
        self.assertEqual(sorted(first), list(range(m.LANE_DEPS_SHARDS)))
        cycle, start = 7, 3
        root = self.tool.path(m.LANE_DEPS_ROOT)
        order = self.tool.lane_deps_lanes(root, root.stat().st_dev, set(), rotation=(cycle, start))
        shards = [(self.tool.lane_dep_shard(selector, cycle) - start) % m.LANE_DEPS_SHARDS for selector, _ in order]
        self.assertEqual((len(order), shards), (len(slugs), sorted(shards)))
        self.fleet_extra_at(40)  # root pressure alone keeps the daily group
        calm = self.tool.execute("scheduled", ["fleet-lane-deps"], dry_run=True)
        self.assertEqual(calm["strategies"][0]["scope"]["kind"], "utc-day-shard")

    def test_inventory_out_of_time_keeps_finished_lanes_and_defers_the_rest(self):
        lanes = {slug: self.lane_with_deps(slug) for slug in ("a", "b", "c")}
        ticks, seen = [0.0], set()
        self.tool.monotonic, self.tool.deadline = (lambda: ticks[0]), 90.0

        def slow_first_look(argv, **_):
            if "check-ignore" in argv and argv[4] not in seen:
                seen.add(argv[4])
                ticks[0] += 15
            return 0, ""

        self.tool.runner = slow_first_look
        result = self.tool.execute("run", ["fleet-lane-deps"], True)
        row = result["strategies"][0]
        self.assertEqual(row["lanes"], {"checked": 2, "deferred": 1})
        self.assertEqual((result["status"], row["removed_count"]), ("partial", 2))
        self.assertFalse(any(f.exists() for f in lanes["a"] + lanes["b"]))
        self.assertTrue(all(f.exists() for f in lanes["c"]))

    def test_no_tree_is_started_without_time_to_finish_it(self):
        small, large = self.lane_with_deps("a-small"), self.lane_with_deps("b-large", files=5)
        ticks = [0.0]
        self.tool.monotonic, self.tool.deadline = (lambda: ticks[0]), 90.0

        def finish_one(removed):
            ticks[0] = 75.0

        candidates = self.tool.lane_deps_candidates()
        self.assertEqual(self.tool.remove_lane_deps(candidates, progress=finish_one), 1)
        self.assertEqual(self.tool.lane_deps_unstarted, 1)
        self.assertFalse(any(f.exists() for f in large), "the largest tree goes first")
        self.assertTrue(all(f.exists() for f in small))

    def test_hard_linked_names_inside_one_tree_are_all_removed(self):
        lane = self.linked_lane("App", "esbuild")
        binary = self.make_file("mnt/fleet-extra/apps/lanes/App/esbuild/node_modules/@esbuild/linux-x64/bin/esbuild", b"12345")
        for other in ("esbuild/bin", "drizzle-kit/node_modules/esbuild/bin"):
            directory = lane / "node_modules" / other
            directory.mkdir(parents=True)
            os.link(binary, directory / "esbuild")
        result = self.tool.execute("run", ["fleet-lane-deps"], True)
        self.assertEqual((result["status"], result["strategies"][0]["removed_count"]), ("ran", 1))
        self.assertFalse((lane / "node_modules").exists())
        self.assertEqual(result["removed_file_bytes"], 5)

    def test_hard_linked_file_rewritten_after_our_first_unlink_survives(self):
        # Same size and restored mtime:  only the ctime our own unlink left tells
        # the rewrite apart from the unlink itself.
        lane = self.linked_lane("App", "rewritten")
        names = [lane / "node_modules" / d / "tool" for d in ("a", "b", "c")]
        self.make_file("mnt/fleet-extra/apps/lanes/App/rewritten/node_modules/a/tool", b"12345")
        for name in names[1:]:
            name.parent.mkdir()
            os.link(names[0], name)
        real_open, real_unlink, seen = os.open, os.unlink, []

        def unlink(*args, **kwargs):
            real_unlink(*args, **kwargs)
            seen.append("unlink")

        def rewrite_before_the_next_name(path, *args, **kwargs):
            if seen == ["unlink"]:
                seen.append("rewrite")
                old = names[0].stat()
                names[0].write_bytes(b"54321")
                os.utime(names[0], ns=(old.st_atime_ns, old.st_mtime_ns))
                while names[0].stat().st_ctime_ns == old.st_ctime_ns:
                    os.utime(names[0], ns=(old.st_atime_ns, old.st_mtime_ns))
            return real_open(path, *args, **kwargs)

        with patch.object(m.os, "unlink", side_effect=unlink), \
                patch.object(m.os, "open", side_effect=rewrite_before_the_next_name):
            result = self.tool.execute("run", ["fleet-lane-deps"], True)
        self.assertEqual(result["strategies"][0]["status"], "partial")
        self.assertEqual([n.read_bytes() for n in names[:2]], [b"54321", b"54321"])
        self.assertFalse(names[2].exists())
        self.assertEqual(result["removed_file_bytes"], 0)

    def test_file_changed_after_the_recheck_still_survives(self):
        kept = self.lane_with_deps("changed", files=2)
        real_open = os.open

        def rewrite_before_unlink(path, *args, **kwargs):
            if str(path).endswith("node_modules") and kept[0].read_bytes() == b"12":
                kept[0].write_bytes(b"34")
                os.utime(kept[0], ns=(0, kept[0].stat().st_mtime_ns))
            return real_open(path, *args, **kwargs)

        with patch.object(m.os, "open", side_effect=rewrite_before_unlink):
            result = self.tool.execute("run", ["fleet-lane-deps"], True)
        self.assertEqual(result["strategies"][0]["status"], "partial")
        self.assertEqual(kept[0].read_bytes(), b"34")
        self.assertFalse(kept[1].exists())

    def test_dependency_age_floor_is_a_day_only_when_fleet_extra_is_at_85_percent(self):
        files = self.lane_with_deps("two-days-old")
        self.now = time.time() + 2 * 86400
        for percent, hours, count in ((84.9, 72, 0), (85.0, 24, 1)):
            self.fleet_extra_at(percent)
            row = self.tool.execute("scan", ["fleet-lane-deps"], manual=True)["strategies"][0]
            self.assertEqual((row["age_floor_hours"], row["candidate_count"]), (hours, count))
        self.assertEqual(self.tool.execute("run", ["fleet-lane-deps"], True)["strategies"][0]["removed_count"], 1)
        self.assertFalse(files[0].exists())
        young = self.lane_with_deps("hours-old")
        self.now = time.time() + 23 * 3600
        self.assertEqual(self.tool.execute("run", ["fleet-lane-deps"], True)["candidate_count"], 0)
        self.assertTrue(young[0].exists())

    def test_lane_in_use_keeps_its_old_dependency_folders(self):
        files = self.lane_with_deps("busy")
        lane = self.tool.path("/mnt/fleet-extra/apps/lanes/App/busy")
        head = self.tool.path("/mnt/fleet-extra/Code/App/.git/worktrees/busy/HEAD")
        source = lane / "src/app.ts"
        source.parent.mkdir()
        for path in (head, source):
            path.write_text("x")
        self.now = time.time() + 30 * 86400
        eligible = lambda: self.tool.execute("scan", ["fleet-lane-deps"], manual=True)["candidate_count"]
        self.assertEqual(eligible(), 1)
        an_hour_ago = self.now - 3600
        os.utime(head, (an_hour_ago, an_hour_ago))
        self.assertEqual(eligible(), 0, "HEAD moved an hour ago")
        os.utime(head, (0, 0))
        reflog = head.parent / "logs/HEAD"
        reflog.parent.mkdir()
        entry = "0" * 40 + " " + "1" * 40 + " Jo <jo@example.invalid> %d -0600\tcommit: x\n"
        reflog.write_text(entry % (self.now - 9 * 86400))
        os.utime(reflog, (an_hour_ago, an_hour_ago))
        self.assertEqual(eligible(), 1, "Git rewriting an old reflog is not work in the lane")
        reflog.write_text(entry % (self.now - 9 * 86400) + entry % an_hour_ago)
        self.assertEqual(eligible(), 0, "a commit an hour ago")
        reflog.write_text("not a reflog\n")
        self.assertEqual(eligible(), 0, "an unreadable reflog counts as in use")
        reflog.write_text("")
        self.assertEqual(eligible(), 1, "every entry expired")
        answers = {"status": (0, " M src/app.ts\0")}
        self.tool.runner = lambda argv, **_: answers["status"] if "status" in argv else (0, "")
        self.assertEqual(eligible(), 1, "an old edit does not hold the folder")
        os.utime(source, (an_hour_ago, an_hour_ago))
        self.assertEqual(eligible(), 0, "an uncommitted file changed an hour ago")
        answers["status"] = (128, "")
        self.assertEqual(eligible(), 0, "an unreadable lane counts as in use")
        answers["status"] = (0, "")
        self.assertEqual(eligible(), 1)
        self.tool.process_cwds = {str(lane) + "-other", str(lane.parent)}
        self.assertEqual(eligible(), 1, "a process beside the lane does not hold it")
        self.tool.process_cwds = {str(source.parent)}
        self.assertEqual(eligible(), 0, "a process deeper in the lane holds all of it")
        self.assertTrue(files[0].exists())

    def test_uncommitted_edits_keep_the_three_day_floor_under_pressure(self):
        files = self.lane_with_deps("paused")
        self.fleet_extra_at(96)
        answers = {"status": " M src/app.ts\0"}
        self.tool.runner = lambda argv, **_: (0, answers["status"] if "status" in argv else "")
        eligible = lambda: self.tool.execute("scan", ["fleet-lane-deps"], manual=True)["candidate_count"]
        self.now = time.time() + 2 * 86400
        self.assertEqual(eligible(), 0)
        answers["status"] = "?? notes.txt\0"
        self.assertEqual(eligible(), 1, "an old untracked file is not an edit")
        self.assertTrue(files[0].exists())
        answers["status"] = " M src/app.ts\0"
        self.now = time.time() + 4 * 86400
        self.assertEqual(eligible(), 1, "past three days an old edit does not hold the folder")
        self.assertEqual(self.tool.execute("run", ["fleet-lane-deps"], True)["strategies"][0]["removed_count"], 1)
        self.assertFalse(files[0].exists())

    def test_edited_lane_loses_only_the_folders_past_three_days(self):
        old = self.lane_with_deps("mixed")[0]
        young = self.make_file("mnt/fleet-extra/apps/lanes/App/mixed/dist/out.js")
        self.fleet_extra_at(96)
        self.tool.runner = lambda argv, **_: (0, " M src/app.ts\0" if "status" in argv else "")
        real, two_days = self.tool.lane_dep_tree_idle_bytes, 2 * 86400

        def measured(directory, age, *args, **kwargs):
            if str(directory).endswith("dist") and age > two_days:
                return None
            return real(directory, age, *args, **kwargs)

        self.now = time.time() + 4 * 86400
        with patch.object(self.tool, "lane_dep_tree_idle_bytes", side_effect=measured):
            result = self.tool.execute("run", ["fleet-lane-deps"], True)
        self.assertEqual(result["strategies"][0]["removed_count"], 1)
        self.assertEqual((old.exists(), young.exists()), (False, True))

    def test_a_lane_is_judged_once_and_its_folders_are_walked_once(self):
        self.lane_with_deps("edited", files=4)
        self.tool.runner = lambda argv, **_: (0, " M src/app.ts\0" if "status" in argv else "")
        self.now = time.time() + 4 * 86400
        with patch.object(self.tool, "lane_idle_floor", wraps=self.tool.lane_idle_floor) as judged, \
                patch.object(self.tool, "lane_dep_tree_idle_bytes", wraps=self.tool.lane_dep_tree_idle_bytes) as walked, \
                patch.object(m, "LANE_DEPS_WALK_LIMIT", 6):
            self.assertEqual(len(self.tool.lane_deps_candidates(age=m.LANE_DEPS_PRESSURE_AGE)), 1)
            self.assertEqual((judged.call_count, walked.call_count), (1, 1))
            self.tool.process_in_lane = lambda _lane: True
            self.assertEqual(self.tool.lane_deps_candidates(age=m.LANE_DEPS_PRESSURE_AGE), [])
            self.assertEqual((judged.call_count, walked.call_count), (2, 1), "a lane in use is not walked")

    def test_folder_kept_by_a_check_after_the_inventory_is_said_in_the_row(self):
        kept, gone = self.lane_with_deps("edited"), self.lane_with_deps("idle")
        self.fleet_extra_at(96)
        self.now = time.time() + 2 * 86400
        asked = []

        def edited_after_the_inventory(argv, **_):
            if "status" in argv and any("edited" in str(part) for part in argv):
                asked.append(argv)
                return 0, " M src/app.ts\0" if len(asked) > 1 else ""
            return 0, ""

        self.tool.runner = edited_after_the_inventory
        row = self.tool.execute("run", ["fleet-lane-deps"], True)["strategies"][0]
        self.assertEqual((row["status"], row["candidate_count"], row["removed_count"]), ("ran", 2, 1))
        self.assertIn("kept 1 of 2 folders that changed or came back into use", row["reason"])
        self.assertEqual((kept[0].exists(), gone[0].exists()), (True, False))

    def test_edit_made_after_the_scan_restores_the_three_day_floor(self):
        files = self.lane_with_deps("edited-later")
        self.now = time.time() + 2 * 86400
        status = []
        self.tool.runner = lambda argv, **_: (0, "".join(status) if "status" in argv else "")
        candidates = self.tool.lane_deps_candidates(age=m.LANE_DEPS_PRESSURE_AGE)
        self.assertEqual(len(candidates), 1)
        real_scandir = os.scandir

        def edit_during_walk(path, *args):
            if str(path).endswith("node_modules"):
                status.append(" M src/app.ts\0")
            return real_scandir(path, *args)

        with patch.object(m.os, "scandir", side_effect=edit_during_walk):
            self.assertEqual(self.tool.remove_lane_deps(candidates, age=m.LANE_DEPS_PRESSURE_AGE), 0)
        self.assertTrue(status, "the edit landed during the walk")
        self.assertEqual(self.tool.remove_lane_deps(candidates, age=m.LANE_DEPS_PRESSURE_AGE), 0)
        self.assertTrue(files[0].exists())

    def test_tree_too_large_for_the_time_left_waits_whole(self):
        large, small = self.lane_with_deps("large", files=40), self.lane_with_deps("small", files=2)
        candidates = self.tool.lane_deps_candidates()
        self.tool.monotonic = lambda: 0.0
        self.tool.deadline = 30.0
        with patch.object(m, "LANE_DEPS_TREE_RATE", 1):
            self.assertEqual(self.tool.remove_lane_deps(candidates), 1)
        self.assertEqual(self.tool.lane_deps_unstarted, 1)
        self.assertTrue(all(f.exists() for f in large))
        self.assertFalse(any(f.exists() for f in small))
        self.assertEqual(self.tool.remove_lane_deps(candidates), 1, "a run with room finishes it")
        self.assertFalse(any(f.exists() for f in large))

    def test_lane_status_is_read_once_before_its_walks_and_again_before_each_removal(self):
        self.lane_with_deps("several")
        for name in ("dist", "build"):
            self.make_file(f"mnt/fleet-extra/apps/lanes/App/several/{name}/out.js")
        candidates = self.tool.lane_deps_candidates()
        self.assertEqual(len(candidates), 3)
        with patch.object(self.tool, "lane_idle_floor", wraps=self.tool.lane_idle_floor) as judged:
            self.assertEqual(self.tool.remove_lane_deps(candidates), 3)
        self.assertEqual(judged.call_count, 4)

    def test_process_that_enters_a_lane_during_the_run_stops_its_removal(self):
        first, second = self.lane_with_deps("a", files=5), self.lane_with_deps("b")
        inside = str(self.tool.path("/mnt/fleet-extra/apps/lanes/App/b"))
        candidates = self.tool.lane_deps_candidates()
        self.assertEqual(len(candidates), 2)

        def seat_returns(_count):
            self.tool.process_cwds = {inside}

        self.assertEqual(self.tool.remove_lane_deps(candidates, progress=seat_returns), 1)
        self.assertFalse(any(f.exists() for f in first))
        self.assertTrue(second[0].exists())

    def test_lane_taken_up_during_the_walk_of_its_own_tree_loses_nothing(self):
        real_scandir = os.scandir
        for how in ("cwd", "open file", "edit"):
            with self.subTest(how):
                slug = how.replace(" ", "-")
                files = self.lane_with_deps(slug, files=3)
                lane = self.tool.path(f"/mnt/fleet-extra/apps/lanes/App/{slug}")
                cwds, held, status = set(), set(), []

                def inventory():
                    self.tool.process_cwds = set(cwds)
                    return set(held)

                def seat_returns(path, *args):
                    if str(path) == str(lane / "node_modules"):
                        if how == "cwd":
                            cwds.add(str(lane / "src"))
                        elif how == "open file":
                            held.add((files[0].stat().st_dev, files[0].stat().st_ino))
                        else:
                            (lane / "new.ts").write_bytes(b"1")
                            os.utime(lane / "new.ts", (self.now, self.now))
                            status.append("?? new.ts\0")
                    return real_scandir(path, *args)

                self.tool.active_files = inventory
                self.tool.runner = lambda argv, **_: (0, "".join(status) if "status" in argv else "")
                candidates = self.tool.lane_deps_candidates(lane_scope=f"App/{slug}")
                self.assertEqual(len(candidates), 1)
                cwds.clear(), held.clear(), status.clear()
                with patch.object(m.os, "scandir", side_effect=seat_returns):
                    self.assertEqual(self.tool.remove_lane_deps(candidates), 0)
                self.assertTrue(cwds or held or status, "the seat came back during the walk")
                self.assertTrue(all(f.exists() for f in files))

    def test_process_inventory_records_working_directories(self):
        lane = self.linked_lane("App", "live")
        process = self.tool.path("/proc/4242")
        (process / "fd").mkdir(parents=True)
        os.symlink(lane, process / "cwd")
        found = self.tool.open_files()
        self.assertEqual(self.tool.process_cwds, {str(lane)})
        self.assertIn((lane.stat().st_dev, lane.stat().st_ino), found)

    def test_mac_reader_accepts_a_run_with_lanes_left_over(self):
        self.lane_with_deps("a-first")
        self.lane_with_deps("b-second", files=10)
        self.fleet_extra_at(96)
        with patch.object(m, "LANE_DEPS_WALK_LIMIT", 6):
            result = parse_server_maintenance_result(json.dumps(self.tool.execute("scheduled", ["fleet-lane-deps"])))
        row = result["strategies"][0]
        self.assertEqual((result["status"], row["removed_count"], row["lanes"]["deferred"]), ("partial", 1, 1))
        # ServerMaintenanceControl.swift: an incomplete row may carry no counts.
        self.assertTrue(row["inventory_complete"])

    def retire_git(self, root, *args):
        return subprocess.run(["/usr/bin/git", "-C", str(root), "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                               *args], check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
                              env={"HOME": str(self.root), "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1"}).stdout.strip()

    def retire_fixture(self, slug="done", repo="App"):
        """A real linked worktree that passes every rule once the clock is 30 days on."""
        store = self.tool.path(f"/mnt/fleet-extra/Code/{repo}")
        if not store.exists():
            store.mkdir(parents=True)
            self.retire_git(store, "init", "-b", "main")
            (store / ".gitignore").write_text("node_modules/\n*.pyc\n.env\n*.sqlite\ntarget/\n")
            (store / "a.txt").write_text("tracked")
            self.retire_git(store, "add", ".")
            self.retire_git(store, "commit", "-m", "fixture")
            self.retire_git(store, "remote", "add", "origin", f"https://github.com/example/{repo}.git")
        lane = self.tool.path(f"/mnt/fleet-extra/apps/lanes/{repo}/{slug}")
        lane.parent.mkdir(parents=True, exist_ok=True)
        self.retire_git(store, "worktree", "add", "-b", f"claude/{slug}", str(lane))
        (lane / "b.txt").write_text("work")
        self.retire_git(lane, "add", ".")
        self.retire_git(lane, "commit", "-m", "work")
        self.retire_git(store, "update-ref", f"refs/remotes/origin/claude/{slug}", f"refs/heads/claude/{slug}")
        (lane / "node_modules/x").mkdir(parents=True)
        (lane / "node_modules/x/i.js").write_bytes(b"12345")
        (lane / "m.pyc").write_bytes(b"1")
        (self.root / "proc").mkdir(exist_ok=True)
        self.tool.runner = lambda argv, **k: (self.commands.append(argv), self.tool.command(
            argv, identity=(None, None, None), timeout=k.get("timeout", 20)))[1]
        self.now = time.time() + 30 * 86400
        return store, lane

    def retire(self, mode="scan", **options):
        options.setdefault("manual", mode != "scheduled")
        result = self.tool.execute(mode, ["fleet-lane-retire"], mode == "run", **options)
        return result, result["strategies"][0]

    def fake_process(self, pid=4242, cmdline=b"node\0", maps=b"", mountinfo=b""):
        base = self.root / "proc" / str(pid)
        (base / "fd").mkdir(parents=True, exist_ok=True)
        (base / "ns").mkdir(exist_ok=True)
        for name, data in (("cmdline", cmdline), ("maps", maps), ("mountinfo", mountinfo)):
            (base / name).write_bytes(data)
        if not (base / "ns/mnt").is_symlink():
            (base / "ns/mnt").symlink_to("mnt:[1]")
        return base

    def test_retire_removes_a_finished_lane_keeps_its_branch_and_audits_first(self):
        store, lane = self.retire_fixture()
        head = self.retire_git(lane, "rev-parse", "HEAD")
        records = []
        def audit(record):
            records.append(record)
            if record["event"] == "lane-retire":
                self.assertTrue(lane.exists(), "the record comes before the removal")
        self.tool.audit = audit
        result, row = self.retire("run")
        self.assertEqual((result["status"], row["status"], row["candidate_count"], row["removed_count"]), ("ran", "ran", 1, 1), row)
        self.assertFalse(lane.exists())
        self.assertGreaterEqual(result["removed_file_bytes"], 5)
        self.assertTrue(result["lock"]["released"])
        record = next(r for r in records if r["event"] == "lane-retire")
        self.assertEqual((record["path"], record["branch"], record["head"], record["git_common_dir"], record["idle_days"]),
                         (str(lane), "claude/done", head, str(store / ".git"), 30))
        self.assertEqual(self.retire_git(store, "rev-parse", "claude/done"), head)
        removal = [c for c in self.commands if "remove" in c]
        self.assertEqual(len(removal), 1)
        self.assertFalse({"--force", "-f"}.intersection(removal[0]))
        # The integration repository may belong to root while Git runs as the lane's owner.
        self.assertTrue({f"safe.directory={store}", f"safe.directory={store / '.git'}"}.issubset(removal[0]))
        self.assertFalse(any({"prune", "gc", "branch"}.intersection(c) for c in self.commands))
        self.assertNotIn(str(lane), json.dumps(result))
        # The audit record alone is enough to bring it back.
        self.retire_git(store, "--git-dir", record["git_common_dir"], "worktree", "add", record["path"], record["branch"])
        self.assertEqual((lane / "b.txt").read_text(), "work")

    def test_retire_reads_only_in_scan_plan_and_dry_run(self):
        _store, lane = self.retire_fixture()
        self.tool.audit = lambda _: self.fail("a read-only mode wrote an audit")
        for mode, dry in (("scan", False), ("plan", False), ("run", True), ("scheduled", True)):
            result, row = self.retire(mode, dry_run=dry)
            self.assertEqual((result["status"], row["candidate_count"], row["removed_count"]), ("planned", 1, 0))
        self.assertGreaterEqual(row["reclaimable_bytes"], 5)
        self.assertTrue(lane.exists())
        self.assertFalse(any("remove" in c for c in self.commands))
        self.assertEqual(list((self.root / "run").iterdir()), [])

    def test_retire_without_an_audit_record_removes_nothing(self):
        _store, lane = self.retire_fixture()
        def audit(record):
            if record["event"] == "lane-retire":
                raise OSError("disk full")
        self.tool.audit = audit
        result, row = self.retire("run")
        self.assertEqual((result["status"], row["removed_count"]), ("failed", 0))
        self.assertTrue(lane.exists())
        self.assertTrue(result["lock"]["released"])

    def test_retire_holds_a_lane_whose_refs_cannot_be_listed(self):
        _store, lane = self.retire_fixture()
        walk = os.walk
        def denied(top, *args, **kwargs):
            if str(top).endswith("/refs") and kwargs.get("onerror"):
                kwargs["onerror"](PermissionError(13, "denied", str(top)))
            return walk(top, *args, **kwargs)
        with patch.object(m.os, "walk", denied):
            row = self.retire()[1]
        self.assertEqual((row["candidate_count"], row["held"]), (0, {"unreadable": 1}))
        self.assertTrue(lane.exists())

    def test_retire_holds_a_lane_for_each_rule(self):
        store, lane = self.retire_fixture()
        admin = store / ".git/worktrees/done"
        git = self.retire_git
        write = lambda path, text="x": (path.parent.mkdir(parents=True, exist_ok=True), path.write_text(text))
        def fresh(path):
            os.utime(path, (self.now - 6 * 86400,) * 2)
        def cargo():
            write(lane / "target/out")
        def link(top):
            write(self.tool.path(top) / "keep")
            (self.tool.path(top) / "dep").symlink_to(lane / "node_modules/x")
        unlink = lambda top: (self.tool.path(top) / "dep").unlink()
        process = lambda **k: self.fake_process(**k)
        no_process = lambda: shutil.rmtree(self.root / "proc/4242")
        inode = (lane / "node_modules/x/i.js").stat()
        mapping = "7f-80 r--p 0 %x:%x %d    /elsewhere/i.js\n" % (os.major(inode.st_dev), os.minor(inode.st_dev), inode.st_ino)
        kept_log = (admin / "logs/HEAD").read_bytes()
        reset = lambda: git(lane, "reset", "--hard", "refs/remotes/origin/claude/done")
        # A case that commits also puts the HEAD log back, or the commit it named stays behind.
        restore = lambda: (reset(), (admin / "logs/HEAD").write_bytes(kept_log))
        cases = [
            ("recently-active", lambda: fresh(lane / "node_modules/x/i.js"), lambda: os.utime(lane / "node_modules/x/i.js")),
            ("recently-active", lambda: fresh(admin / "HEAD"), lambda: os.utime(admin / "HEAD")),
            ("keep-marker", lambda: write(lane / ".Janitor-Keep"), (lane / ".Janitor-Keep").unlink),
            ("keep-marker", lambda: write(lane.parent / ".janitor-keep"), (lane.parent / ".janitor-keep").unlink),
            ("keep-marker", lambda: write(lane / "node_modules/.janitor-keep"), (lane / "node_modules/.janitor-keep").unlink),
            ("locked", lambda: git(store, "worktree", "lock", str(lane)), lambda: git(store, "worktree", "unlock", str(lane))),
            ("uncommitted", lambda: write(lane / "new.txt"), (lane / "new.txt").unlink),
            ("uncommitted", lambda: write(lane / "b.txt", "edited"), restore),
            ("uncommitted", (lane / "b.txt").unlink, restore),
            ("hidden-index-entry", lambda: git(lane, "update-index", "--assume-unchanged", "b.txt"),
             lambda: git(lane, "update-index", "--no-assume-unchanged", "b.txt")),
            ("hidden-index-entry", lambda: git(lane, "update-index", "--skip-worktree", "b.txt"),
             lambda: git(lane, "update-index", "--no-skip-worktree", "b.txt")),
            ("operation-in-progress", lambda: write(admin / "MERGE_HEAD"), (admin / "MERGE_HEAD").unlink),
            ("operation-in-progress", (admin / "rebase-merge").mkdir, (admin / "rebase-merge").rmdir),
            ("operation-in-progress", lambda: write(admin / "BISECT_LOG"), (admin / "BISECT_LOG").unlink),
            ("operation-in-progress", lambda: write(admin / "index.lock"), (admin / "index.lock").unlink),
            ("private-refs", lambda: write(admin / "refs/worktree/w"), (admin / "refs/worktree/w").unlink),
            ("nested-repository", lambda: write(lane / "node_modules/x/.git"), (lane / "node_modules/x/.git").unlink),
            ("submodule", lambda: write(lane / ".gitmodules"), (lane / ".gitmodules").unlink),
            ("ignored-files", lambda: write(lane / ".env"), (lane / ".env").unlink),
            ("ignored-files", lambda: write(lane / "data/app.sqlite"),
             lambda: ((lane / "data/app.sqlite").unlink(), (lane / "data").rmdir())),
            ("ignored-files", cargo, lambda: ((lane / "target/out").unlink(), (lane / "target").rmdir())),
            ("ignored-files", lambda: (write(lane / "build/icon.svg"), git(lane, "add", "."), git(lane, "commit", "-m", "icon"),
                                       git(store, "update-ref", "refs/remotes/origin/more", git(lane, "rev-parse", "HEAD")),
                                       write(lane / "build/.env")),
             lambda: ((lane / "build/.env").unlink(), restore())),
            ("unusual-entry", lambda: os.mkfifo(lane / "node_modules/pipe"), (lane / "node_modules/pipe").unlink),
            ("not-removable", lambda: (lane / "node_modules/x").chmod(0o555), lambda: (lane / "node_modules/x").chmod(0o755)),
            ("unpushed", lambda: git(lane, "commit", "--allow-empty", "-m", "local"), restore),
            ("no-local-branch", lambda: (git(lane, "checkout", "--detach"), git(lane, "commit", "--allow-empty", "-m", "loose"),
                                         git(store, "update-ref", "refs/remotes/origin/loose", git(lane, "rev-parse", "HEAD"))),
             lambda: (git(lane, "checkout", "claude/done"), (admin / "logs/HEAD").write_bytes(kept_log))),
            ("not-on-github", lambda: git(store, "remote", "set-url", "origin", "https://github.com.example.net/a/b"),
             lambda: git(store, "remote", "set-url", "origin", "git@github.com:a/b.git")),
            ("not-on-github", lambda: git(store, "remote", "set-url", "--push", "origin", "/srv/mirror.git"),
             lambda: git(store, "config", "--unset-all", "remote.origin.pushurl")),
            ("in-use", lambda: process(cmdline=b"node\0/home/jay/apps/lanes/App/done/server.js\0"), no_process),
            ("in-use", lambda: process(maps=mapping.encode()), no_process),
            ("in-use", lambda: process(mountinfo=b"1 2 8:1 /apps/lanes/App/done /app rw\n"), no_process),
            ("referenced", lambda: write(self.root / "etc/systemd/system/x.service", "WorkingDirectory=/home/jay/apps/lanes/App/done\n"),
             (self.root / "etc/systemd/system/x.service").unlink),
            ("referenced", lambda: ((self.root / "usr/local/bin").mkdir(parents=True),
                                    (self.root / "usr/local/bin/tool").symlink_to(lane / "gone.sh")),
             (self.root / "usr/local/bin/tool").unlink),
            ("references-unknown", lambda: write(self.root / "etc/cron.d/big", "#" * (m.LANE_RETIRE_REFERENCE_BYTES + 9)),
             (self.root / "etc/cron.d/big").unlink),
            ("referenced", lambda: link("/mnt/fleet-extra/apps/lanes/Other/lane/node_modules/@s"),
             lambda: unlink("/mnt/fleet-extra/apps/lanes/Other/lane/node_modules/@s")),
            ("invalid-registration", lambda: write(admin / "gitdir", "/elsewhere/.git\n"), lambda: write(admin / "gitdir", f"{lane}/.git\n")),
            # An amended or reset-away commit that only this worktree's HEAD log still names.
            ("reflog-only-work", lambda: (git(lane, "commit", "--allow-empty", "-m", "gone"), reset()),
             lambda: (admin / "logs/HEAD").write_bytes(kept_log)),
            ("unreadable", lambda: (admin / "logs/HEAD").write_bytes(b"not a log\n"),
             lambda: (admin / "logs/HEAD").write_bytes(kept_log)),
        ]
        kept_log = (admin / "logs/HEAD").read_bytes()
        self.assertEqual(self.retire()[1]["candidate_count"], 1)
        (admin / "logs/HEAD").write_bytes(b"")  # Every entry expired:  nothing is named, so nothing holds.
        self.assertEqual(self.retire()[1]["candidate_count"], 1)
        (admin / "logs/HEAD").write_bytes(kept_log)
        for number, (reason, change, undo) in enumerate(cases):
            with self.subTest(reason=reason, case=number):
                change()
                row = self.retire()[1]
                self.assertEqual((row["candidate_count"], row["held"]), (0, {reason: 1}))
                undo()
                self.assertEqual(self.retire()[1]["candidate_count"], 1, "the fixture is whole again")
        self.tool.process_cwds = {str(lane / "node_modules")}
        self.assertEqual(self.retire()[1]["held"], {"in-use": 1})
        self.tool.process_cwds = set()
        self.tool.active_files = lambda: {(inode.st_dev, inode.st_ino)}
        self.assertEqual(self.retire()[1]["held"], {"in-use": 1})
        self.tool.active_files = lambda: set()
        with patch.object(m, "LANE_RETIRE_WALK_LIMIT", 3):
            self.assertEqual(self.retire()[1]["held"], {"too-large": 1})
        with patch.object(m, "LANE_RETIRE_LINK_LIMIT", 1):
            self.assertEqual(self.retire()[1]["held"], {"references-unknown": 1})
        real = self.tool.runner
        for verb in ("status", "ls-files", "rev-list", "for-each-ref", "symbolic-ref"):
            for answer in ((129, ""), m.StopWork("subprocess output limit")):
                def broken(argv, **k):
                    if verb in argv:
                        if isinstance(answer, Exception):
                            raise answer
                        return answer
                    return real(argv, **k)
                self.tool.runner = broken
                row = self.retire()[1]
                self.assertEqual((row["candidate_count"], sum(row["held"].values())), (0, 1), (verb, answer))
        self.assertTrue(lane.exists())

    def test_retire_a_neighbours_name_is_not_a_reference(self):
        self.retire_fixture()
        self.fake_process(cmdline=b"vim\0/mnt/fleet-extra/apps/lanes/App/done-2/x\0/lanes/MyApp/done\0")
        self.assertEqual(self.retire()[1]["candidate_count"], 1)

    def test_retire_allows_a_cargo_target_beside_its_manifest(self):
        _store, lane = self.retire_fixture()
        (lane / "target").mkdir()
        self.assertFalse(self.tool.lane_retire_regenerable(lane, "target/"))
        (lane / "Cargo.toml").write_text("[package]\n")
        self.assertTrue(self.tool.lane_retire_regenerable(lane, "target/"))
        (lane / "build").write_text("a file, not the folder")
        self.assertFalse(self.tool.lane_retire_regenerable(lane, "build"))

    def test_retire_judges_again_right_before_the_removal(self):
        _store, lane = self.retire_fixture()
        inventory = self.tool.lane_retire_candidates
        def edited_after(*args):
            found = inventory(*args)
            (lane / "new.txt").write_text("a seat came back")
            return found
        self.tool.lane_retire_candidates = edited_after
        result, row = self.retire("run")
        self.assertEqual((row["candidate_count"], row["removed_count"], row["status"]), (1, 0, "skipped"))
        self.assertIn("kept 1 of 1", row["reason"])
        self.assertTrue((lane / "new.txt").exists())
        self.assertTrue(result["lock"]["released"])

    def test_retire_reads_the_processes_last(self):
        _store, lane = self.retire_fixture()
        facts = self.tool.lane_retire_git_facts
        calls = []
        def seat_returns(*args):
            calls.append(1)
            found = facts(*args)
            if len(calls) == 2:
                self.fake_process(cmdline=str(lane).encode())
            return found
        self.tool.lane_retire_git_facts = seat_returns
        self.assertEqual(self.retire("run")[1]["removed_count"], 0)
        self.assertTrue(lane.exists())

    def test_retire_git_refusal_leaves_no_lock_but_a_broken_removal_keeps_it(self):
        _store, lane = self.retire_fixture()
        real = self.tool.runner
        for code, released in ((128, True), (1, False), (-9, False)):
            with self.subTest(code=code):
                self.tool.runner = lambda argv, **k: (code, "") if "remove" in argv else real(argv, **k)
                result, row = self.retire("run")
                self.assertEqual((row["removed_count"], result["lock"]["released"]), (0, released))
                self.assertEqual((self.tool.lock / "dispatch.json").exists(), not released)
                self.assertTrue(lane.exists())
                if not released:
                    shutil.rmtree(self.tool.lock)

    def test_retire_real_git_refuses_a_file_that_arrives_after_every_check(self):
        _store, lane = self.retire_fixture()
        real, codes = self.tool.runner, []
        def late(argv, **k):
            if "remove" in argv:
                (lane / "late.txt").write_text("a seat came back")
            answer = real(argv, **k)
            if "remove" in argv:
                codes.append(answer[0])
            return answer
        self.tool.runner = late
        result, row = self.retire("run")
        self.assertEqual((codes, row["removed_count"], result["lock"]["released"]), ([128], 0, True))
        self.assertEqual({p.name for p in lane.iterdir()}, {".git", ".gitignore", "a.txt", "b.txt", "late.txt", "m.pyc", "node_modules"})
        self.assertFalse(self.tool.lock.exists())

    def test_retire_out_of_its_share_leaves_the_rest_of_the_run_its_turn(self):
        _store, lane = self.retire_fixture()
        package = self.cache()
        for slow in ("lane_retire_processes", "lane_retire_references", "lane_retire_links"):
            with self.subTest(slow=slow):
                clock = [0.0]
                self.tool.monotonic = lambda: clock[0]
                self.tool.deadline = 90
                read = getattr(m.Maintenance, slow)
                def late(tool=self.tool, read=read):
                    clock[0] += m.LANE_RETIRE_SHARE
                    tool.lane_retire_tick()
                    return read(tool)
                with patch.object(self.tool, slow, late):
                    result = self.tool.execute("scan", ["fleet-lane-retire", "package-cache"], manual=True)
                retire, later = result["strategies"]
                self.assertEqual((retire["status"], retire["candidate_count"], retire["inventory_complete"]), ("partial", 0, False))
                self.assertEqual((later["status"], later["candidate_count"]), ("planned", 1))
        self.assertTrue(package.exists() and lane.exists())

    def cleaned_fixture(self):
        """A lane whose committed build and cache files were deleted by a cleaner."""
        store, lane = self.retire_fixture()
        for name in ("build/icon.svg", "build/set/[a].png", "scripts/__pycache__/t.pyc", "src/keep.txt"):
            (lane / name).parent.mkdir(parents=True, exist_ok=True)
            (lane / name).write_text(name)
        self.retire_git(lane, "add", "--force", "build", "scripts", "src")
        self.retire_git(lane, "commit", "-m", "tracked output")
        self.retire_git(store, "update-ref", "refs/remotes/origin/claude/done", "refs/heads/claude/done")
        shutil.rmtree(lane / "build")
        (lane / "scripts/__pycache__/t.pyc").unlink()
        return store, lane

    def test_retire_restores_what_a_cleaner_deleted_then_removes_the_lane(self):
        store, lane = self.cleaned_fixture()
        hook = store / ".git/hooks/post-checkout"
        hook.parent.mkdir(exist_ok=True)
        hook.write_text(f"#!/bin/sh\ntouch {self.root}/hook-ran\n")
        hook.chmod(0o755)
        self.assertEqual(self.retire()[1]["candidate_count"], 1)
        self.assertFalse((lane / "build").exists(), "a scan restores nothing")
        records = []
        def audit(record):
            records.append(record)
            if record["event"] == "lane-retire":
                self.assertFalse((lane / "build").exists(), "the record comes before the restore")
        self.tool.audit = audit
        result, row = self.retire("run")
        self.assertEqual((row["status"], row["removed_count"], result["lock"]["released"]), ("ran", 1, True), row)
        self.assertFalse(lane.exists())
        self.assertEqual(next(r for r in records if r["event"] == "lane-retire")["restored_files"], 3)
        restore = next(c for c in self.commands if "restore" in c)
        self.assertEqual(set(restore[restore.index("--") + 1:]), {"build/icon.svg", "build/set/[a].png", "scripts/__pycache__/t.pyc"})
        self.assertFalse((self.root / "hook-ran").exists())
        self.assertEqual(self.retire_git(store, "show", "claude/done:build/icon.svg"), "build/icon.svg")

    def test_retire_restores_nothing_when_any_other_change_is_present(self):
        _store, lane = self.cleaned_fixture()
        git = self.retire_git
        changes = {
            "modified": (lambda: (lane / "b.txt").write_text("edited"), lambda: git(lane, "checkout", "b.txt")),
            "staged": (lambda: ((lane / "b.txt").write_text("edited"), git(lane, "add", "b.txt")),
                       lambda: git(lane, "checkout", "HEAD", "b.txt")),
            "staged deletion": (lambda: git(lane, "rm", "--cached", "build/icon.svg"), lambda: git(lane, "reset", "-q", "HEAD", "build/icon.svg")),
            "untracked": (lambda: (lane / "new.txt").write_text("x"), lambda: (lane / "new.txt").unlink()),
            "deleted elsewhere": (lambda: (lane / "src/keep.txt").unlink(), lambda: git(lane, "checkout", "src/keep.txt")),
        }
        self.tool.audit = lambda record: self.assertNotEqual(record["event"], "lane-retire")
        for name, (change, undo) in changes.items():
            with self.subTest(change=name):
                change()
                row = self.retire("run")[1]
                self.assertEqual((row["candidate_count"], row["held"]), (0, {"uncommitted": 1}))
                undo()
        self.now = time.time() + 6 * 86400
        self.assertEqual(self.retire("run")[1]["held"], {"recently-active": 1})
        self.assertFalse(any("restore" in c or "remove" in c for c in self.commands))
        self.assertFalse((lane / "build").exists())
        self.now = time.time() + 30 * 86400
        with patch.object(m, "LANE_RETIRE_RESTORE_LIMIT", 2):
            self.assertEqual(self.retire()[1]["held"], {"uncommitted": 1})
        self.assertEqual(self.retire()[1]["candidate_count"], 1)

    def test_retire_keeps_the_lane_when_something_shows_up_around_the_restore(self):
        def late_file(lane):
            (lane / "late.txt").write_text("x")
        def late_env(lane):
            (lane / ".env").write_text("x")
        def seat(lane):
            self.fake_process(cmdline=str(lane).encode())
        for arrives in (late_file, late_env, seat):
            with self.subTest(arrives=arrives.__name__):
                MaintenanceTests.setUp(self)
                _store, lane = self.cleaned_fixture()
                real = self.tool.runner
                def runner(argv, **k):
                    answer = real(argv, **k)
                    if "restore" in argv:
                        arrives(lane)
                    return answer
                self.tool.runner = runner
                result, row = self.retire("run")
                self.assertEqual((row["removed_count"], row["status"], result["lock"]["released"]), (0, "skipped", True))
                self.assertIn("kept 1 of 1", row["reason"])
                self.assertTrue((lane / "build/icon.svg").exists())
                self.assertFalse(any("remove" in c for c in self.commands))

    def test_retire_never_restores_over_a_file_that_came_back_and_survives_a_failed_restore(self):
        _store, lane = self.cleaned_fixture()
        def audit(record):
            if record["event"] == "lane-retire":
                (lane / "build").mkdir()
                (lane / "build/icon.svg").write_text("new work")
        self.tool.audit = audit
        self.assertEqual(self.retire("run")[1]["removed_count"], 0)
        self.assertEqual((lane / "build/icon.svg").read_text(), "new work")
        shutil.rmtree(lane / "build")
        self.tool.audit = lambda _: None
        real = self.tool.runner
        for code, released in ((1, True), (-9, False)):
            self.tool.runner = lambda argv, **k: (code, "") if "restore" in argv else real(argv, **k)
            result, row = self.retire("run")
            self.assertEqual((row["removed_count"], result["lock"]["released"]), (0, released))
        self.assertTrue(lane.exists())

    def test_retire_removal_runs_as_the_owner_with_time_to_finish(self):
        self.retire_fixture()
        real, seen = self.tool.runner, []
        self.tool.runner = lambda argv, **k: (seen.append((argv, k)), real(argv, **k))[1]
        self.assertEqual(self.retire("run")[1]["removed_count"], 1)
        self.assertTrue(all(k["identity"] == self.tool.lane_git_identity() for _argv, k in seen))
        self.assertGreater(next(k["timeout"] for argv, k in seen if "remove" in argv), 20)

    def test_retire_starts_no_removal_without_time_and_defers_lanes_not_reached(self):
        _store, lane = self.retire_fixture()
        with patch.object(m, "LANE_RETIRE_RESERVE", 1000):
            result, row = self.retire("run")
        self.assertEqual((row["status"], row["removed_count"], row["reason"]), ("partial", 0, "1 lanes wait for the next run"))
        self.assertTrue(lane.exists())
        self.retire_git(lane, "commit", "--allow-empty", "-m", "x")
        self.linked_lane("App", "broken")
        self.assertEqual(self.tool.lane_retire_candidates(7 * 86400, self.tool.monotonic() - 1), [])
        self.assertEqual((self.tool.lane_retire_deferred, self.tool.lane_retire_checked), (2, 0))

    def test_retire_order_changes_between_slots(self):
        for n in range(6):
            self.retire_fixture(f"lane-{n}")
        orders, base = set(), self.now
        for slot in range(5):
            self.now = base + slot * m.LANE_DEPS_SLOT
            orders.add(tuple(path for path, _ in self.tool.lane_retire_candidates(7 * 86400, self.tool.monotonic() + 60)))
        self.assertGreater(len(orders), 1)
        self.assertEqual({len(order) for order in orders}, {6})

    def test_retire_runs_on_schedule_without_pressure_and_alone(self):
        self.pressure.update(free_bytes=60 * 1024**3, used_percent=40)
        _store, lane = self.retire_fixture()
        self.tool.files = lambda _: self.fail("healthy path ran another strategy")
        for mode in ("scan", "plan"):
            self.assertEqual(self.tool.execute(mode)["strategies"], [])
        result = self.tool.execute()
        self.assertEqual((result["status"], [s["id"] for s in result["strategies"]]), ("ran", ["fleet-lane-retire"]))
        self.assertFalse(result["pressure"])
        self.assertFalse(lane.exists())
        again = self.tool.execute()
        self.assertEqual((again["status"], again["reason"]),
                         ("skipped", "measured filesystems healthy; only idle lanes were checked"))

    def test_retire_floor_comes_from_a_trusted_file_or_turns_off(self):
        _store, lane = self.retire_fixture()
        self.now = time.time() + 5 * 86400
        self.assertEqual(self.retire()[1]["held"], {"recently-active": 1})
        config = self.root / "etc/hoghunter/lane-retire.json"
        config.parent.mkdir(parents=True)
        config.parent.chmod(0o755)
        def put(text, mode=0o644):
            config.write_text(text)
            config.chmod(mode)
        put('{"min_idle_days": 3}')
        row = self.retire()[1]
        self.assertEqual((row["min_idle_days"], row["candidate_count"]), (3, 1))
        for text, mode in (('{"min_idle_days": 0}', 0o644), ('{"min_idle_days": 91}', 0o644), ('{"min_idle_days": true}', 0o644),
                           ('{"min_idle_days": 3, "x": 1}', 0o644), ("[]", 0o644), ("", 0o644), ('{"min_idle_days": 3}', 0o666)):
            with self.subTest(text=text, mode=mode):
                put(text, mode)
                result, row = self.retire("run")
                self.assertEqual((row["status"], row["removed_count"], row["inventory_complete"]), ("failed", 0, False))
        config.unlink()
        config.symlink_to(self.root / "elsewhere.json")
        self.assertIsNone(self.tool.lane_retire_days())
        config.unlink()
        put('{"min_idle_days": 3}')
        config.parent.chmod(0o777)
        self.assertIsNone(self.tool.lane_retire_days())
        self.assertTrue(lane.exists())

    def test_unknown_legacy_or_live_lock_is_preserved(self):
        self.tool.lock.mkdir()
        self.assertEqual(self.tool.execute()["status"], "partial")
        self.assertTrue(self.tool.lock.exists())
        self.tool.lock.rmdir()
        self.assertTrue(self.tool.acquire_lock())
        self.assertEqual(self.tool.execute()["status"], "skipped")
        self.assertTrue(self.tool.lock.exists())

    def test_guard_contention_is_known_busy_and_skips_without_work(self):
        guard = os.open(self.tool.lock.with_suffix('.guard'), os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
            result = self.tool.execute()
        finally:
            os.close(guard)
        self.assertEqual(result['status'], 'skipped')
        self.assertIn('busy', result['reason'])
        self.assertFalse(self.tool.lock.exists())

    def test_reused_pid_recovery_requires_known_owner_and_no_dispatch(self):
        self.assertTrue(self.tool.acquire_lock())
        prior = self.tool.owner.copy()
        self.tool.process_start = lambda _: prior['start_ticks'] + 1
        self.assertTrue(self.tool.acquire_lock())
        self.assertNotEqual(self.tool.owner['nonce'], prior['nonce'])
        (self.tool.lock / 'dispatch.json').write_text('{}')
        self.tool.process_start = lambda _: prior['start_ticks'] + 2
        self.assertFalse(self.tool.acquire_lock())
        self.assertEqual(self.tool.lock_state, 'unknown')
        result = self.tool.execute()
        self.assertEqual(result['status'], 'partial')
        self.assertIn('requires inspection', result['reason'])

    def test_unreadable_live_start_is_not_recovery_evidence_or_benign_busy(self):
        self.assertTrue(self.tool.acquire_lock())
        owner = (self.tool.lock / 'owner.json').read_bytes()
        self.tool.process_start = lambda _: (_ for _ in ()).throw(PermissionError())
        result = self.tool.execute()
        self.assertEqual(result['status'], 'partial')
        self.assertEqual((self.tool.lock / 'owner.json').read_bytes(), owner)
        self.assertIn('requires inspection', result['reason'])

    def test_malformed_process_stat_raises_value_error_and_execute_returns_json(self):
        directory = self.root / 'proc' / str(os.getpid())
        directory.mkdir(parents=True)
        for text in ('truncated', f'{os.getpid()} (with ) parentheses) S 1',
                     f'{os.getpid()} (worker) ' + ' '.join(['S'] + ['0'] * 19)):
            (directory / 'stat').write_text(text)
            with self.assertRaises(ValueError):
                m.Maintenance.process_start(self.tool, os.getpid())
        self.tool.process_start = lambda pid: m.Maintenance.process_start(self.tool, pid)
        result = self.tool.execute('run', ['package-cache'], True)
        self.assertEqual(result['status'], 'failed')
        self.assertEqual(json.loads(json.dumps(result))['schema_version'], 1)

    def test_image_json_preserves_pipe_labels_and_revalidates_only_each_identity(self):
        identities = ['sha256:' + letter * 64 for letter in ('a', 'b', 'c')]
        calls = []
        def runner(argv):
            calls.append(argv)
            if 'ps' in argv:
                return 0, ''
            if 'ls' in argv:
                return 0, '\n'.join(identities)
            if 'inspect' in argv:
                template = argv[argv.index('--format') + 1]
                self.assertIn('"created":', template)
                self.assertNotIn('Config.Env', template)
                return 0, json.dumps(dict(created='2020-01-01T00:00:00Z', size=1024, tags=[], labels={'description': 'valid|label'}))
            self.assertIn('rm', argv)
            self.assertTrue((self.tool.lock / 'dispatch.json').exists())
            return 0, ''
        self.tool.runner = runner
        result = self.tool.execute('run', ['docker-images'], True)
        self.assertEqual(result['status'], 'ran')
        self.assertEqual(result['strategies'][0]['attempted_count'], 3)
        self.assertEqual(sum('ls' in a for a in calls), 1)
        self.assertEqual(sum('inspect' in a for a in calls), 2 * len(identities))
        self.assertEqual(sum('rm' in a for a in calls), len(identities))

    def test_image_tag_or_keep_change_during_single_identity_recheck_prevents_removal(self):
        identity = 'sha256:' + 'a' * 64
        for tags, labels in [(['current:tag'], {}), ([], {'JANITOR-KEEP': 'yes'})]:
            with self.subTest(tags=tags, labels=labels):
                inspects = []
                def runner(argv):
                    if 'ps' in argv:
                        return 0, ''
                    if 'ls' in argv:
                        return 0, identity
                    self.assertIn('inspect', argv, 'changed image was removed')
                    inspects.append(argv[-1])
                    return 0, json.dumps(dict(created='2020-01-01T00:00:00Z', size=1024,
                        tags=[] if len(inspects) == 1 else tags, labels={} if len(inspects) == 1 else labels))
                self.tool.runner = runner
                result = self.tool.execute('run', ['docker-images'], True)
                self.assertEqual(result['status'], 'skipped')
                # Every inspection named only the exact identity, at scan and
                # at the removal-time revalidation; a gained tag also makes
                # the image the retained newest generation of its repository.
                self.assertGreaterEqual(len(inspects), 2)
                self.assertEqual(set(inspects), {identity})
    def test_scan_reports_reclaimable_bytes_and_thresholds(self):
        first = self.cache("old.deb")
        second = self.cache("older.deb")
        result = self.tool.execute('scan', ['package-cache'], manual=True)
        self.assertEqual(result['status'], 'planned')
        item = result['strategies'][0]
        self.assertEqual(item['candidate_count'], 2)
        self.assertEqual(item['reclaimable_bytes'], first.stat().st_size + second.stat().st_size)
        self.assertEqual(result['reclaimable_bytes'], item['reclaimable_bytes'])
        self.assertTrue(result['reclaimable_complete'])
        self.assertEqual(result['thresholds'],
                         {'used_percent_at_or_above': 80.0, 'free_bytes_at_or_below': 25 * 1024**3})
        self.assertIn('started_at', result)
        self.assertIn('finished_at', result)

    def test_image_scan_sums_the_inspect_sizes_of_eligible_images(self):
        identities = ['sha256:' + letter * 64 for letter in ('a', 'b')]
        sizes = dict(zip(identities, (2048, 4096)))
        def runner(argv):
            if 'ps' in argv:
                return 0, ''
            if 'ls' in argv:
                return 0, '\n'.join(identities)
            template = argv[argv.index('--format') + 1]
            self.assertIn('"size":', template)
            return 0, json.dumps(dict(created='2020-01-01T00:00:00Z', size=sizes[argv[-1]], tags=[], labels={}))
        self.tool.runner = runner
        result = self.tool.execute('scan', ['docker-images'], manual=True)
        item = result['strategies'][0]
        self.assertEqual(item['candidate_count'], 2)
        self.assertEqual(item['reclaimable_bytes'], 6144)
        self.assertTrue(result['reclaimable_complete'])

    def image_fixture(self, images, containers=()):
        """A runner serving a fixed image/container inventory.

        images maps an identity letter to (created, tags); containers is a
        list of identity letters referenced by (stopped or running)
        containers.  Returns (runner, removed list)."""
        identities = {letter: 'sha256:' + letter * 64 for letter in images}
        container_ids = ['%064x' % (index + 1) for index in range(len(containers))]
        container_images = {container_ids[index]: identities[letter]
                            for index, letter in enumerate(containers)}
        removed = []
        def runner(argv):
            if 'ps' in argv:
                return 0, '\n'.join(container_ids)
            if 'container' in argv:
                return 0, '\n'.join(json.dumps(container_images[identity]) for identity in argv[argv.index('{{json .Image}}') + 1:])
            if 'ls' in argv:
                return 0, '\n'.join(identities.values())
            if 'rm' in argv:
                removed.append(argv[-1])
                return 0, ''
            entry = images[argv[-1].split(':')[1][0]]
            created, tags = entry[0], entry[1]
            record = dict(created=created, size=1024, tags=tags, labels={})
            if len(entry) > 2 and entry[2] is not None:
                record['parent'] = identities[entry[2]]
            return 0, json.dumps(record)
        return runner, removed

    def test_tagged_unused_old_generation_is_selected_and_removed(self):
        # HH-242: the reclaimable bytes measured on the fleet server were
        # tagged generations left behind by earlier deployments.
        runner, removed = self.image_fixture({
            'a': ('2020-01-01T00:00:00Z', ['app:v1']),
            'b': ('2020-06-01T00:00:00Z', ['app:v2']),
            'c': ('2020-12-01T00:00:00Z', ['app:v3']),
        })
        self.tool.runner = runner
        result = self.tool.execute('run', ['docker-images'], True)
        self.assertEqual(result['status'], 'ran')
        self.assertEqual(removed, ['sha256:' + 'a' * 64])
        self.assertEqual(result['strategies'][0]['attempted_count'], 1)

    def test_image_referenced_by_any_container_is_never_selected(self):
        # Both a superseded tagged generation and a dangling image stay
        # when any container, running or stopped, still references them.
        runner, removed = self.image_fixture({
            'a': ('2020-01-01T00:00:00Z', ['app:v1']),
            'b': ('2020-06-01T00:00:00Z', ['app:v2']),
            'c': ('2020-01-01T00:00:00Z', []),
        }, containers=('a', 'c'))
        self.tool.runner = runner
        result = self.tool.execute('run', ['docker-images'], True)
        self.assertEqual(result['status'], 'skipped')
        self.assertEqual(removed, [])
        self.assertEqual(result['strategies'][0]['candidate_count'], 0)

    def test_newest_tagged_generations_of_a_repository_are_retained(self):
        # The retained window is the newest two generations of a
        # repository — the current generation and the rollback target
        # before it — so a lone tagged generation is retained however old
        # it is, and retention follows creation time, not the tag name.
        runner, removed = self.image_fixture({
            'a': ('2020-01-01T00:00:00Z', ['app:v1']),
            'b': ('2020-06-01T00:00:00Z', ['solo:latest']),
        })
        self.tool.runner = runner
        result = self.tool.execute('scan', ['docker-images'], manual=True)
        self.assertEqual(result['strategies'][0]['candidate_count'], 0)
        recent = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(self.now - 86400))
        runner, removed = self.image_fixture({
            'a': (recent, ['app:v1']),
            'b': ('2020-06-01T00:00:00Z', ['app:v2']),
        })
        self.tool.runner = runner
        result = self.tool.execute('run', ['docker-images'], True)
        # Both generations sit inside the retained window of two — the
        # recent one as the current generation, the 2020 one as its
        # rollback target — so nothing is removed, even though the 2020
        # generation is far past the age floor and carries the newer tag
        # name.
        self.assertEqual(result['status'], 'skipped')
        self.assertEqual(removed, [])

    def test_multi_tagged_image_is_never_selected(self):
        # Docker refuses a by-ID removal without force when an image
        # carries more than one tag reference, so a superseded generation
        # that also carries a second tag stays, however old it is.
        runner, removed = self.image_fixture({
            'a': ('2020-01-01T00:00:00Z', ['app:v1', 'app:old']),
            'b': ('2020-06-01T00:00:00Z', ['app:v2']),
            'c': ('2020-12-01T00:00:00Z', ['app:v3']),
        })
        self.tool.runner = runner
        result = self.tool.execute('run', ['docker-images'], True)
        self.assertEqual(result['status'], 'skipped')
        self.assertEqual(removed, [])
        self.assertEqual(result['strategies'][0]['candidate_count'], 0)

    def test_image_with_dependent_child_is_never_selected(self):
        # Docker refuses a by-ID removal without force when another image
        # was built from the candidate ("image has dependent child
        # images"), and a refused removal is an unconfirmed dispatch, so
        # a parent image stays while any child exists -- even a dangling
        # parent of a dangling child.  The child itself, once it is the
        # oldest generation with no children of its own, stays eligible.
        runner, removed = self.image_fixture({
            'a': ('2020-01-01T00:00:00Z', ['app:v1']),
            'b': ('2020-06-01T00:00:00Z', ['app:v2'], 'a'),
            'c': ('2020-12-01T00:00:00Z', ['app:v3']),
            'd': ('2020-01-01T00:00:00Z', []),
            'e': ('2020-06-01T00:00:00Z', [], 'd'),
        })
        self.tool.runner = runner
        result = self.tool.execute('run', ['docker-images'], True)
        self.assertEqual(removed, ['sha256:' + 'e' * 64])
        self.assertEqual(result['strategies'][0]['attempted_count'], 1)

    def test_image_inventory_bound_is_the_tool_limit_not_the_old_dangling_cap(self):
        # The pre-HH-242 cap of 100 bounded only the dangling subset; the
        # full tagged-plus-dangling inventory is bounded by LIMIT, so an
        # inventory of 101 images still inventories instead of stopping.
        identities = ['sha256:%064x' % index for index in range(101)]
        def runner(argv):
            if 'ps' in argv:
                return 0, ''
            if 'ls' in argv:
                return 0, '\n'.join(identities)
            return 0, json.dumps(dict(created='2020-01-01T00:00:00Z', size=1, tags=[], labels={}))
        self.tool.runner = runner
        result = self.tool.execute('scan', ['docker-images'], manual=True)
        self.assertEqual(result['strategies'][0]['candidate_count'], 101)

    def test_build_cache_bytes_report_only_when_every_size_parses(self):
        ids = ['abcdef0123', 'fedcba0123']
        records = [dict(ID=i, Reclaimable=True, Mutable=False, Shared=False, Type='regular',
                        LastUsedAt='2020-01-01T00:00:00Z', Size=s)
                   for i, s in zip(ids, ('1.5MB', '2GB'))]
        def runner(argv):
            if 'du' in argv:
                return 0, '\n'.join(json.dumps(r) for r in records)
            return 0, 'Driver: docker\nEndpoint: unix:///var/run/docker.sock'
        self.tool.runner = runner
        result = self.tool.execute('scan', ['docker-build-cache'], manual=True)
        item = result['strategies'][0]
        self.assertEqual(item['candidate_count'], 2)
        self.assertEqual(item['reclaimable_bytes'], 1500000 + 2000000000)
        records[1]['Size'] = 'two gigabytes'
        result = self.tool.execute('scan', ['docker-build-cache'], manual=True)
        item = result['strategies'][0]
        self.assertNotIn('reclaimable_bytes', item)
        self.assertFalse(result['reclaimable_complete'])
        self.assertEqual(result['reclaimable_bytes'], 0)

    def test_a_clean_strategy_still_states_zero_bytes(self):
        result = self.tool.execute('scan', ['package-cache'], manual=True)
        item = result['strategies'][0]
        self.assertEqual(item['candidate_count'], 0)
        self.assertEqual(item['reclaimable_bytes'], 0, "zero is a known size, not an unknown one")
        self.assertTrue(result['reclaimable_complete'])

    def test_size_text_bytes_is_strict(self):
        self.assertEqual(m.size_text_bytes('1.5MB'), 1500000)
        self.assertEqual(m.size_text_bytes('12B'), 12)
        self.assertEqual(m.size_text_bytes('1.234GB'), 1234000000)
        for bad in ('two gigabytes', '1.5 GB', '-1MB', None, 12, '', '1.5mB'):
            self.assertIsNone(m.size_text_bytes(bad), bad)

    def test_known_dead_lock_recovery_and_owner_mismatch(self):
        self.assertTrue(self.tool.acquire_lock())
        with patch.object(m.os, "kill", side_effect=ProcessLookupError):
            self.assertTrue(self.tool.acquire_lock())
        owner = self.tool.owner.copy()
        self.tool.owner["nonce"] = "0" * 32
        with self.assertRaises(OSError):
            self.tool.release_lock()
        self.tool.owner = owner
        self.tool.release_lock()

    def test_dispatch_record_precedes_runner_and_only_success_clears_it(self):
        self.assertTrue(self.tool.acquire_lock())
        marker = self.tool.lock / 'dispatch.json'
        def runner(argv):
            record = json.loads(marker.read_text())
            self.assertEqual(record['owner'], self.tool.owner)
            self.assertEqual(record['strategy'], 'docker-build-cache')
            self.assertEqual(record['identity'], 'cache-record')
            self.assertEqual(marker.stat().st_mode & 0o777, 0o600)
            contender = m.Maintenance(root=self.root)
            with patch.object(m.os, 'kill', side_effect=ProcessLookupError):
                self.assertFalse(contender.acquire_lock())
            return 0, 'completed'
        self.tool.runner = runner
        self.assertEqual(self.tool.mutation(['harmless-injected-command'], 'docker-build-cache', 'cache-record'),
                         (0, 'completed'))
        self.assertFalse(marker.exists())
        self.tool.release_lock()

    def test_nonzero_or_exception_retains_dispatch_and_refuses_dead_owner_recovery(self):
        for failure in (False, True):
            with self.subTest(exception=failure):
                self.assertTrue(self.tool.acquire_lock())
                def runner(_):
                    if failure:
                        raise OSError('transport failed')
                    return 1, ''
                self.tool.runner = runner
                with self.assertRaises(m.StopWork):
                    self.tool.mutation(['harmless-injected-command'], 'docker-build-cache', 'cache-record')
                self.assertTrue((self.tool.lock / 'dispatch.json').exists())
                with self.assertRaises(OSError):
                    self.tool.release_lock()
                with patch.object(m.os, 'kill', side_effect=ProcessLookupError):
                    self.assertFalse(self.tool.acquire_lock())
                # Test fixture retirement only; production requires operator review.
                (self.tool.lock / 'dispatch.json').unlink()
                self.tool.release_lock()

    def test_execute_wraps_each_external_mutation_and_clears_confirmed_dispatch(self):
        self.tool.docker_candidates = lambda _: ['first-record', 'second-record']
        self.tool.verify_local_builder = lambda: None
        records = []
        def runner(_):
            records.append(json.loads((self.tool.lock / 'dispatch.json').read_text())['identity'])
            return 0, ''
        self.tool.runner = runner
        result = self.tool.execute('run', ['docker-build-cache'], True)
        self.assertEqual(records, ['first-record', 'second-record'])
        self.assertEqual(result['status'], 'ran')
        self.assertEqual(result['strategies'][0]['attempted_count'], 2)
        self.assertTrue(result['lock']['released'])

    def test_buildx_identity_regex_is_anchored_against_overlapping_record_ids(self):
        identity = 'abcdefghijklm'
        self.tool.docker_candidates = lambda _: [identity]
        self.tool.verify_local_builder = lambda: None
        commands = []
        self.tool.runner = lambda argv: (commands.append(argv) or 0, '')
        result = self.tool.execute('run', ['docker-build-cache'], True)
        self.assertEqual(result['status'], 'ran')
        command = commands[0]
        selectors = [command[i+1] for i, arg in enumerate(command[:-1]) if arg == '--filter']
        self.assertIn('id=^' + identity + '$', selectors)
        pattern = next(value[3:] for value in selectors if value.startswith('id='))
        self.assertIsNotNone(re.search(pattern, identity))
        for other in ('x'+identity, identity+'x', 'x'+identity+'x'):
            self.assertIsNone(re.search(pattern, other))
        for selector in ('until=168h', 'inuse=false', 'mutable=false', 'shared=false', 'type=regular'):
            self.assertIn(selector, selectors)

    def test_uncertain_dispatch_stops_before_later_cleanup_and_retains_lock(self):
        cache = self.cache()
        self.tool.docker_candidates = lambda _: ['cache-record']
        self.tool.verify_local_builder = lambda: None
        self.tool.runner = lambda _: (1, '')
        result = self.tool.execute('run', ['docker-build-cache', 'package-cache'], True)
        self.assertEqual(result['status'], 'partial')
        self.assertFalse(result['lock']['released'])
        self.assertTrue(cache.exists())
        self.assertTrue((self.tool.lock / 'dispatch.json').exists())
        with patch.object(m.os, 'kill', side_effect=ProcessLookupError):
            self.assertFalse(self.tool.acquire_lock())

    def test_sigkill_parent_leaves_detached_harmless_child_and_unrecoverable_dispatch(self):
        child_file = self.root / 'owned-child-pid'
        fixture = '''
import importlib.util, os, pathlib, signal, subprocess, sys
spec = importlib.util.spec_from_file_location('fixture_maintain', sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
tool = m.Maintenance(root=pathlib.Path(sys.argv[2]))
tool.process_start = lambda _: 1234
assert tool.acquire_lock()
def runner(_):
    child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(20)'],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    pathlib.Path(sys.argv[3]).write_text(str(child.pid))
    os.kill(os.getpid(), signal.SIGKILL)
tool.runner = runner
tool.mutation(['harmless-injected-command'], 'docker-build-cache', 'cache-record')
'''
        try:
            result = subprocess.run([sys.executable, '-c', fixture, str(HERE / 'maintain.py'),
                                     str(self.root), str(child_file)], capture_output=True, timeout=5)
            self.assertEqual(result.returncode, -signal.SIGKILL, result.stderr)
            os.kill(int(child_file.read_text()), 0)
            self.assertTrue((self.tool.lock / 'dispatch.json').exists())
            # The real recorded owner is dead; its detached child is still alive.
            self.assertFalse(self.tool.acquire_lock())
            self.assertTrue((self.tool.lock / 'owner.json').exists())
        finally:
            if child_file.exists():
                try:
                    os.kill(int(child_file.read_text()), signal.SIGKILL)
                except ProcessLookupError:
                    pass

    def test_scheduled_does_not_opt_into_image_removal(self):
        self.tool.execute()
        self.assertFalse(any("image" in x for x in self.commands))

    def test_cache_eligibility_is_age_unused_immutable_private_regular(self):
        base = dict(ID="abcdefghijklm", LastUsedAt="2020-01-01T00:00:00Z", Reclaimable=True,
                    Mutable=False, Shared=False, Type="regular")
        records = [base] + [dict(base, **changes) for changes in [dict(Mutable=True), dict(Shared=True),
                   dict(Reclaimable=False), dict(Type="exec.cachemount"), dict(LastUsedAt="2035-01-01T00:00:00Z")]]
        self.tool.runner = lambda argv: (0, "Driver: docker\nEndpoint: default\n" if argv[-1] == "inspect" else "\n".join(map(json.dumps, records)))
        self.assertEqual(self.tool.docker_candidates("docker-build-cache"), [base["ID"]])

    def test_remote_or_unknown_builder_refuses_without_prune(self):
        for output in ["Driver: docker-container\nEndpoint: default\n", "Driver: docker\nEndpoint: ssh://remote.example\n", "unrecognized"]:
            self.tool.runner = lambda _: (0, output)
            with self.assertRaises(ValueError):
                self.tool.docker_candidates("docker-build-cache")

    def test_no_candidates_means_no_prune_and_failure_not_ran(self):
        self.tool.runner = lambda _: (1, "unsupported")
        result = self.tool.execute("run", ["docker-build-cache"], True)
        self.assertEqual(result["status"], "failed")
        self.assertTrue(result["lock"]["released"])

    def test_cancel_and_budget_release_own_lock(self):
        self.tool.files = lambda _: (_ for _ in ()).throw(m.StopWork("cancelled"))
        self.tool.cancelled = True
        result = self.tool.execute("run", ["package-cache"], True)
        self.assertEqual(result["status"], "cancelled")
        self.assertFalse(self.tool.lock.exists())

    def test_output_limit_and_timeout_kill_child(self):
        tool = m.Maintenance(root=self.root, budget=0.2)
        with self.assertRaises(m.StopWork):
            tool.command([sys.executable, "-c", "import time; time.sleep(3)"])
        tool = m.Maintenance(root=self.root)
        with self.assertRaises(m.StopWork):
            tool.command([sys.executable, "-c", "import sys; sys.stdout.write('x'*2000000)"])

    def test_readonly_inventory_timeout_reaps_child_and_releases_lock(self):
        self.tool.deadline = time.monotonic() + 0.3
        self.tool.docker_candidates = lambda _: self.tool.command(
            [sys.executable, '-c', 'import time; time.sleep(20)'])
        children, popen = [], subprocess.Popen
        def launch(*args, **kwargs):
            child = popen(*args, **kwargs)
            children.append(child)
            return child
        with patch.object(m.subprocess, 'Popen', side_effect=launch):
            result = self.tool.execute('run', ['docker-build-cache'], True)
        self.assertEqual(len(children), 1)
        self.assertEqual(children[0].returncode, -signal.SIGKILL)
        self.assertTrue(children[0].stdout.closed)
        self.assertEqual(result['status'], 'partial')
        self.assertTrue(result['lock']['released'])
        self.assertFalse(self.tool.uncertain_child)
        self.assertFalse(self.tool.lock.exists())

    def test_mutating_timeout_reaps_cli_but_keeps_daemon_dispatch_lock(self):
        self.tool.deadline = time.monotonic() + 0.3
        self.tool.docker_candidates = lambda _: ['cache-record']
        self.tool.verify_local_builder = lambda: None
        self.tool.runner = lambda _: self.tool.command(
            [sys.executable, '-c', 'import time; time.sleep(20)'])
        children, popen = [], subprocess.Popen
        def launch(*args, **kwargs):
            child = popen(*args, **kwargs)
            children.append(child)
            return child
        with patch.object(m.subprocess, 'Popen', side_effect=launch):
            result = self.tool.execute('run', ['docker-build-cache'], True)
        self.assertEqual(len(children), 1)
        self.assertEqual(children[0].returncode, -signal.SIGKILL)
        self.assertTrue(children[0].stdout.closed)
        self.assertEqual(result['status'], 'partial')
        self.assertFalse(result['lock']['released'])
        self.assertFalse(self.tool.uncertain_child)
        self.assertTrue((self.tool.lock / 'dispatch.json').exists())
        with patch.object(m.os, 'kill', side_effect=ProcessLookupError):
            self.assertFalse(self.tool.acquire_lock())

    def test_audit_failure_prevents_deletion_and_uncertain_child_retains_lock(self):
        path = self.cache()
        self.tool.audit = lambda _: (_ for _ in ()).throw(PermissionError())
        result = self.tool.execute("run", ["package-cache"], True)
        self.assertTrue(path.exists())
        self.assertIn(result["status"], ("partial", "failed"))
        self.assertFalse(self.tool.lock.exists())
        self.tool.audit = lambda _: None
        self.tool.uncertain_child = True
        result = self.tool.execute("run", ["package-cache"], True)
        self.assertFalse(result["lock"]["released"])
        self.assertTrue(self.tool.lock.exists())
        with patch.object(m.os, "kill", side_effect=ProcessLookupError):
            self.assertFalse(self.tool.acquire_lock())

    def test_partial_file_failure_keeps_successful_unlink_evidence(self):
        first = self.cache("first.deb")
        second = self.cache("second.deb")
        unlink = m.os.unlink
        removed = []
        def fail_second(path, *args, **kwargs):
            if kwargs.get('dir_fd') is not None:
                if removed:
                    raise PermissionError()
                removed.append(path)
            return unlink(path, *args, **kwargs)
        with patch.object(m.os, 'unlink', side_effect=fail_second):
            result = self.tool.execute("run", ["package-cache"], True)
        self.assertEqual(result['status'], 'partial')
        self.assertEqual(result['strategies'][0]['removed_count'], 1)
        self.assertEqual(result['removed_file_bytes'], 5)
        self.assertNotEqual(first.exists(), second.exists())

    def test_deployment_plan_is_read_only_and_symlinks_refused(self):
        spec = importlib.util.spec_from_file_location("server_deploy", HERE / "deploy.py")
        deploy = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(deploy)
        legacy = self.root / "etc/cron.daily/coolify-auto-maintenance"
        legacy.parent.mkdir(parents=True)
        legacy.write_text("#!/bin/sh\nexit 0\n")
        before = sorted(str(p.relative_to(self.root)) for p in self.root.rglob("*"))
        plan = deploy.deploy(self.root)
        self.assertFalse(plan["apply"])
        self.assertEqual(before, sorted(str(p.relative_to(self.root)) for p in self.root.rglob("*")))
        legacy.unlink()
        legacy.symlink_to(self.root / "missing")
        with self.assertRaises(ValueError):
            deploy.deploy(self.root)


class CallerTests(unittest.TestCase):
    setUp = MaintenanceTests.setUp
    runner = MaintenanceTests.runner
    def response(self, status="skipped"):
        r = self.tool.execute()
        r["mode"], r["status"] = "scheduled", status
        return r

    def engine(self):
        obj = object.__new__(VacuumEngine)
        obj.cfg = {"coolify_ssh_host": "server.example"}
        obj._step_freed = 0
        return obj

    def test_invalid_shapes_and_fake_booleans_are_refused(self):
        valid = self.response()
        for key, value in [("schema_version", True), ("reclaimed_bytes", True), ("candidate_count", False),
                           ("duration_seconds", float("nan")), ("strategies", [{}]), ("dry_run", 0)]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                parse_server_maintenance_result(json.dumps(dict(valid, **{key: value})))
        for raw in ["", "permission denied", "[]", "null", '{"schema_version":1,"schema_version":1}', json.dumps(valid) + "noise"]:
            with self.assertRaises((ValueError, TypeError)):
                parse_server_maintenance_result(raw)

    def test_duplicate_unknown_strategy_and_fabricated_success_refused(self):
        valid = self.response()
        item = dict(id="package-cache", status="ran", candidate_count=1, removed_count=1, attempted_count=0)
        for strategies in [[item, item], [dict(item, id="unknown")]]:
            with self.assertRaises(ValueError):
                parse_server_maintenance_result(json.dumps(dict(valid, strategies=strategies)))
        with self.assertRaises(ValueError):
            parse_server_maintenance_result(json.dumps(dict(valid, status="ran")))

    def test_parser_accepts_all_current_strategies_including_new_ids(self):
        valid = self.response()
        ids = ("package-cache", "rotated-logs", "docker-images", "docker-build-cache",
               "git-tmp-pack", "node-package-cache", "stale-tmp", "apt-crash", "journal-archived",
               "fleet-scratch", "fleet-agent-cache", "fleet-lane-retire", "fleet-lane-deps")
        strategies = [dict(id=strategy, status="skipped", candidate_count=0, removed_count=0,
                           attempted_count=0) for strategy in ids]
        parsed = parse_server_maintenance_result(json.dumps(dict(valid, strategies=strategies, candidate_count=0)))
        self.assertEqual([item["id"] for item in parsed["strategies"]], list(ids))
        for strategy in ids[4:]:
            with self.subTest(strategy=strategy):
                single = [dict(id=strategy, status="skipped", candidate_count=0, removed_count=0,
                               attempted_count=0)]
                parsed = parse_server_maintenance_result(json.dumps(dict(valid, strategies=single, candidate_count=0)))
                self.assertEqual(parsed["strategies"][0]["id"], strategy)

    def test_caller_honors_skip_failure_timeout_and_missing_install(self):
        obj = self.engine()
        for code, raw, expected in [(0, json.dumps(self.response()), StepStatus.SKIPPED),
                                    (1, json.dumps(self.response("failed")), StepStatus.FAILED),
                                    (0, "malformed", StepStatus.FAILED), (127, "", StepStatus.FAILED)]:
            with patch("vacuum.engine.work.run_process", return_value=subprocess.CompletedProcess([], code, raw, "")):
                self.assertEqual(obj._coolify_remote()[2], expected)
        with patch("vacuum.engine.work.run_process", side_effect=subprocess.TimeoutExpired("ssh", 110)):
            self.assertEqual(obj._coolify_remote()[2], StepStatus.FAILED)

    def test_empty_ssh_and_remote_command_failures_have_distinct_safe_reasons(self):
        obj = self.engine()
        for code, stdout, expected in [(255, b'', 'SSH connection or authentication failed'),
                                       (1, ' \n', 'verify installation and sudo access'),
                                       (0, '', 'invalid result')]:
            with self.subTest(code=code), patch('vacuum.engine.work.run_process',
                    return_value=subprocess.CompletedProcess([], code, stdout, 'private diagnostic')):
                _, reason, status = obj._coolify_remote()
                self.assertEqual(status, StepStatus.FAILED)
                self.assertIn(expected, reason)
                self.assertNotIn('private diagnostic', reason)


if __name__ == "__main__":
    unittest.main()
