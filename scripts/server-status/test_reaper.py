import importlib.util
import io
import json
import os
from pathlib import Path
import pwd
import shutil
import signal
import subprocess
import contextlib
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('reaper', Path(__file__).with_name('reaper.py'))
reaper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reaper)

BOOT = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
HZ = os.sysconf('SC_CLK_TCK')
UPTIME = 500000.0
NOW = 1_800_000_000.0
ME = pwd.getpwuid(os.getuid()).pw_name


class FakeHost:
    def __init__(self, root):
        self.root = root
        self.proc = root / 'proc'
        (self.proc / 'sys/kernel/random').mkdir(parents=True)
        (self.proc / 'sys/kernel/random/boot_id').write_text(BOOT)
        (self.proc / 'uptime').write_text(f'{UPTIME} 1000.0\n')
        (self.proc / 'net').mkdir()
        self.tcp = []
        self.write_tcp()
        self.lanes = root / 'lanes'
        self.home = root / 'home'
        self.home.mkdir()
        self.temp = root / 'tmp'
        self.temp.mkdir()

    def write_tcp(self):
        header = '  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n'
        rows = ''.join(f'   0: 0100007F:1F90 0100007F:D431 {state} 00000000:00000000 00:00000000 00000000  1000        0 {inode} 1\n'
                       for inode, state in self.tcp)
        (self.proc / 'net/tcp').write_text(header + rows)
        (self.proc / 'net/tcp6').write_text(header)

    def add(self, pid, name='node', exe=None, ppid=1, age_hours=48, ticks=0, cwd=None, tty=0,
            cgroup='0::/user.slice/user-1000.slice/session-5.scope', sockets=()):
        path = self.proc / str(pid)
        path.mkdir()
        start = int((UPTIME - age_hours * 3600) * HZ)
        tail = ['0'] * 40
        tail[0], tail[1], tail[4] = 'S', str(ppid), str(tty)
        tail[11], tail[12], tail[19] = str(ticks), '0', str(start)
        (path / 'stat').write_text(f'{pid} ({name}) ' + ' '.join(tail))
        (path / 'comm').write_text(name)
        (path / 'cgroup').write_text(cgroup + '\n')
        (path / 'status').write_text('VmRSS:\t102400 kB\nVmSwap:\t51200 kB\n')
        (path / 'exe').symlink_to('/usr/bin/' + (exe or name))
        (path / 'cwd').symlink_to(str(cwd or self.home))
        (path / 'fd').mkdir()
        for i, inode in enumerate(sockets):
            (path / 'fd' / str(i + 3)).symlink_to(f'socket:[{inode}]')
        return start

    def lane(self, repo='Clutch', name='minimax-fix'):
        lane = self.lanes / repo / name
        (lane / 'src').mkdir(parents=True, exist_ok=True)
        return lane


class ReaperTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.host = FakeHost(Path(temp.name).resolve())
        self.mainpids = {}

    def fake_run(self, argv, timeout=5, **_):
        unit = argv[-1]
        value = str(self.mainpids.get(unit, 0))
        return subprocess.CompletedProcess(argv, 0, value + '\n', '')

    def survey(self, previous=None, now=NOW):
        return reaper.survey(proc=self.host.proc, owners=(ME,), previous=previous, now=now, run=self.fake_run,
                             lanes_root=self.host.lanes, temp_roots=(self.host.temp,), ancestors=set(),
                             home_of=lambda owner: self.host.home)

    def twice(self, ticks_later=None, gap=3600):
        """Observe, then observe again `gap` seconds later; returns the second survey."""
        _, first, _ = self.survey(now=NOW - gap)
        if ticks_later is not None:
            for key in first:
                first[key]['ticks'] -= ticks_later
        return self.survey(previous=first, now=NOW)

    def classes(self, result):
        return {c['pid']: c['class'] for c in result[0]}

    # --- deleted-cwd ---
    def test_an_orphan_whose_folder_was_deleted_is_stopped_on_the_second_observation(self):
        self.host.add(101, cwd=str(self.host.root / 'gone-lane') + ' (deleted)', age_hours=5)
        self.assertEqual(self.classes(self.twice()), {101: 'deleted-cwd'})

    def test_a_first_observation_never_stops_anything(self):
        self.host.add(101, cwd=str(self.host.root / 'gone') + ' (deleted)', age_hours=5)
        candidates, observations, summary = self.survey()
        self.assertEqual(candidates, [])
        self.assertEqual(summary['first_seen'], 1)
        self.assertEqual(len(observations), 1)

    def test_observations_closer_than_the_gap_do_not_count(self):
        self.host.add(101, cwd=str(self.host.root / 'gone') + ' (deleted)', age_hours=5)
        self.assertEqual(self.twice(gap=600)[0], [])

    def test_a_young_orphan_in_a_deleted_folder_waits(self):
        self.host.add(101, cwd=str(self.host.root / 'gone') + ' (deleted)', age_hours=0.5)
        self.assertEqual(self.twice()[0], [])

    # --- idle-lane ---
    def test_an_idle_orphaned_lane_server_is_stopped(self):
        lane = self.host.lane()
        self.host.add(201, cwd=lane / 'src', age_hours=26, ticks=500)
        result = self.twice(ticks_later=0)
        self.assertEqual(self.classes(result), {201: 'idle-lane'})
        self.assertEqual(result[0][0]['lane'], 'minimax-fix')

    def test_a_lane_orphan_that_used_cpu_is_not_idle(self):
        lane = self.host.lane()
        self.host.add(201, cwd=lane, age_hours=26, ticks=5000)
        self.assertEqual(self.twice(ticks_later=10 * HZ)[0], [])

    def test_a_lane_orphan_with_an_established_connection_stays(self):
        lane = self.host.lane()
        self.host.tcp = [('777', '01')]
        self.host.write_tcp()
        self.host.add(201, cwd=lane, age_hours=26, sockets=('777',))
        self.assertEqual(self.twice()[0], [])

    def test_a_listening_socket_alone_does_not_protect(self):
        lane = self.host.lane()
        self.host.tcp = [('778', '0A')]
        self.host.write_tcp()
        self.host.add(201, cwd=lane, age_hours=26, sockets=('778',))
        self.assertEqual(self.classes(self.twice()), {201: 'idle-lane'})

    def test_a_lane_someone_is_still_working_in_is_left_alone(self):
        lane = self.host.lane()
        self.host.add(201, cwd=lane, age_hours=26)
        self.host.add(300, name='bash', ppid=299, cwd=lane / 'src', age_hours=1)
        self.assertEqual(self.twice()[0], [])

    def test_a_young_lane_orphan_waits(self):
        self.host.add(201, cwd=self.host.lane(), age_hours=6)
        self.assertEqual(self.twice()[0], [])

    def test_the_lanes_root_and_repo_folders_are_not_lanes(self):
        (self.host.lanes / 'Clutch').mkdir(parents=True)
        self.host.add(201, cwd=self.host.lanes, age_hours=26)
        self.host.add(202, cwd=self.host.lanes / 'Clutch', age_hours=26)
        self.assertEqual(self.twice()[0], [])

    def test_a_keep_marker_in_the_lane_protects(self):
        lane = self.host.lane()
        (lane / '.Janitor-Keep').write_text('')
        self.host.add(201, cwd=lane / 'src', age_hours=26)
        self.assertEqual(self.twice()[0], [])

    # --- runaway ---
    def test_an_orphaned_interpreter_spinning_a_core_for_a_day_is_stopped(self):
        age = 30
        self.host.add(401, name='python3', exe='python3.14', age_hours=age, ticks=int(age * 3600 * HZ * 0.97))
        self.assertEqual(self.classes(self.twice(ticks_later=int(3600 * HZ * 0.98))), {401: 'runaway'})

    def test_a_spinning_binary_that_is_not_an_interpreter_stays(self):
        age = 30
        self.host.add(401, name='ffmpeg', age_hours=age, ticks=int(age * 3600 * HZ))
        self.assertEqual(self.twice(ticks_later=3600 * HZ)[0], [])

    def test_a_spinning_interpreter_younger_than_a_day_stays(self):
        self.host.add(401, name='node', age_hours=10, ticks=int(10 * 3600 * HZ))
        self.assertEqual(self.twice(ticks_later=3600 * HZ)[0], [])

    def test_a_runaway_that_calmed_down_stays(self):
        age = 30
        self.host.add(401, name='node', age_hours=age, ticks=int(age * 3600 * HZ))
        self.assertEqual(self.twice(ticks_later=60 * HZ)[0], [])

    def test_a_runaway_outside_home_lanes_and_temp_stays(self):
        age = 30
        self.host.add(401, name='node', age_hours=age, ticks=int(age * 3600 * HZ), cwd=self.host.root / 'srv')
        self.assertEqual(self.twice(ticks_later=3600 * HZ)[0], [])

    # --- protections ---
    def test_system_services_and_containers_are_never_touched(self):
        lane = self.host.lane()
        self.host.add(501, cwd=lane, age_hours=26, cgroup='0::/system.slice/botfleet-server.service')
        self.host.add(502, cwd=lane, age_hours=26, cgroup='0::/system.slice/docker-abc.scope')
        result = self.twice()
        self.assertEqual(result[0], [])
        self.assertEqual(result[2]['protected'], 2)

    def test_the_main_process_of_a_user_unit_is_never_touched(self):
        lane = self.host.lane()
        unit = 'com.example.agent.service'
        self.mainpids[unit] = 601
        self.host.add(601, cwd=lane, age_hours=26, cgroup='0::/user.slice/user-1000.slice/user@1000.service/app.slice/' + unit)
        self.host.add(602, cwd=lane, age_hours=26, cgroup='0::/user.slice/user-1000.slice/user@1000.service/app.slice/' + unit)
        self.assertEqual(self.classes(self.twice()), {602: 'idle-lane'})

    def test_an_unknown_unit_main_pid_fails_closed(self):
        unit = 'com.example.unknown.service'
        self.mainpids[unit] = 'x'
        self.host.add(603, cwd=self.host.lane(), age_hours=26, cgroup='0::/user.slice/user@1000.service/app.slice/' + unit)
        self.assertEqual(self.twice()[0], [])

    def test_terminal_sessions_and_session_keepers_are_never_touched(self):
        lane = self.host.lane()
        self.host.add(701, cwd=lane, age_hours=26, tty=34816)
        self.host.add(702, name='tmux: server', exe='tmux', cwd=lane, age_hours=26)
        self.host.add(703, name='postgres', cwd=lane, age_hours=26)
        self.assertEqual(self.twice()[0], [])

    def test_parented_processes_are_not_orphans(self):
        self.host.add(801, ppid=800, cwd=str(self.host.root / 'gone') + ' (deleted)', age_hours=5)
        self.assertEqual(self.twice()[2]['orphans'], 0)

    def test_children_of_the_user_manager_count_as_orphans(self):
        self.host.add(900, name='systemd', age_hours=100)
        self.host.add(901, ppid=900, cwd=str(self.host.root / 'gone') + ' (deleted)', age_hours=5,
                      cgroup='0::/user.slice/user@1000.service/app.slice/tmux-spawn-1.scope')
        self.assertEqual(self.classes(self.twice()), {901: 'deleted-cwd'})

    def test_a_reused_pid_is_a_new_process(self):
        self.host.add(101, cwd=str(self.host.root / 'gone') + ' (deleted)', age_hours=5)
        _, first, _ = self.survey(now=NOW - 3600)
        renamed = {k.rsplit(':', 1)[0] + ':12345': v for k, v in first.items()}
        candidates, _, summary = self.survey(previous=renamed, now=NOW)
        self.assertEqual(candidates, [])
        self.assertEqual(summary['first_seen'], 1)

    # --- stopping ---
    def target(self):
        start = self.host.add(101, cwd=str(self.host.root / 'gone') + ' (deleted)', age_hours=5)
        return {'pid': 101, 'start_time': start, 'boot_id': BOOT, 'name': 'node'}

    def test_stop_sends_term_and_is_done_when_the_process_exits(self):
        target, sent = self.target(), []
        def send(fd, sig, *_):
            sent.append(sig)
            shutil.rmtree(self.host.proc / '101')
        result = reaper.stop(target, proc=self.host.proc, owners=(ME,), pidfd_open=lambda *_: 9,
                             send=send, close=lambda fd: None, sleep=lambda s: None)
        self.assertEqual((result, sent), ({'ok': True, 'signal': 'TERM'}, [signal.SIGTERM]))

    def test_stop_escalates_to_kill_after_the_grace_period(self):
        target, sent = self.target(), []
        result = reaper.stop(target, proc=self.host.proc, owners=(ME,), pidfd_open=lambda *_: 9,
                             send=lambda fd, sig, *_: sent.append(sig), close=lambda fd: None, sleep=lambda s: None)
        self.assertEqual((result, sent), ({'ok': True, 'signal': 'KILL'}, [signal.SIGTERM, signal.SIGKILL]))

    def test_a_changed_identity_is_never_signalled(self):
        target, sent = self.target(), []
        target['start_time'] += 1
        result = reaper.stop(target, proc=self.host.proc, owners=(ME,), pidfd_open=lambda *_: 9,
                             send=lambda fd, sig, *_: sent.append(sig), close=lambda fd: None, sleep=lambda s: None)
        self.assertEqual(sent, [])
        self.assertIsNone(result['signal'])

    def test_a_target_that_exits_before_its_signal_does_not_end_the_batch(self):
        first = self.target()
        start = self.host.add(102, cwd=str(self.host.root / 'gone2') + ' (deleted)', age_hours=5)
        second = {'pid': 102, 'start_time': start, 'boot_id': BOOT, 'name': 'node'}
        sent = []
        def opener(pid, flags):
            if pid == 101:
                raise ProcessLookupError(3, 'No such process')
            return 9
        def send(fd, sig, *_):
            sent.append(sig)
            shutil.rmtree(self.host.proc / '102')
        outcomes = reaper.stop_batch([first, second], proc=self.host.proc, owners=(ME,), pidfd_open=opener,
                                     send=send, close=lambda fd: None, sleep=lambda s: None)
        self.assertEqual(outcomes[0]['ok'], True)
        self.assertIsNone(outcomes[0]['signal'])
        self.assertEqual(outcomes[1], {'ok': True, 'signal': 'TERM'})
        self.assertEqual(sent, [signal.SIGTERM])

    def test_a_batch_shares_one_grace_period(self):
        targets = []
        for pid in range(110, 150):
            start = self.host.add(pid, cwd=str(self.host.root / f'g{pid}') + ' (deleted)', age_hours=5)
            targets.append({'pid': pid, 'start_time': start, 'boot_id': BOOT, 'name': 'node'})
        sleeps, sent = [], []
        outcomes = reaper.stop_batch(targets, proc=self.host.proc, owners=(ME,), pidfd_open=lambda *_: 9,
                                     send=lambda fd, sig, *_: sent.append(sig), close=lambda fd: None,
                                     sleep=sleeps.append, grace=10.0)
        self.assertEqual(sum(sleeps), 10.0, '40 stubborn targets wait one grace period, not forty')
        self.assertEqual(sent.count(signal.SIGTERM), 40)
        self.assertEqual(sent.count(signal.SIGKILL), 40)
        self.assertTrue(all(o == {'ok': True, 'signal': 'KILL'} for o in outcomes))

    def test_an_unreadable_identity_is_neither_signalled_nor_a_success(self):
        target, sent = self.target(), []
        (self.host.proc / 'sys/kernel/random/boot_id').write_text('garbage')
        result = reaper.stop(target, proc=self.host.proc, owners=(ME,), pidfd_open=lambda *_: 9,
                             send=lambda fd, sig, *_: sent.append(sig), close=lambda fd: None, sleep=lambda s: None)
        self.assertEqual(sent, [])
        self.assertFalse(result['ok'])
        self.assertIn('unverifiable', result['reason'])

    def test_an_identity_that_turns_unreadable_after_term_is_not_counted_as_stopped(self):
        target, sent = self.target(), []
        def send(fd, sig, *_):
            sent.append(sig)
            (self.host.proc / '101' / 'stat').write_text('unparseable')
        result = reaper.stop(target, proc=self.host.proc, owners=(ME,), pidfd_open=lambda *_: 9,
                             send=send, close=lambda fd: None, sleep=lambda s: None)
        self.assertEqual(sent, [signal.SIGTERM])
        self.assertFalse(result['ok'])
        self.assertIn('unverifiable', result['reason'])

    def test_an_unexpected_signal_error_is_recorded_not_raised(self):
        target = self.target()
        def opener(pid, flags):
            raise PermissionError(1, 'Operation not permitted')
        result = reaper.stop(target, proc=self.host.proc, owners=(ME,), pidfd_open=opener,
                             send=lambda *_: None, close=lambda fd: None, sleep=lambda s: None)
        self.assertEqual(result, {'ok': False, 'reason': 'error:PermissionError'})

    # --- main ---
    def run_main(self, argv, candidates=(), stop_result=None):
        state = self.host.root / 'state'
        audits, stops = [], []
        def survey_fn(proc, previous):
            return list(candidates), {'k': {'at': NOW, 'ticks': 1}}, {'orphans': len(candidates)}
        def stop_fn(targets, proc):
            if isinstance(stop_result, Exception):
                raise stop_result
            stops.extend(t['pid'] for t in targets)
            return [stop_result or {'ok': True, 'signal': 'TERM'} for _ in targets]
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = reaper.main(argv, proc=self.host.proc, state_dir=state, audit_fn=audits.append,
                               lock_path=self.host.root / 'lock', require_root=lambda: True,
                               stop_fn=stop_fn, survey_fn=survey_fn)
        return code, json.loads(out.getvalue()), audits, stops, state

    def test_run_without_confirm_is_refused(self):
        code, result, audits, stops, _ = self.run_main(['run'])
        self.assertEqual((code, result['ok'], audits, stops), (1, False, [], []))

    def test_scan_and_dry_run_write_nothing_and_stop_nothing(self):
        cand = [{'pid': 5, 'start_time': 1, 'boot_id': BOOT, 'name': 'node', 'class': 'idle-lane'}]
        for argv in (['scan'], ['run', '--dry-run'], []):
            code, result, audits, stops, state = self.run_main(argv, cand)
            self.assertEqual((code, audits, stops), (0, [], []))
            self.assertEqual(result['would_stop'], cand)
            self.assertFalse((state / 'observations.json').exists())

    def test_a_confirmed_run_saves_observations_and_audits_each_stop(self):
        cand = [{'pid': 5, 'start_time': 1, 'boot_id': BOOT, 'name': 'node', 'class': 'idle-lane',
                 'resident_bytes': 1000, 'swap_bytes': 24}]
        code, result, audits, stops, state = self.run_main(['run', '--confirm'], cand)
        self.assertEqual((code, stops), (0, [5]))
        self.assertEqual([a['event'] for a in audits], ['stop-started', 'stop-finished'])
        self.assertEqual(result['freed_memory_bytes'], 1024)
        self.assertEqual(json.loads((state / 'observations.json').read_text()), {'k': {'at': NOW, 'ticks': 1}})
        self.assertEqual(oct((state / 'observations.json').stat().st_mode & 0o777), '0o600')

    def test_a_failing_stop_still_pairs_every_audit_record(self):
        cand = [{'pid': p, 'start_time': 1, 'boot_id': BOOT, 'name': 'node', 'class': 'idle-lane'} for p in (5, 6)]
        code, result, audits, _, _ = self.run_main(['run', '--confirm'], cand, stop_result=OSError('boom'))
        self.assertEqual(code, 0)
        self.assertEqual([a['event'] for a in audits], ['stop-started'] * 2 + ['stop-finished'] * 2)
        self.assertTrue(all(not s['ok'] for s in result['stopped']))

    def test_non_root_is_refused(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = reaper.main(['scan'], require_root=lambda: False)
        self.assertEqual(code, 1)

    def test_the_reaper_never_reads_argv_or_environments(self):
        source = Path(reaper.__file__).read_text()
        for forbidden in ("'cmdline'", '"cmdline"', "'environ'", '"environ"', '/cmdline', '/environ'):
            self.assertNotIn(forbidden, source)


if __name__ == '__main__':
    unittest.main()
