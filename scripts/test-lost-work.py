import json
import os
import socket
import subprocess
import sys
import time
from datetime import datetime, timezone
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from vacuum import lost_work as lw


class LostWorkTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        checkout = self.root / 'private-checkout'
        checkout.mkdir()
        self.checkout = checkout
        info = checkout.stat()
        self.approved = {str(checkout): {'repo': 'org/repo', 'lane': 'lane-one', 'device': info.st_dev, 'inode': info.st_ino}}
        self.known = {'org/repo:lane-one'}
        self.row = dict(realpath=str(checkout), owner_repo='org/repo', scope='fleet',
                        tool_cache=False, location_class='LANE_NESTED', read_errors=[], cwd_procs=[],
                        dirty_tracked=2, dirty_untracked=3, active=False, idle_days=1.5,
                        branch='private-branch', changes=['private-file'])

    def apply(self, stamp, *rows, **opts):
        return lw.record(self.root, stamp, lw.observations({'checkouts': list(rows)}, self.approved),
                         revision='fixture', known=self.known, banners=opts.get('banners', True))

    def test_episode_dedupe_and_verified_clean(self):
        _, new = self.apply(101, self.row)
        self.assertEqual(len(new), 0)
        self.assertEqual(self.apply(102)[1], [])  # absent is not clean
        self.assertEqual(self.apply(103, self.row)[1], [])
        self.assertEqual(self.apply(104, dict(self.row, dirty_tracked=0, dirty_untracked=None))[1], [])
        self.assertEqual(self.apply(105, self.row)[1], [])
        self.assertEqual(self.apply(106, dict(self.row, dirty_tracked=0, dirty_untracked=0))[0]['findings'], 0)
        self.assertEqual(len(self.apply(107, self.row)[1]), 0)
        self.assertEqual(len(self.apply(107 + lw.BANNER_EVIDENCE_SECONDS, self.row)[1]), 1)
        self.assertEqual(self.apply(107, self.row)[1], [])
        saved = (self.root / 'state.json').read_text()
        for private in (str(self.checkout), 'private-branch', 'private-file'):
            self.assertNotIn(private, saved)
        self.assertEqual((self.root / 'state.json').stat().st_mode & 0o777, 0o600)

    def test_only_qualified_inactive_lanes_alert(self):
        for change in (dict(active=True), dict(idle_days=.5), dict(scope='personal'),
                       dict(tool_cache=True), dict(owner_repo='foreign/repo'), dict(read_errors=['read failed'])):
            self.assertEqual(self.apply(101, dict(self.row, **change))[1], [])
            (self.root / 'state.json').unlink(missing_ok=True)
        self.assertEqual(self.apply(101, self.row, self.row)[1], [])  # duplicate is ambiguous

    def test_mapping_revision_mismatch_and_corrupt_state_fail_closed(self):
        self.apply(101, self.row)
        path = self.root / 'state.json'
        previous = path.read_bytes()
        with self.assertRaises(ValueError):
            lw.record(self.root, 102, [], revision='other', known=self.known)
        self.assertEqual(path.read_bytes(), previous)
        path.write_text('not-json')
        with self.assertRaises(ValueError):
            self.apply(102, self.row)
        self.assertEqual(path.read_text(), 'not-json')

    def test_disabled_and_stale_mac_paths_do_not_notify(self):
        notify = Mock()
        store = SimpleNamespace(cfg={}, data_dir=self.root, home=self.root)
        self.assertIsNone(lw.maintain_tick(store, 10000))
        store.cfg = {'lost_work_monitor': {'enabled': True, 'mac_banners': True}}
        dirs = store.data_dir / 'lost-work'
        dirs.mkdir(mode=0o700)
        (dirs / 'allowlist.json').write_text(json.dumps(self.approved))
        (dirs / 'allowlist.json').chmod(0o600)
        os.utime(dirs / 'allowlist.json', (1, 1))
        with patch.object(lw.sys, 'platform', 'darwin'), patch.object(lw, 'read_private', side_effect=[(self.approved, 0), {'schema': 2, 'host': socket.gethostname()}]), \
                patch('vacuum.lanes.validate_report', return_value=SimpleNamespace(ok=True, generated_at=1000)):
            self.assertEqual(lw.maintain_tick(store, 10000), {'state': 'unchecked'})
        notify.assert_not_called()
        self.assertFalse((dirs / 'state.json').exists())

    def test_host_local_collection_does_not_reserve_a_banner(self):
        _, new = self.apply(101, self.row, banners=False)
        self.assertEqual(new, [])
        state = json.loads((self.root / 'state.json').read_text())
        self.assertFalse(state['lanes']['org/repo:lane-one']['banner_attempt_reserved'])

    def test_mac_tick_reports_status_only_even_with_banner_flag(self):
        from vacuum.lanes import doctor_cache_file

        store = SimpleNamespace(cfg={'lost_work_monitor': {'enabled': True, 'mac_banners': True}},
                                data_dir=self.root, home=self.root)
        dirs = store.data_dir / 'lost-work'
        dirs.mkdir(mode=0o700)
        (dirs / 'allowlist.json').write_text(json.dumps(self.approved))
        (dirs / 'allowlist.json').chmod(0o600)
        os.utime(dirs / 'allowlist.json', (1, 1))
        cache = doctor_cache_file(store.data_dir)
        report = dict(schema=2, cleaner_min_days=3, home=str(self.root), lsof='ok', gh='unavailable',
                      host=socket.gethostname(), generated_at=datetime.fromtimestamp(9999, timezone.utc).isoformat(), checkouts=[self.row])
        cache.write_text(json.dumps(report))
        cache.chmod(0o600)
        with patch.object(lw.sys, 'platform', 'darwin'), patch('vacuum.alerts.notify_macos') as notify:
            self.assertEqual(lw.maintain_tick(store, 10000)['banner_attempts'], 0)
            self.assertTrue(lw.maintain_tick(store, 10001)['replayed'])
            later = 9999 + lw.BANNER_EVIDENCE_SECONDS
            report['generated_at'] = datetime.fromtimestamp(later, timezone.utc).isoformat()
            cache.write_text(json.dumps(report))
            self.assertEqual(lw.maintain_tick(store, later + 1)['banner_attempts'], 0)
        notify.assert_not_called()

    def test_real_linux_consumer_uses_local_report_and_fails_without_it(self):
        (self.root / 'allowlist.json').write_text(json.dumps(self.approved))
        (self.root / 'allowlist.json').chmod(0o600)
        os.utime(self.root / 'allowlist.json', (1, 1))
        report = self.root / 'report.json'
        report.write_text(json.dumps(dict(schema=2, cleaner_min_days=3, host=socket.gethostname(),
                                          home=str(self.root), lsof='ok', gh='unavailable',
                                          generated_at=datetime.fromtimestamp(time.time() - 2, timezone.utc).isoformat(),
                                          checkouts=[self.row])))
        report.chmod(0o600)
        script = Path(__file__).with_name('hoghunter-lost-work.py')
        cmd = [sys.executable, str(script), '--state-dir', str(self.root), '--report', str(report)]
        env = dict(os.environ, HOME=str(self.root))
        checked = subprocess.run(cmd, env=env, check=True, capture_output=True, text=True, timeout=8)
        self.assertEqual(json.loads(checked.stdout), {'state': 'checked', 'qualified': 1, 'expected': 1, 'findings': 1, 'banner_attempts': 0})
        first = (self.root / 'state.json').read_bytes()
        report.unlink()
        invalid = subprocess.run(cmd, env=env, check=False, capture_output=True, text=True, timeout=8)
        self.assertEqual(invalid.returncode, 2)
        self.assertEqual(json.loads(invalid.stdout), {'state': 'unchecked'})
        self.assertEqual((self.root / 'state.json').read_bytes(), first)

    def test_first_banner_requires_fresh_eligibility_even_for_an_existing_episode(self):
        self.assertEqual(self.apply(101, self.row, banners=False)[0]['findings'], 1)
        for stamp, updates in ((102, {'active': True}), (103, {'idle_days': 0.5}),
                               (104, {'active': None}), (105, {'idle_days': 1.5, 'read_errors': ['unknown']})):
            status, new = self.apply(stamp, dict(self.row, **updates))
            self.assertEqual(status['findings'], 1)
            self.assertEqual(new, [])
        self.assertEqual(self.apply(106, self.row)[1], [])
        self.assertEqual(self.apply(106 + lw.BANNER_EVIDENCE_SECONDS - 1, self.row)[1], [])
        _, new = self.apply(106 + lw.BANNER_EVIDENCE_SECONDS, self.row)
        self.assertEqual(len(new), 1)
        self.assertEqual(new[0]['first_seen'], 101)
        self.assertEqual(self.apply(107, self.row)[1], [])

    def test_coverage_process_identity_and_invalid_state(self):
        for row in (None, dict(self.row, cwd_procs=None), dict(self.row, cwd_procs=['process']),
                    dict(self.row, active=None)):
            status, new = self.apply(101, *([row] if row else []))
            self.assertEqual((status['state'], status['qualified'], status['expected']), ('unchecked', 0, 1))
            self.assertEqual(new, [])
        self.assertEqual(self.apply(101, self.row, self.row)[0]['state'], 'unchecked')
        self.assertEqual(self.apply(102, self.row)[0]['state'], 'checked')
        path = self.root / 'state.json'
        state = json.loads(path.read_text())
        state['lanes']['org/repo:lane-one']['banner_attempt_reserved'] = 'yes'
        path.write_text(json.dumps(state))
        stored = path.read_text()
        with self.assertRaises(ValueError):
            self.apply(102, self.row)
        self.assertEqual(path.read_text(), stored)
        path.unlink()
        path2 = self.root / 'second'
        path2.mkdir()
        st = path2.stat()
        self.approved[str(path2)] = dict(repo='org/repo', lane='second', device=st.st_dev, inode=st.st_ino)
        self.known.add('org/repo:second')
        self.assertEqual(self.apply(102, self.row)[0]['state'], 'partial')
        self.checkout.rename(self.root / 'old-checkout')
        self.checkout.mkdir()
        status, _ = self.apply(103, self.row)
        self.assertEqual((status['state'], status['findings']), ('unchecked', 1))
        path.chmod(0o644)
        with self.assertRaisesRegex(ValueError, 'unsafe monitor input'):
            self.apply(104, self.row)

    def test_same_host_and_actual_15_minute_freshness_limit(self):
        from vacuum.lanes import lane_settings
        settings = lane_settings({}, self.root, env={})
        now = 10_000
        self.assertEqual(settings.max_report_age_seconds, 900)
        report = dict(schema=2, cleaner_min_days=3, home=str(self.root), lsof='ok',
                      host=socket.gethostname(), checkouts=[self.row])
        def generated(past):
            return dict(report, generated_at=datetime.fromtimestamp(now - past, timezone.utc).isoformat())
        self.assertTrue(lw.qualified_report(generated(900), settings, self.root, now).ok)
        for candidate in (generated(901), generated(-1), dict(generated(1), host='different-fixture')):
            with self.assertRaises(ValueError):
                lw.qualified_report(candidate, settings, self.root, now)

    def test_scheduler_validates_a_report_generated_during_the_tick(self):
        from vacuum import scheduler
        from vacuum.lanes import doctor_cache_file

        store = Mock()
        store.cfg = {'lost_work_monitor': {'enabled': True}, 'housekeeper_lock': str(self.root / 'lock')}
        store.data_dir = store.home = self.root
        store.scheduler_state.return_value = {}
        dirs = store.data_dir / 'lost-work'
        dirs.mkdir(mode=0o700)
        configured = dirs / 'allowlist.json'
        configured.write_text(json.dumps(self.approved))
        configured.chmod(0o600)
        os.utime(configured, (1, 1))
        store.prune_stale_temps.return_value = 0
        def during_tick(*args, **kwargs):
            doctor_cache_file(store.data_dir).write_text(json.dumps(dict(
                schema=2, cleaner_min_days=3, home=str(self.root), lsof='ok', host=socket.gethostname(),
                generated_at=datetime.fromtimestamp(10_010, timezone.utc).isoformat(), checkouts=[self.row])))
            doctor_cache_file(store.data_dir).chmod(0o600)
            return {}
        with patch.object(lw.sys, 'platform', 'darwin'), patch.object(scheduler.time, 'time', return_value=10_020),                 patch.object(scheduler, 'select_cadences', return_value=[]),                 patch.object(scheduler, 'cadence_occupancy', return_value={}),                 patch.object(scheduler, 'build_status', side_effect=during_tick),                 patch('vacuum.alerts.evaluate_alerts', return_value=[]):
            outcome = scheduler.run_scheduler_tick(store, now=10_000)
        self.assertEqual(outcome['status']['lost_work']['state'], 'checked')
        self.assertEqual(outcome['status']['lost_work']['findings'], 1)

    def test_mapping_change_requires_new_report_and_big_numbers_do_not_break_status(self):
        from vacuum.lanes import doctor_cache_file
        store = SimpleNamespace(cfg={'lost_work_monitor': {'enabled': True}}, data_dir=self.root, home=self.root)
        root = self.root / 'lost-work'
        root.mkdir(mode=0o700)
        pin = root / 'allowlist.json'
        pin.write_text(json.dumps(self.approved))
        pin.chmod(0o600)
        os.utime(pin, (100, 100))
        cache = doctor_cache_file(store.data_dir)
        def publish(stamp, row):
            cache.write_text(json.dumps(dict(schema=2, cleaner_min_days=3, home=str(self.root), lsof='ok',
                host=socket.gethostname(), generated_at=datetime.fromtimestamp(stamp, timezone.utc).isoformat(), checkouts=[row])))
            cache.chmod(0o600)
        with patch.object(lw.sys, 'platform', 'darwin'):
            publish(100, self.row)
            self.assertEqual(lw.maintain_tick(store, 101)['state'], 'unchecked')
            publish(101, dict(self.row, idle_days=10**400))
            self.assertEqual(lw.maintain_tick(store, 102)['state'], 'unchecked')
            publish(102, self.row)
            self.assertEqual(lw.maintain_tick(store, 103)['state'], 'checked')
            saved = (root / 'state.json').read_bytes()
            os.utime(pin, (103, 103))
            self.assertEqual(lw.maintain_tick(store, 104)['state'], 'unchecked')
            publish(104, self.row)
            self.assertEqual(lw.maintain_tick(store, 105)['state'], 'unchecked')
            self.assertEqual((root / 'state.json').read_bytes(), saved)
            os.utime(pin, (100, 100))
            self.assertEqual(lw.maintain_tick(store, 105)['state'], 'checked')

    def test_upstream_input_must_be_owner_only_and_cache_refresh_is_atomic(self):
        from vacuum.lanes import _save_doctor_cache
        cache = self.root / 'doctor.json'
        cache.write_text('{"fixture": 1}')
        cache.chmod(0o644)
        with self.assertRaisesRegex(ValueError, 'unsafe monitor input'):
            lw.read_private(cache)
        stale_tmp = cache.with_name(cache.name + '.tmp')
        stale_tmp.write_text('do not overwrite or reuse')
        _save_doctor_cache(cache, '{"fixture": 2}')
        self.assertEqual(cache.stat().st_mode & 0o777, 0o600)
        self.assertEqual(lw.read_private(cache), {'fixture': 2})
        self.assertEqual(stale_tmp.read_text(), 'do not overwrite or reuse')
        self.assertEqual(sorted(p.name for p in self.root.glob('.*doctor*')), [])

    def test_manual_hold_persists_for_episode(self):
        args = lambda: lw.observations({'checkouts': [self.row]}, self.approved)
        self.assertEqual(lw.record(self.root, 101, args(), revision='fixture', known=self.known, banners=True,
                                   suppress=['org/repo:lane-one'])[1], [])
        self.assertEqual(lw.record(self.root, 102, args(), revision='fixture', known=self.known, banners=True)[1], [])
        clean = lw.observations({'checkouts': [dict(self.row, dirty_tracked=0, dirty_untracked=0)]}, self.approved)
        lw.record(self.root, 103, clean, revision='fixture', known=self.known, banners=True, suppress=['org/repo:lane-one'])
        self.assertEqual(lw.record(self.root, 104, args(), revision='fixture', known=self.known, banners=True,
                                   suppress=['org/repo:lane-one'])[1], [])
        self.assertEqual(len(lw.record(self.root, 104 + lw.BANNER_EVIDENCE_SECONDS, args(), revision='fixture', known=self.known, banners=True,
                                       suppress=['org/repo:lane-one'])[1]), 1)


if __name__ == '__main__':
    unittest.main()
