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

from vacuum import commit_audit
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


class ServerCommitAuditTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.code = self.home / 'Code'
        self.lanes = self.home / 'apps' / 'lanes'
        self.repo = self.code / 'FixtureRepo'
        self.repo.mkdir(parents=True)
        (self.lanes / self.repo.name).mkdir(parents=True)
        self.git_env = {
            'HOME': str(self.home),
            'PATH': os.defpath,
            'GIT_CONFIG_NOSYSTEM': '1',
            'GIT_CONFIG_GLOBAL': os.devnull,
            'GIT_AUTHOR_NAME': 'Fixture',
            'GIT_AUTHOR_EMAIL': 'fixture@example.invalid',
            'GIT_COMMITTER_NAME': 'Fixture',
            'GIT_COMMITTER_EMAIL': 'fixture@example.invalid',
        }
        self.git(self.repo, 'init', '-b', 'main')
        self.git(self.repo, 'remote', 'add', 'origin',
                 'https://github.com/Simple-With-Us/FixtureRepo.git')
        self.base = self.commit(self.repo, 'base')
        self.mirror_main()

    def git(self, path, *args, check=True):
        return subprocess.run(
            ['/usr/bin/git', '-C', str(path), *args], env=self.git_env, text=True,
            capture_output=True, check=check, timeout=5,
        )

    def commit(self, path, text):
        (path / 'private-file.txt').write_text(text)
        self.git(path, 'add', 'private-file.txt')
        self.git(path, 'commit', '-m', text)
        return self.git(path, 'rev-parse', 'HEAD').stdout.strip()

    def mirror_main(self):
        head = self.git(self.repo, 'rev-parse', 'main').stdout.strip()
        self.git(self.repo, 'update-ref', 'refs/remotes/origin/main', head)
        return head

    def checkout(self, name):
        path = self.lanes / self.repo.name / name
        self.git(self.repo, 'worktree', 'add', '-b', 'private-' + name, str(path), self.base)
        return path

    def row(self, path, **changes):
        row = dict(repo=self.repo.name, lane=path.name, host='server', path=None,
                   state='OK', layout='seat', age_seconds=commit_audit.AGE,
                   last_commit_seconds=commit_audit.AGE, dirty_files=0,
                   head=self.git(path, 'rev-parse', 'HEAD').stdout.strip()[:12])
        return dict(row, **changes)

    def report(self, *rows, at=None, **changes):
        stamp = datetime.fromtimestamp(time.time() if at is None else at, timezone.utc)
        report = dict(tool='fleet-server-lanes', host='server', schemaVersion=1,
                      generatedAt=stamp.strftime('%Y-%m-%dT%H:%M:%SZ'),
                      truncated=False, totalLanes=len(rows), lanes=dict(state='OK', items=list(rows)))
        return dict(report, **changes)

    def audit(self, *rows, live=False):
        return commit_audit.audit(rows, self.code, self.lanes, live=live)

    def relay_result(self, page, more, *branches):
        payload = dict(page=page, has_more=more, branches=[
            dict(name=name, sha=sha) for name, sha in branches
        ])
        return SimpleNamespace(returncode=0, stdout=json.dumps({'structured': payload}).encode())

    def relay(self, responses):
        run_process = commit_audit.budget.run_process
        requests = []
        def dispatch(argv, **kwargs):
            if argv[1:3] != ['call', 'gr_wf_branches']:
                return run_process(argv, **kwargs)
            requests.append(json.loads(argv[-2]))
            return next(responses)
        return requests, patch.object(commit_audit.budget, 'run_process', side_effect=dispatch)

    def test_reachable_and_unpushed_without_upstream(self):
        old_main = self.checkout('reachable')
        private_lane = self.checkout('unpublished')
        private_head = self.commit(private_lane, 'private change')
        self.assertNotEqual(self.git(private_lane, 'rev-parse', '@{upstream}', check=False).returncode, 0)
        main_head = self.commit(self.repo, 'main advanced')
        self.assertEqual(self.mirror_main(), main_head)
        result = self.audit(self.row(old_main), self.row(private_lane, dirty_files=1))
        self.assertEqual(result['state'], 'checked')
        self.assertEqual(result['dirty'], 1)
        self.assertEqual(result['relations'], {'on_main': 1, 'off_main': 1})
        reachable, unpublished = result['lanes']
        self.assertEqual((reachable['head'], reachable['main'], reachable['ahead_of_main']),
                         (self.base, main_head, 0))
        self.assertEqual((unpublished['head'], unpublished['ahead_of_main']), (private_head, 1))
        self.assertNotIn('live_branch_tip', unpublished)

    def test_equivalent_squash_has_different_commit_and_matching_tree(self):
        lane = self.checkout('squashed')
        self.commit(lane, 'first change')
        tip = self.commit(lane, 'second change')
        self.git(self.repo, 'merge', '--squash', 'private-squashed')
        self.git(self.repo, 'commit', '-m', 'squashed on main')
        main = self.mirror_main()
        self.assertNotEqual(tip, main)
        result = self.audit(self.row(lane))
        self.assertEqual(result['state'], 'checked')
        self.assertEqual(result['relations'], {'tree_on_main': 1})
        self.assertEqual(result['lanes'][0]['ahead_of_main'], 2)

    def test_live_relay_finds_off_main_tip_on_later_page(self):
        lane = self.checkout('published')
        tip = self.commit(lane, 'published change')
        requests, relay = self.relay(iter([
            self.relay_result(1, True, ('main', self.base)),
            self.relay_result(2, False, ('private-published', tip)),
        ]))
        with relay:
            result = self.audit(self.row(lane), live=True)
        self.assertEqual(result['source'], 'github')
        self.assertEqual(result['state'], 'checked')
        self.assertEqual(result['relations'], {'off_main': 1})
        self.assertTrue(result['lanes'][0]['live_branch_tip'])
        self.assertEqual(requests, [dict(repo='Simple-With-Us/FixtureRepo', page=page, per_page=50)
                                    for page in (1, 2)])

    def test_remote_coverage_requires_reachability_and_complete_local_history(self):
        lane = self.checkout('feature')
        self.commit(lane, 'first change')
        row = self.row(lane)
        newer = self.checkout('newer')
        self.git(newer, 'merge', '--ff-only', 'private-feature')
        successor = self.commit(newer, 'later change')
        for extra, expected in (([], 1), ([('later', successor)], 0), ([('absent', 'f' * 40)], None)):
            _, relay = self.relay(iter([self.relay_result(1, False, ('main', self.base), *extra)]))
            with relay:
                result = self.audit(row, live=True)
            self.assertEqual(result['lanes'][0]['outside_live_branches'], expected)
            self.assertEqual(result['state'], 'partial' if expected is None else 'checked')
            self.assertEqual(result['off_main_without_live_branch'], int(expected == 1))

    def test_squash_with_unrelated_main_changes_compares_changed_paths(self):
        lane = self.checkout('paths')
        self.commit(lane, 'lane change')
        (self.repo / 'other.txt').write_text('main change')
        self.git(self.repo, 'add', 'other.txt')
        self.git(self.repo, 'commit', '-m', 'unrelated')
        self.commit(self.repo, 'lane change')
        self.mirror_main()
        self.assertEqual(self.audit(self.row(lane))['relations'], {'paths_on_main': 1})

    def test_rewritten_history_is_separate_from_lane_work_and_dirty_files(self):
        old = self.checkout('old-main')
        extra = self.checkout('local-work')
        self.commit(self.repo, 'old upstream version')
        self.git(old, 'reset', '--hard', self.mirror_main())
        self.git(extra, 'reset', '--hard', self.mirror_main())
        self.commit(extra, 'unique work')
        self.commit(self.repo, 'upstream tip')
        previous = self.mirror_main()
        self.git(self.repo, 'reset', '--hard', self.base)
        self.commit(self.repo, 'rewritten upstream version')
        self.commit(self.repo, 'upstream tip')
        counterpart = self.mirror_main()
        self.commit(self.repo, 'newer change')
        self.mirror_main()
        self.assertNotEqual(previous, counterpart)
        (old / 'private-file.txt').write_text('also dirty')
        age = commit_audit.OLD
        result = self.audit(self.row(old, age_seconds=age, last_commit_seconds=age, dirty_files=1),
                            self.row(extra, age_seconds=age))
        self.assertEqual(result['previous_main_heads'], 1)
        self.assertEqual(result['two_weeks_or_older'], 1)
        self.assertEqual(result['relations'], {'off_main': 2})
        observed, unique = result['lanes']
        self.assertEqual(observed['previous_main_tip'], previous)
        self.assertEqual(observed['matching_main_commit'], counterpart)
        self.assertEqual(observed['dirty_files'], 1)
        self.assertNotIn('previous_main_tip', unique)
        self.assertNotIn('matching_main_commit', unique)
        self.assertNotIn('private-file', json.dumps(result))

    def test_former_main_without_identical_snapshot_is_not_classified(self):
        lane = self.checkout('unmatched')
        self.commit(self.repo, 'abandoned')
        self.git(lane, 'reset', '--hard', self.mirror_main())
        self.git(self.repo, 'reset', '--hard', self.base)
        self.commit(self.repo, 'replacement')
        self.mirror_main()
        result = self.audit(self.row(lane))
        self.assertEqual(result['relations'], {'off_main': 1})
        self.assertEqual(result['previous_main_heads'], 0)

    def test_live_relay_rejects_missing_page_or_mismatched_mirror(self):
        lane = self.checkout('live-check')
        tip = self.commit(lane, 'private publication fixture')
        first = self.relay_result(1, True, ('main', self.base))
        cases = {
            'failed_page': [first, SimpleNamespace(returncode=1, stdout=b'')],
            'skipped_page': [first, self.relay_result(3, False, ('feature', tip))],
            'duplicate_branch': [first, self.relay_result(2, False, ('main', self.base))],
            'no_main': [self.relay_result(1, False, ('feature', tip))],
            'stale_mirror': [self.relay_result(1, False, ('main', tip))],
        }
        for label, responses in cases.items():
            with self.subTest(label=label):
                _, relay = self.relay(iter(responses))
                with relay:
                    result = self.audit(self.row(lane), live=True)
                self.assertEqual((result['state'], result['qualified'], result['lanes']),
                                 ('unchecked', 0, []))

    def test_changed_head_and_invalid_row_do_not_produce_evidence(self):
        moved = self.checkout('moved')
        invalid = self.checkout('invalid')
        healthy = self.checkout('healthy')
        earlier = self.row(moved)
        self.commit(moved, 'changed after inventory')
        result = self.audit(earlier, self.row(invalid, dirty_files=True), self.row(healthy),
                            self.row(healthy, age_seconds=commit_audit.AGE - 1))
        self.assertEqual((result['state'], result['expected'], result['qualified'], result['recent']),
                         ('partial', 3, 1, 1))
        self.assertEqual([row['lane'] for row in result['lanes']], ['healthy'])
        self.assertEqual(result['unverified'], [
            dict(repo=self.repo.name, lane='moved', stage='worktree'),
            dict(repo=self.repo.name, lane='invalid', stage='inventory')])
        self.assertEqual(result['unverified_by_stage'], {'inventory': 1, 'worktree': 1})

    def test_partial_report_keeps_only_safe_labels_private_and_accounts_for_every_gap(self):
        healthy = self.checkout('ready')
        missing_repo = 'Absent'
        rows = [self.row(healthy), self.row(healthy, lane='/private/path'),
                self.row(healthy, repo=missing_repo, lane='one'),
                self.row(healthy, repo=missing_repo, lane='two')]
        report = self.home / 'inventory.json'
        report.write_text(json.dumps(self.report(*rows)))
        report.chmod(0o600)
        state = self.home / 'coverage'
        state.mkdir(mode=0o700)
        with patch.object(Path, 'home', return_value=self.home):
            summary = commit_audit.server_tick(report, state)
        self.assertEqual(summary['state'], 'partial')
        self.assertEqual(summary['unverified_by_stage'], {'inventory': 1, 'repository': 2})
        self.assertNotIn('unverified', summary)
        self.assertNotIn(missing_repo, json.dumps(summary))
        snapshot = (state / 'mirror-commits.json').read_text()
        self.assertNotIn('/private/path', snapshot)
        self.assertEqual(json.loads(snapshot)['unverified'], [
            dict(stage='inventory'), dict(repo=missing_repo, lane='one', stage='repository'),
            dict(repo=missing_repo, lane='two', stage='repository')])

    def test_unqualified_inventories_stop_before_git(self):
        lane = self.checkout('inventory')
        row = self.row(lane)
        now = int(time.time())
        self.assertEqual(commit_audit.server_rows(self.report(row, at=now), now), (now, [row]))
        cases = {
            'stale': self.report(row, at=now - commit_audit.MAX_AGE - 1),
            'future': self.report(row, at=now + 1),
            'truncated': self.report(row, at=now, truncated=True),
            'duplicate': self.report(row, row, at=now),
            'wrong_host': self.report(row, at=now, host='mac'),
            'wrong_row_host': self.report(dict(row, host='mac'), at=now),
            'observed_path': self.report(dict(row, path=str(lane)), at=now),
            'missing_row': self.report(row, at=now, totalLanes=2),
            'bad_row': self.report(None, at=now),
        }
        for label, report in cases.items():
            with self.subTest(label=label), self.assertRaises(ValueError):
                commit_audit.server_rows(report, now)

    @unittest.skipUnless(sys.platform == 'linux', 'the server consumer runs on Linux')
    def test_isolated_cli_writes_private_path_free_snapshot(self):
        lane = self.checkout('local')
        report = self.home / '.local' / 'state' / 'fleet-tools' / 'server-lanes.json'
        report.parent.mkdir(parents=True)
        report.write_text(json.dumps(self.report(self.row(lane, branch='private-local'))))
        report.chmod(0o600)
        state = self.home / 'state'
        state.mkdir(mode=0o700)
        poison = self.home / 'untrusted' / 'vacuum'
        poison.mkdir(parents=True)
        (poison / '__init__.py').write_text('raise RuntimeError("untrusted import")\n')
        script = Path(__file__).with_name('hoghunter-lost-work.py')
        args = [sys.executable, '-I', '-B', str(script), '--server-lanes', '--state-dir', str(state)]
        env = dict(self.git_env, PYTHONPATH=str(poison.parent), GIT_DIR=str(poison))
        def invoke():
            return subprocess.run(args, cwd=poison.parent, env=env, capture_output=True,
                                  text=True, timeout=8)
        run = invoke()
        self.assertEqual(run.returncode, 0, run.stderr)
        summary = json.loads(run.stdout)
        self.assertEqual(summary['state'], 'checked')
        self.assertNotIn('lanes', summary)
        snapshot = state / 'mirror-commits.json'
        original = snapshot.read_text()
        self.assertEqual(snapshot.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(original)['lanes'][0]['head'], self.base)
        for private in (str(self.home), 'private-local', 'private-file.txt'):
            self.assertNotIn(private, original + run.stdout)
        report.chmod(0o644)
        rejected = invoke()
        self.assertEqual(rejected.returncode, 2)
        self.assertEqual(json.loads(rejected.stdout), {'state': 'unchecked'})
        report.chmod(0o600)
        state.chmod(0o755)
        rejected = invoke()
        self.assertEqual(rejected.returncode, 2)
        self.assertEqual(json.loads(rejected.stdout), {'state': 'unchecked'})
        self.assertEqual(snapshot.read_text(), original)


class BranchRecoveryTests(unittest.TestCase):
    def setUp(self):
        from vacuum import branch_audit as ba
        self.ba = ba
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.root = Path(d.name).resolve()
        self.code = self.root / 'mirrors'
        self.repo = self.code / 'Example'
        self.repo.mkdir(parents=True)
        self.state = self.root / 'state'
        self.state.mkdir(mode=0o700)
        self.branch = 'codex/abc-42-restore'
        self.ref = 'refs/heads/' + self.branch
        self.git('init', '-b', 'main')
        self.git('config', 'user.name', 'Test')
        self.git('config', 'user.email', 'test@example.invalid')
        self.git('remote', 'add', 'origin', 'https://github.com/Simple-With-Us/Example.git')
        self.base = self.commit('base')
        self.git('switch', '-c', self.branch)
        self.first = self.commit('one')
        self.tip = self.commit('two')
        self.git('switch', 'main')
        self.git('merge', '--squash', self.branch)
        self.git('commit', '-m', 'ABC-42 Fix Example (#10)')
        self.squash = self.git('rev-parse', 'HEAD')
        self.main = self.commit('later')
        self.git('update-ref', ba.MAIN, self.main)
        self.now = int(time.time()) + 1
        self.receipts = self.state / 'merges'
        self.receipts.mkdir(mode=0o700)
        self.record = ba.receipt_file(self.receipts, self.repo.name, self.branch, self.tip)
        lw._save(self.record, dict(repo=self.repo.name, branch=self.branch, local_head=self.tip,
                                   head_sha=self.tip, base_sha=self.base, base_ref='main', pr=10,
                                   merged_at=datetime.fromtimestamp(self.now, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')))

    def git(self, *args):
        return subprocess.check_output(['/usr/bin/git', '-C', str(self.repo), *args],
                                       env={'HOME': str(self.root), 'PATH': os.defpath},
                                       stderr=subprocess.DEVNULL, text=True).strip()

    def commit(self, value):
        (self.repo / 'file').write_text(value)
        self.git('add', 'file')
        self.git('commit', '-m', value)
        return self.git('rev-parse', 'HEAD')

    def archive(self):
        return self.ba.archive(self.repo, self.branch, self.tip, self.main, self.squash,
                               self.now, self.receipts)

    def test_squash_after_later_edits_survives_gc_and_restores_exact_history(self):
        self.git('worktree', 'add', '--detach', str(self.root / 'sibling'), self.main)
        self.git('worktree', 'add', '-b', 'other', str(self.root / 'second'), self.main)
        self.git('pack-refs', '--all')
        saved = self.archive()
        self.assertNotIn(self.branch, self.git('branch', '--list'))
        self.git('reflog', 'expire', '--expire=now', '--all')
        self.git('gc', '--prune=now')
        self.git('branch', self.branch, saved)
        self.assertEqual(self.git('rev-parse', self.ref), self.tip)
        self.assertEqual(self.git('rev-parse', self.ref + '^'), self.first)
        self.assertEqual(self.git('rev-parse', 'HEAD'), self.main)

    def test_partial_clone_with_complete_branch_history_survives_gc(self):
        self.git('config', 'remote.origin.promisor', 'true')
        self.git('config', 'remote.origin.partialclonefilter', 'blob:none')
        saved = self.archive()
        self.git('reflog', 'expire', '--expire=now', '--all')
        self.git('gc', '--prune=now')
        self.assertEqual(self.git('show', saved + '^:file'), 'one')
        self.assertEqual(self.git('show', saved + ':file'), 'two')

    def test_partial_clone_missing_intermediate_blob_keeps_branch(self):
        self.git('config', 'remote.origin.promisor', 'true')
        self.git('config', 'remote.origin.partialclonefilter', 'blob:none')
        blob = self.git('rev-parse', self.first + ':file')
        (self.repo / '.git/objects' / blob[:2] / blob[2:]).unlink()
        with self.assertRaises(ValueError):
            self.archive()
        self.assertEqual(self.git('rev-parse', self.ref), self.tip)
        self.assertFalse(self.git('for-each-ref', self.ba.ARCHIVE))

    def test_shallow_history_is_held_even_if_tip_matches(self):
        (self.repo / '.git/shallow').write_text(self.base + '\n')
        with self.assertRaises(ValueError):
            self.archive()
        self.assertEqual(self.git('rev-parse', self.ref), self.tip)

    def test_inventory_includes_unattached_and_duplicate_unpublished_work(self):
        self.git('switch', '-c', 'peer/unpublished')
        new = self.commit('pending')
        self.git('branch', 'other/same-change')
        self.git('switch', 'main')
        result = self.ba.tick(self.code, self.state)
        self.assertEqual(result['unattached_review'], 2)
        self.assertNotIn('unpublished', json.dumps(result))
        snapshot = self.state / 'branches.json'
        self.assertEqual(snapshot.stat().st_mode & 0o777, 0o600)
        branches = json.loads(snapshot.read_text())['repos'][0]['branches']
        self.assertEqual(sum(r['head'] == new for r in branches), 2)
        self.assertEqual(sum('same_tree_as' in r for r in branches), 1)
        self.assertEqual(self.git('rev-parse', self.ref), self.tip)
        self.assertEqual(self.ba.find_task(self.state, 'ABC-42')['matches'][0]['head'], self.tip)
        self.assertFalse(self.ba.find_task(self.state, 'ABC-4')['matches'])
        with patch.object(self.ba.time, 'time', return_value=self.now + 7200), self.assertRaises(ValueError):
            self.ba.find_task(self.state, 'abc-42')

    def test_schedule_requires_two_observations_and_age(self):
        start = self.now + self.ba.OLD
        first = self.ba.report(self.code, {}, start, True)
        self.assertEqual(first['archived'], 0)
        self.assertEqual(self.ba.report(self.code, first, start + 1, True)['archived'], 0)
        self.assertEqual(self.ba.report(self.code, first, start + 4000, True)['archived'], 0)
        self.assertEqual(self.ba.report(self.code, first, start + 900, False)['archived'], 0)
        self.assertEqual(self.ba.report(self.code, first, start + 900, True)['archived'], 0)
        self.assertEqual(self.ba.report(self.code, first, start + 900, True, self.receipts)['archived'], 1)

    def test_recent_reflog_or_unmatched_task_is_held(self):
        with self.assertRaises(ValueError):
            self.ba.archive(self.repo, self.branch, self.tip, self.main, self.squash, self.now - 86400, self.receipts)
        self.git('branch', '-m', self.branch, 'codex/abc-43-other')
        with self.assertRaises(ValueError):
            self.ba.archive(self.repo, 'codex/abc-43-other', self.tip, self.main, self.squash, self.now, self.receipts)

    def test_incomplete_or_wrong_receipt_cannot_retire(self):
        record = lw.read_private(self.record)
        for field, value in (('head_sha', self.main), ('local_head', self.main), ('base_sha', self.main),
                             ('pr', 9), ('branch', 'other'), ('repo', 'Other'), ('base_ref', 'develop'),
                             ('merged_at', None)):
            with self.subTest(field=field):
                lw._save(self.record, {**record, field: value})
                with self.assertRaises(ValueError):
                    self.archive()
                self.assertEqual(self.git('rev-parse', self.ref), self.tip)
        self.record.unlink()
        with self.assertRaises(FileNotFoundError):
            self.archive()

    def test_lock_contention_and_interrupted_pin(self):
        import fcntl
        with (self.repo / '.git/fleet-lane-new.flock').open('w') as stream:
            fcntl.flock(stream, fcntl.LOCK_EX)
            with self.assertRaises(BlockingIOError):
                self.archive()
        saved = self.ba.ARCHIVE + self.tip + '/' + self.branch
        self.git('update-ref', saved, self.tip)
        self.assertEqual(self.archive(), saved)

    def test_concurrent_checkout_aborts_before_commit(self):
        tx = self.ba.transaction
        def intervene(path, commands, validate=None):
            if validate:
                self.git('switch', self.branch)
            return tx(path, commands, validate)
        with patch.object(self.ba, 'transaction', side_effect=intervene), self.assertRaises(ValueError):
            self.archive()
        self.assertEqual(self.git('rev-parse', self.ref), self.tip)

    def test_distinct_api_head_requires_the_exact_tree(self):
        record = lw.read_private(self.record)
        record['head_sha'] = self.git('commit-tree', self.tip + '^{tree}', '-p', self.base, '-m', 'published')
        lw._save(self.record, record)
        saved = self.archive()
        self.assertEqual(self.git('rev-parse', saved), self.tip)

    def test_checked_out_or_rebasing_worktree_kept(self):
        self.git('worktree', 'add', str(self.root / 'sibling'), self.branch)
        with self.assertRaises(ValueError):
            self.archive()
        self.assertEqual(self.git('rev-parse', self.ref), self.tip)
        self.git('worktree', 'remove', str(self.root / 'sibling'))
        (self.repo / '.git/rebase-merge').mkdir()
        (self.repo / '.git/rebase-merge/head-name').write_text(self.ref)
        with self.assertRaises(ValueError):
            self.archive()

    def test_tracking_branch_is_held(self):
        self.git('update-ref', 'refs/remotes/origin/' + self.branch, self.tip)
        with self.assertRaises(ValueError):
            self.archive()
        self.assertEqual(self.git('rev-parse', self.ref), self.tip)

    def test_reset_with_reflog_only_work_is_held(self):
        self.git('switch', self.branch)
        displaced = self.commit('never published')
        self.git('reset', '--hard', self.tip)
        self.git('switch', 'main')
        with self.assertRaises(ValueError):
            self.archive()
        self.assertIn(displaced, self.git('log', '-g', '--format=%H', self.ref))

    def test_compare_and_swap_preserves_new_commit_after_pin(self):
        tx = self.ba.transaction
        def change(path, commands, validate=None):
            if commands[0].startswith('verify refs/hoghunter/'):
                self.git('update-ref', self.ref, self.main, self.tip)
            return tx(path, commands, validate)
        with patch.object(self.ba, 'transaction', side_effect=change), self.assertRaises(ValueError):
            self.archive()
        self.assertEqual(self.git('rev-parse', self.ref), self.main)
        self.assertEqual(self.git('rev-parse', self.ba.ARCHIVE + self.tip + '/' + self.branch), self.tip)

    def test_new_symbolic_ref_cannot_redirect_removal(self):
        self.git('branch', 'keep', self.tip)
        tx = self.ba.transaction
        def swap(path, commands, validate=None):
            if commands[0].startswith('verify refs/hoghunter/'):
                self.git('symbolic-ref', self.ref, 'refs/heads/keep')
            return tx(path, commands, validate)
        with patch.object(self.ba, 'transaction', side_effect=swap):
            try:
                self.archive()
            except ValueError:
                pass
        self.assertEqual(self.git('rev-parse', 'keep'), self.tip)
        self.assertEqual(self.git('symbolic-ref', self.ref), 'refs/heads/keep')

    def test_wrong_origin_unsafe_state_and_moved_main_are_refused(self):
        self.state.chmod(0o755)
        with self.assertRaises(ValueError):
            self.ba.tick(self.code, self.state, True)
        self.git('update-ref', self.ba.MAIN, self.squash)
        with self.assertRaises(ValueError):
            self.archive()
        self.git('remote', 'set-url', 'origin', 'https://example.invalid/Example.git')
        self.assertEqual(self.ba.report(self.code, {}, self.now)['unavailable'], ['Example'])
        self.assertEqual(self.git('rev-parse', self.ref), self.tip)


if __name__ == '__main__':
    unittest.main()
