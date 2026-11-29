#!/usr/bin/env python3
"""Hourly reaper for orphaned agent and test processes on the server.

Positive identification only, never a refuse-list:  a process is stopped only when it is an
orphan (its parent is gone, so it was reparented to init or to its owner's systemd --user
manager), belongs to one of REAP_OWNERS, is not part of a system service, a container or a
protected unit, is not the main process of its own unit, has no terminal, and matches one of
three classes on two observations at least OBSERVE_GAP apart:

  deleted-cwd   its working folder was deleted (a removed lane or temp folder), age >= 1 hour
  idle-lane     its working folder is inside a lane, it used no CPU between the observations,
                it has no established TCP connection, nothing that is not an orphan is still
                working in that lane, and it is at least 12 hours old
  runaway       an interpreter (python, node, deno, bun, ruby, perl) at least 24 hours old,
                averaging at least 0.8 of a core over its life and between the observations,
                with no established TCP connection, working under the owner's home, a lane
                or a temp root

A `.janitor-keep` marker (any case) in the working folder or a parent protects a process.
Like control.py this never reads argv or environments.  Signals go through pidfd with the
identity re-checked, SIGTERM first and SIGKILL only after a grace period, and every stop is
written to a root-only audit before and after.  The first run after a deploy only observes.
"""
import argparse
import contextlib
import datetime
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import re
import signal
import stat
import sys
import tempfile
import time

_spec = importlib.util.spec_from_file_location('hoghunter_control', Path(__file__).resolve().with_name('control.py'))
control = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(control)

REAP_OWNERS = ('jay',)
LANES_ROOT = Path('/mnt/fleet-extra/apps/lanes')
TEMP_ROOTS = (Path('/tmp'), Path('/var/tmp'), Path('/mnt/fleet-extra/agent-cache/tmp'))
STATE_DIR = Path('/var/lib/hoghunter/reaper')
AUDIT_LOG = Path('/var/log/hoghunter-reaper.jsonl')
LOCK_PATH = Path('/run/hoghunter-reaper.lock')
# On top of control.PROTECTED_NAMES:  session keepers an orphaned owner process legitimately is.
KEEP_NAMES = {'tmux', 'tmux: server', 'screen', 'SCREEN', 'ssh-agent', 'gpg-agent', 'dbus-daemon',
              'mosh-server', 'pipewire', 'wireplumber', '(sd-pam)'}
INTERPRETER = re.compile(r'^(python[0-9.]*|node|nodejs|deno|bun|ruby|perl)$')
OBSERVE_GAP = 45 * 60
DELETED_CWD_MIN_AGE = 3600
IDLE_LANE_MIN_AGE = 12 * 3600
IDLE_MAX_CPU_SECONDS = 1.0
RUNAWAY_MIN_AGE = 24 * 3600
RUNAWAY_MIN_CORES = 0.8
TERM_GRACE = 10.0
MAX_PROCESSES = 10000
MAX_STOPS_PER_RUN = 200
TCP_ESTABLISHED = '01'


def stat_fields(pid, proc):
    """control.process_stat_fields plus the controlling terminal."""
    fields = control.process_stat_fields(pid, proc)
    if fields is None:
        return None
    try:
        raw = control.read_text(proc / str(pid) / 'stat')
        fields['tty_nr'] = int(raw[raw.rindex(')') + 2:].split()[4])
    except (OSError, ValueError, IndexError):
        return None
    return fields


def uptime_seconds(proc):
    try:
        return float(control.read_text(proc / 'uptime', 256).split()[0])
    except (OSError, ValueError, IndexError):
        return None


def cgroup_path(pid, proc):
    try:
        lines = control.read_text(proc / str(pid) / 'cgroup').splitlines()
    except (OSError, ValueError):
        return None
    paths = [line.split(':', 2)[-1] for line in lines if line.startswith('0::')]
    return paths[0] if paths else (lines[0].split(':', 2)[-1] if lines else None)


def working_folder(pid, proc):
    """(path, deleted) for the process's cwd, or (None, False) when unreadable."""
    try:
        target = os.readlink(proc / str(pid) / 'cwd')
    except OSError:
        return None, False
    if target.endswith(' (deleted)'):
        return target[:-len(' (deleted)')], True
    return target, False


def lane_of(path, lanes_root=LANES_ROOT):
    """The lane folder (lanes/<Repo>/<lane>) a path is inside, or None."""
    try:
        rel = Path(path).relative_to(lanes_root)
    except ValueError:
        return None
    parts = rel.parts
    if len(parts) < 2 or parts[0].startswith(('.', '_')):
        return None
    return lanes_root / parts[0] / parts[1]


def kept(path, stop_at=Path('/')):
    """True when a `.janitor-keep` marker (any case) sits in path or any parent."""
    current = Path(path)
    for _ in range(64):
        try:
            if any(name.casefold() == '.janitor-keep' for name in os.listdir(current)):
                return True
        except OSError:
            pass
        if current == stop_at or current.parent == current:
            return False
        current = current.parent
    return True


def socket_inodes(pid, proc, limit=4096):
    inodes = set()
    try:
        with os.scandir(proc / str(pid) / 'fd') as entries:
            for i, entry in enumerate(entries):
                if i >= limit:
                    return None
                try:
                    target = os.readlink(entry.path)
                except OSError:
                    continue
                match = re.fullmatch(r'socket:\[(\d+)\]', target)
                if match:
                    inodes.add(match.group(1))
    except OSError:
        return None
    return inodes


def established_inodes(proc):
    """Inodes of every ESTABLISHED TCP socket on the host (v4 and v6)."""
    found = set()
    for name in ('net/tcp', 'net/tcp6'):
        try:
            lines = control.read_text(proc / name, 32 * 1024 * 1024).splitlines()[1:]
        except (OSError, ValueError):
            return None
        for line in lines:
            parts = line.split()
            if len(parts) > 9 and parts[3] == TCP_ESTABLISHED:
                found.add(parts[9])
    return found


def user_managers(proc, owners):
    """pids of each owner's `systemd --user` manager."""
    result = set()
    with os.scandir(proc) as entries:
        for i, entry in enumerate(entries):
            if i >= MAX_PROCESSES:
                break
            if not entry.name.isdecimal():
                continue
            pid = int(entry.name)
            fields = control.process_stat_fields(pid, proc)
            if fields and fields['comm'] == 'systemd' and pid != 1 and control.owner_of(pid, proc) in owners:
                result.add(pid)
    return result


def main_pid(unit, owner, run=control.bounded_run):
    """MainPID of a systemd unit (a user unit when owner is set); None when unknown."""
    if not re.fullmatch(r'[A-Za-z0-9@_.:\\-]{1,200}\.service', unit):
        return None
    argv = ['/usr/bin/systemctl']
    if owner:
        argv += ['--user', '--machine=' + owner + '@.host']
    argv += ['show', '--property=MainPID', '--value', unit]
    try:
        result = run(argv, timeout=5)
    except Exception:
        return None
    value = (result.stdout or '').strip()
    return int(value) if result.returncode == 0 and value.isdecimal() else None


def observation_key(boot, pid, start_time):
    return f'{boot}:{pid}:{start_time}'


def load_state(state_dir):
    path = state_dir / 'observations.json'
    for parent in [state_dir, *state_dir.parents]:
        if parent.is_symlink():
            raise ValueError('reaper state symlink refused')
    if not path.exists():
        return {}
    info = os.lstat(path)
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) & 0o077:
        raise ValueError('reaper state ownership refused')
    data = json.loads(control.read_text(path, 4 * 1024 * 1024))
    return data if isinstance(data, dict) else {}


def save_state(state_dir, records):
    if not state_dir.exists():
        state_dir.mkdir(parents=True, mode=0o700)
    info = os.lstat(state_dir)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) & 0o077:
        raise ValueError('reaper state ownership refused')
    fd, temporary = tempfile.mkstemp(prefix='.observations-', dir=state_dir)
    try:
        with os.fdopen(fd, 'w') as stream:
            json.dump(records, stream, separators=(',', ':'))
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, state_dir / 'observations.json')
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def survey(proc=Path('/proc'), owners=REAP_OWNERS, previous=None, now=None, run=control.bounded_run,
           lanes_root=LANES_ROOT, temp_roots=TEMP_ROOTS, ancestors=None, home_of=None, keep=kept):
    """Read-only.  Returns (candidates, observations, summary)."""
    previous = previous or {}
    now = time.time() if now is None else now
    hz = os.sysconf('SC_CLK_TCK')
    boot = control.boot_identity(proc)
    up = uptime_seconds(proc)
    if boot is None or up is None:
        return [], {}, {'error': 'boot identity or uptime unavailable'}
    ancestors = control.ancestor_pids(proc) if ancestors is None else ancestors
    managers = user_managers(proc, owners)
    home_of = home_of or (lambda owner: Path(os.path.expanduser('~' + owner)))
    observations, orphans, live_lanes = {}, [], set()
    unit_main = {}
    scanned = 0
    with os.scandir(proc) as entries:
        for i, entry in enumerate(entries):
            if i >= MAX_PROCESSES:
                break
            if not entry.name.isdecimal():
                continue
            pid = int(entry.name)
            fields = stat_fields(pid, proc)
            if fields is None:
                continue
            owner = control.owner_of(pid, proc)
            if owner not in owners:
                continue
            scanned += 1
            cwd, deleted = working_folder(pid, proc)
            orphaned = fields['ppid'] == 1 or fields['ppid'] in managers
            if not orphaned:
                # A live, parented process working in a lane means someone is still there.
                lane = lane_of(cwd, lanes_root) if cwd and not deleted else None
                if lane is not None:
                    live_lanes.add(lane)
                continue
            ticks = fields['utime'] + fields['stime']
            key = observation_key(boot, pid, fields['start_time'])
            observations[key] = {'at': now, 'ticks': ticks}
            orphans.append((pid, owner, fields, cwd, deleted, key, ticks))
    candidates, held = [], {'protected': 0, 'first_seen': 0, 'not_matched': 0}
    established = None
    for pid, owner, fields, cwd, deleted, key, ticks in orphans:
        age = up - fields['start_time'] / hz
        reason = protection(pid, fields, proc, ancestors, owner, unit_main, run)
        if reason:
            held['protected'] += 1
            continue
        prior = previous.get(key)
        if not isinstance(prior, dict) or now - float(prior.get('at', now)) < OBSERVE_GAP:
            held['first_seen'] += 1
            continue
        window = now - float(prior['at'])
        cpu_window = max(0, ticks - int(prior.get('ticks', ticks))) / hz
        lifetime_cores = (ticks / hz) / age if age > 0 else 0.0
        if cwd is None:
            held['not_matched'] += 1
            continue
        if keep(cwd):
            held['protected'] += 1
            continue
        klass = None
        lane = lane_of(cwd, lanes_root)
        if deleted and age >= DELETED_CWD_MIN_AGE:
            klass = 'deleted-cwd'
        else:
            if established is None:
                established = established_inodes(proc)
            sockets = socket_inodes(pid, proc)
            if established is None or sockets is None:
                held['not_matched'] += 1
                continue
            connected = bool(sockets & established)
            if (not deleted and lane is not None and lane not in live_lanes and not connected
                    and age >= IDLE_LANE_MIN_AGE and cpu_window <= IDLE_MAX_CPU_SECONDS):
                klass = 'idle-lane'
            elif (not connected and age >= RUNAWAY_MIN_AGE and INTERPRETER.match(exe_name(pid, proc) or '')
                  and lifetime_cores >= RUNAWAY_MIN_CORES and cpu_window / window >= RUNAWAY_MIN_CORES
                  and under_any(cwd, [home_of(owner), lanes_root, *temp_roots])):
                klass = 'runaway'
        if klass is None:
            held['not_matched'] += 1
            continue
        memory = control.process_memory(pid, proc)
        candidates.append({'pid': pid, 'start_time': fields['start_time'], 'boot_id': boot,
                           'name': exe_name(pid, proc) or fields['comm'], 'owner': owner, 'class': klass,
                           'age_hours': round(age / 3600, 1), 'lifetime_cores': round(lifetime_cores, 2),
                           'lane': lane.name if lane is not None else None,
                           'resident_bytes': memory.get('resident_bytes'), 'swap_bytes': memory.get('swap_bytes')})
    summary = {'owner_processes': scanned, 'orphans': len(orphans), 'candidates': len(candidates), **held}
    return candidates, observations, summary


def exe_name(pid, proc):
    try:
        return Path(os.readlink(proc / str(pid) / 'exe')).name
    except OSError:
        return None


def under_any(path, roots):
    for root in roots:
        try:
            Path(path).relative_to(root)
            return True
        except ValueError:
            continue
    return False


def protection(pid, fields, proc, ancestors, owner, unit_main, run):
    """A reason this orphan must be left alone, or None."""
    if pid <= 1 or pid in ancestors:
        return 'this session or init'
    if fields['tty_nr'] != 0:
        return 'attached to a terminal'
    name = exe_name(pid, proc)
    if name is None:
        return 'executable unavailable (kernel thread or exited)'
    protected = control.PROTECTED_NAMES | KEEP_NAMES
    if name in protected or fields['comm'] in protected or name.startswith('systemd'):
        return 'protected executable'
    cgroup = cgroup_path(pid, proc)
    if cgroup is None:
        return 'cgroup unavailable'
    segments = [part for part in cgroup.split('/') if part]
    if cgroup.startswith('/system.slice/') or 'docker' in cgroup or 'containerd' in cgroup or 'libpod' in cgroup:
        return 'belongs to a system service or container'
    if any(unit in segments for unit in control.PROTECTED_UNITS):
        return 'protected unit'
    leaf = segments[-1] if segments else ''
    if leaf.endswith('.service'):
        if leaf not in unit_main:
            unit_main[leaf] = main_pid(leaf, owner, run)
        if unit_main[leaf] is None or unit_main[leaf] == pid:
            return 'main process of its unit (or unit unknown)'
    return None


def target_state(target, proc, owners):
    """'same' (still the process we chose), 'gone' (provably exited) or 'unknown'.

    Only a missing /proc entry, a different start time on that pid (it was reused, so ours
    exited) or a different boot proves the process is gone.  An unreadable identity, or the
    same pid and start time now owned by someone else or running another executable, is
    'unknown':  it is neither signalled nor counted as a successful stop.
    """
    if not (proc / str(target['pid'])).exists():
        return 'gone'
    fields = stat_fields(target['pid'], proc)
    if fields is None:
        return 'gone' if not (proc / str(target['pid'])).exists() else 'unknown'
    if fields['start_time'] != target['start_time']:
        return 'gone'
    boot = control.boot_identity(proc)
    if boot is None:
        return 'unknown'
    if boot != target['boot_id']:
        return 'gone'
    if control.owner_of(target['pid'], proc) not in owners:
        return 'unknown'
    if (exe_name(target['pid'], proc) or fields['comm']) != target['name']:
        return 'unknown'
    return 'same'


def same_target(target, proc, owners):
    return target_state(target, proc, owners) == 'same'


def _send(target, sig, proc, owners, pidfd_open, send, close):
    """Signal one target by pidfd.  'gone' when it exited before the signal landed."""
    validate = lambda: same_target(target, proc, owners)
    state = target_state(target, proc, owners)
    if state != 'same':
        return 'gone' if state == 'gone' else 'unverifiable: identity could not be read'
    try:
        result = control._signal_identity(target, sig, proc, validate, pidfd_open, send, close)
    except ProcessLookupError:
        return 'gone'
    except OSError as error:
        return 'error:' + type(error).__name__
    if result.get('ok'):
        return 'sent'
    # _signal_identity re-validates after opening the pidfd; only a provable exit
    # in between counts as done.
    if target_state(target, proc, owners) == 'gone':
        return 'gone'
    return 'refused:' + str(result.get('reason', ''))[:120]


def stop_batch(targets, proc=Path('/proc'), owners=REAP_OWNERS, pidfd_open=None, send=None,
               close=os.close, sleep=time.sleep, grace=TERM_GRACE):
    """SIGTERM every target, one shared grace period, then SIGKILL the same processes that remain.

    One grace period for the whole batch keeps a large run inside the unit's timeout, and a
    target that exits on its own at any point is a success, never an error that ends the run.
    """
    outcomes = []
    for target in targets:
        state = _send(target, signal.SIGTERM, proc, owners, pidfd_open, send, close)
        if state == 'sent':
            outcomes.append({'ok': True, 'signal': 'TERM'})
        elif state == 'gone':
            outcomes.append({'ok': True, 'signal': None, 'note': 'exited before the stop'})
        else:
            outcomes.append({'ok': False, 'reason': state})
    waiting = [i for i, o in enumerate(outcomes) if o.get('signal') == 'TERM']
    waited = 0.0
    while waiting and waited < grace:
        sleep(0.5)
        waited += 0.5
        # An unreadable identity is not an exit:  keep it in the KILL pass, which
        # then reports it as unverifiable instead of a success.
        waiting = [i for i in waiting if target_state(targets[i], proc, owners) != 'gone']
    for i in waiting:
        state = _send(targets[i], signal.SIGKILL, proc, owners, pidfd_open, send, close)
        if state == 'sent':
            outcomes[i] = {'ok': True, 'signal': 'KILL'}
        elif state != 'gone':
            outcomes[i] = {'ok': False, 'signal': 'TERM', 'reason': 'still running after TERM; ' + state}
    return outcomes


def stop(target, **kwargs):
    return stop_batch([target], **kwargs)[0]


def audit(record, path=AUDIT_LOG):
    if path.is_symlink():
        raise OSError('audit symlink refused')
    fd = os.open(path, os.O_APPEND | os.O_CREAT | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid():
            raise OSError('audit ownership refused')
        os.fchmod(fd, 0o600)
        entry = {'at': datetime.datetime.now(datetime.timezone.utc).isoformat(), **record}
        os.write(fd, (json.dumps(entry, separators=(',', ':')) + '\n').encode())
        os.fsync(fd)
    finally:
        os.close(fd)


@contextlib.contextmanager
def run_lock(path=LOCK_PATH):
    if path.is_symlink():
        raise OSError('reaper lock symlink refused')
    fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid():
            raise OSError('reaper lock ownership refused')
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


def main(argv=None, proc=Path('/proc'), state_dir=STATE_DIR, audit_fn=audit, lock_path=LOCK_PATH,
         require_root=lambda: os.geteuid() == 0, stop_fn=stop_batch, survey_fn=survey):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest='command')
    sub.add_parser('scan', help='read only: what a run would stop now')
    run_cmd = sub.add_parser('run', help='observe, then stop what matched on two observations')
    run_cmd.add_argument('--confirm', action='store_true')
    run_cmd.add_argument('--dry-run', action='store_true')
    args = parser.parse_args(argv)
    command = args.command or 'scan'
    started = time.time()
    if not require_root():
        print(json.dumps({'ok': False, 'reason': 'root is required'}))
        return 1
    if command == 'run' and not args.confirm and not args.dry_run:
        print(json.dumps({'ok': False, 'reason': 'run needs --confirm (or --dry-run)'}))
        return 1
    result = {'schema_version': 1, 'tool': 'hoghunter-reaper', 'mode': command}
    try:
        with run_lock(lock_path) if command == 'run' and args.confirm else contextlib.nullcontext():
            previous = load_state(state_dir)
            candidates, observations, summary = survey_fn(proc=proc, previous=previous)
            result['summary'] = summary
            stopped = []
            if command == 'run' and args.confirm:
                save_state(state_dir, observations)
                batch = candidates[:MAX_STOPS_PER_RUN]
                for target in batch:
                    audit_fn({'event': 'stop-started', **target})
                try:
                    outcomes = stop_fn(batch, proc=proc)
                except OSError as error:
                    outcomes = [{'ok': False, 'reason': 'stop failed: ' + type(error).__name__}] * len(batch)
                for target, outcome in zip(batch, outcomes):
                    audit_fn({'event': 'stop-finished', 'pid': target['pid'], 'start_time': target['start_time'], **outcome})
                    stopped.append({**target, **outcome})
                result['stopped'] = stopped
                freed = sum((s.get('resident_bytes') or 0) + (s.get('swap_bytes') or 0) for s in stopped if s.get('ok'))
                result['freed_memory_bytes'] = freed
            else:
                result['would_stop'] = candidates
            result['ok'] = True
    except BlockingIOError:
        result.update(ok=True, skipped='another reaper run holds the lock')
    except (OSError, ValueError) as error:
        result.update(ok=False, reason=type(error).__name__ + ': ' + str(error)[:200])
    result['duration_seconds'] = round(time.time() - started, 3)
    print(json.dumps(result, separators=(',', ':')))
    return 0 if result.get('ok') else 1


if __name__ == '__main__':
    raise SystemExit(main())
