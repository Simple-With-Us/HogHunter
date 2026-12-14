"""Report-only stale dirty lanes. No cleanup, Git writes, or remote delivery."""
from __future__ import annotations

import fcntl
import hashlib
import json
import os
import re
import stat
import socket
import sys
import tempfile
from pathlib import Path

SLUG = r'[A-Za-z0-9][A-Za-z0-9_.-]{0,99}'
CAP = 200
BANNER_EVIDENCE_SECONDS = 24 * 3600
MAX_BYTES = 4 * 1024 * 1024
KINDS = {'LANE_NESTED', 'LANE_FLAT', 'LANE_FLAT_LEGACY', 'MANAGED', 'REVIEW'}


def read_private(path: Path, limit: int = MAX_BYTES, *, upstream=False, with_mtime=False):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as handle:
        info = os.fstat(handle.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & (0o022 if upstream else 0o077):
            raise ValueError('unsafe monitor input')
        raw = handle.read(limit + 1)
    if len(raw) > limit:
        raise ValueError('oversized monitor input')
    parsed = json.loads(raw)
    return (parsed, info.st_mtime_ns) if with_mtime else parsed


def private_root(path: Path) -> None:
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise ValueError('unsafe monitor state directory')


def mapping(path: Path):
    private_root(path.parent)
    raw, mtime = read_private(path, 128 * 1024, with_mtime=True)
    if not isinstance(raw, dict) or not 1 <= len(raw) <= CAP:
        raise ValueError('invalid lane allowlist')
    for checkout, entry in raw.items():
        if (not os.path.isabs(checkout) or os.path.normpath(checkout) != checkout or
                not isinstance(entry, dict) or set(entry) != {'repo', 'lane', 'device', 'inode'} or
                not isinstance(entry['repo'], str) or not re.fullmatch(f'{SLUG}/{SLUG}', entry['repo']) or
                not isinstance(entry['lane'], str) or not re.fullmatch(SLUG, entry['lane']) or
                any(type(entry[k]) is not int or not 0 < entry[k] < 2**64 for k in ('device', 'inode'))):
            raise ValueError('invalid lane allowlist entry')
    if len({(item['repo'], item['lane']) for item in raw.values()}) != len(raw):
        raise ValueError('duplicate lane labels')
    revision = hashlib.sha256(json.dumps([raw, mtime], sort_keys=True).encode()).hexdigest()
    return raw, revision, mtime / 1e9


def observations(report, approved):
    rows = report.get('checkouts')
    if not isinstance(rows, list) or len(rows) > 20_000:
        raise ValueError('invalid doctor rows')
    by_path = {}
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get('realpath'), str):
            continue
        path = row['realpath']
        if path in approved:
            by_path[path] = None if path in by_path else row
    for path, entry in approved.items():
        row = by_path.get(path)
        if (not row or row.get('owner_repo') != entry['repo'] or row.get('scope') != 'fleet' or
                row.get('tool_cache') is not False or row.get('location_class') not in KINDS or
                row.get('read_errors') != []):
            continue
        try:
            info = os.lstat(path)
        except OSError:
            continue
        if (os.path.realpath(path) != path or not stat.S_ISDIR(info.st_mode) or
                (info.st_dev, info.st_ino) != (entry['device'], entry['inode'])):
            continue
        counts = tuple(row.get(k) for k in ('dirty_tracked', 'dirty_untracked'))
        if not all(type(n) is int and 0 <= n <= 1_000_000 for n in counts):
            continue
        idle, cwd = row.get('idle_days'), row.get('cwd_procs')
        if (type(row.get('active')) is not bool or not isinstance(cwd, list) or
                any(not isinstance(proc, str) or not proc for proc in cwd) or
                (not row['active'] and (cwd or type(idle) not in (int, float) or
                 not 0 <= idle < 10**8))):
            continue
        eligible = not row['active'] and idle >= 1
        yield entry['repo'], entry['lane'], counts, eligible


def _save(path: Path, snapshot) -> None:
    fd, name = tempfile.mkstemp(prefix='.state-', dir=path.parent)
    try:
        with os.fdopen(fd, 'w') as handle:
            json.dump(snapshot, handle, sort_keys=True)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(name, path)
        fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def _timestamp(value):
    return type(value) in (int, float) and 0 <= value < 10**12


def _state_valid(state, revision, known):
    if (not isinstance(state, dict) or set(state) != {'seen', 'lanes', 'revision', 'cleared_holds'} or
            state['revision'] != revision or not _timestamp(state['seen']) or
            not isinstance(state['lanes'], dict) or set(state['lanes']) - known or
            not isinstance(state['cleared_holds'], list) or len(state['cleared_holds']) > CAP or
            any(not isinstance(key, str) or key not in known for key in state['cleared_holds']) or
            len(set(state['cleared_holds'])) != len(state['cleared_holds'])):
        return False
    for key, item in state['lanes'].items():
        if (not isinstance(item, dict) or set(item) !=
                {'repo', 'lane', 'tracked', 'untracked', 'first_seen', 'qualifying_since', 'banner_attempt_reserved'} or
                [item['repo'], item['lane']] != key.split(':') or
                any(type(item[k]) is not int or not 0 <= item[k] <= 1_000_000 for k in ('tracked', 'untracked')) or
                not (item['tracked'] or item['untracked']) or not _timestamp(item['first_seen']) or
                not 0 < item['first_seen'] <= state['seen'] or
                (item['qualifying_since'] is not None and (not _timestamp(item['qualifying_since']) or
                 not item['first_seen'] <= item['qualifying_since'] <= state['seen'])) or
                type(item['banner_attempt_reserved']) is not bool):
            return False
    return True


def _coverage(checked, known):
    return {'state': 'checked' if checked == len(known) else 'partial' if checked else 'unchecked',
            'qualified': checked, 'expected': len(known)}


def record(root: Path, stamp: float, observations_, *, revision: str, known, banners: bool = False, suppress=()):
    """Retain dirty episodes across incomplete scans; reserve a banner before attempting it."""
    if not _timestamp(stamp) or stamp <= 0 or not 1 <= len(known) <= CAP:
        raise ValueError('invalid observed state')
    observed = list(observations_)
    coverage = _coverage(len(observed), known)
    private_root(root)
    fd = os.open(root / '.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    with os.fdopen(fd, 'rb') as lock:
        info = os.fstat(lock.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError('unsafe monitor lock')
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        path = root / 'state.json'
        try:
            state = read_private(path)
        except FileNotFoundError:
            state = {'seen': 0, 'lanes': {}, 'revision': revision, 'cleared_holds': []}
        if not _state_valid(state, revision, known):
            raise ValueError('monitor state or lane allowlist changed')
        lanes = state['lanes']
        if stamp <= state['seen']:
            if stamp < state['seen']:
                coverage = _coverage(0, known)
            return {**coverage, 'replayed': stamp <= state['seen'], 'findings': len(lanes), 'banner_attempts': 0}, []
        cleared = set(state['cleared_holds'])
        new = []
        qualified_keys = {f'{repo}:{lane}' for repo, lane, *_ in observed}
        for key in set(lanes) - qualified_keys:
            lanes[key]['qualifying_since'] = None
        for repo, lane, counts, eligible in observed:
            key = f'{repo}:{lane}'
            if not any(counts):
                lanes.pop(key, None)
                if key in suppress:
                    cleared.add(key)
            elif eligible or key in lanes:
                if key not in lanes and len(lanes) >= CAP:
                    raise ValueError('monitor capacity reached')
                previous = lanes.get(key, {})
                since = (previous.get('qualifying_since') or stamp) if eligible else None
                item = {'repo': repo, 'lane': lane, 'tracked': counts[0], 'untracked': counts[1],
                        'first_seen': previous.get('first_seen', stamp), 'qualifying_since': since,
                        'banner_attempt_reserved': previous.get('banner_attempt_reserved', False) or (key in suppress and key not in cleared)}
                if (banners and since is not None and stamp - since >= BANNER_EVIDENCE_SECONDS and
                        not item['banner_attempt_reserved'] and len(new) < 3):
                    item['banner_attempt_reserved'] = True
                    new.append(item)
                lanes[key] = item
        _save(path, {'seen': stamp, 'lanes': lanes, 'revision': revision, 'cleared_holds': sorted(cleared)})
        return {**coverage, 'findings': len(lanes), 'banner_attempts': len(new)}, new


def qualified_report(report, settings, home, now):
    """Lane Doctor's fresh-report contract (normally 900s), never its relaxed cache fallback."""
    from .lanes import validate_report

    checked = validate_report(report, settings, home, lambda: now)
    if (not checked.ok or report.get('schema') != 2 or report.get('host') != socket.gethostname()
            or not 0 <= now - checked.generated_at <= settings.max_report_age_seconds):
        raise ValueError('report not qualified')
    return checked


def maintain_tick(store, now: float):
    """Consume the existing local Lane Doctor snapshot; never starts a second scan."""
    from .lanes import doctor_cache_file, lane_settings

    enabled = store.cfg.get('lost_work_monitor')
    if sys.platform != 'darwin' or not isinstance(enabled, dict) or enabled.get('enabled') is not True:
        return None
    root = store.data_dir / 'lost-work'
    try:
        approved, revision, commissioned_at = mapping(root / 'allowlist.json')
        report = read_private(doctor_cache_file(store.data_dir), upstream=True)
        validated = qualified_report(report, lane_settings(store.cfg, store.home), store.home, now)
        if validated.generated_at <= commissioned_at:
            return {'state': 'unchecked'}
        suppress = enabled.get('manual_holds', [])
        known = {f"{entry['repo']}:{entry['lane']}" for entry in approved.values()}
        if (not isinstance(suppress, list) or len(suppress) > CAP or
                any(not isinstance(key, str) or key not in known for key in suppress)):
            return {'state': 'unchecked'}
        # Status-only rollout. No notifier or runtime switch can enable a banner.
        status, _ = record(root, validated.generated_at, observations(report, approved),
                           revision=revision, known=known, suppress=suppress)
    except (OSError, ValueError, TypeError, KeyError, OverflowError, RecursionError):
        return {'state': 'unchecked'}
    return status
