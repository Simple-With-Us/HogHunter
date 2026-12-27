#!/usr/bin/env python3
"""Write a metrics-only Hog Hunter snapshot. No listener or management API."""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import tempfile
import time


MAX_SNAPSHOT_BYTES = 64 * 1024


def cpu_counters(proc):
    with (proc / 'stat').open() as stream:
        fields = stream.readline().split()
    if not fields or fields[0] != 'cpu' or len(fields) < 9:
        raise ValueError('invalid aggregate CPU counters')
    # guest and guest_nice are already included in user and nice.
    counters = [int(field) for field in fields[1:9]]
    if any(counter < 0 for counter in counters):
        raise ValueError('invalid aggregate CPU counters')
    return counters


def cpu_percent(before, after):
    deltas = [b - a for a, b in zip(before, after, strict=True)]
    total = sum(deltas)
    if any(delta < 0 for delta in deltas) or total <= 0:
        return None
    idle = deltas[3] + deltas[4]
    return round(100 * (total - idle) / total, 2)


def memory(proc):
    values = {}
    for line in (proc / 'meminfo').read_text().splitlines():
        key, _, rest = line.partition(':')
        if key not in {'MemTotal', 'MemAvailable'}:
            continue
        count, unit = rest.split()
        if unit != 'kB':
            raise ValueError('unknown memory unit')
        values[key] = int(count) * 1024
    total, available = values.get('MemTotal', 0), values.get('MemAvailable', -1)
    if total <= 0 or not 0 <= available <= total:
        raise ValueError('invalid memory counters')
    return {'total_bytes': total, 'available_bytes': available}


def disk(label, path):
    stats = os.statvfs(path)
    total = stats.f_blocks * stats.f_frsize
    free = stats.f_bavail * stats.f_frsize
    if total <= 0 or not 0 <= free <= total:
        raise ValueError('invalid filesystem counters')
    # The path is configuration, not snapshot data.
    return {'drive': label, 'total_bytes': total, 'free_bytes': free}


def valid_label(text):
    return bool(text.strip()) and len(text.encode()) <= 256 and all(
        ord(char) >= 32 and not 127 <= ord(char) <= 159 for char in text
    )


def collect(host, disks, *, proc=Path('/proc'), wait=time.sleep):
    if not valid_label(host) or len(disks) > 26 or len(disks) != len({label for label, _ in disks}):
        raise ValueError('invalid host label or filesystem list')
    if not all(valid_label(label) for label, _ in disks):
        raise ValueError('invalid filesystem label')
    before = cpu_counters(proc)
    wait(0.25)
    after = cpu_counters(proc)
    return {
        'schema_version': 1,
        'generated_at': datetime.now(timezone.utc).isoformat(timespec='seconds').replace('+00:00', 'Z'),
        'host': host,
        'os': 'Linux',
        'cpu': {'model': 'Linux CPU', 'logical_processors': os.cpu_count() or 1,
                'usage_percent': cpu_percent(before, after)},
        'memory': memory(proc),
        'disks': [disk(label, path) for label, path in disks],
        'gpus': [],
    }


def write_snapshot(target, sample):
    data = (json.dumps(sample, allow_nan=False, separators=(',', ':')) + '\n').encode()
    if len(data) > MAX_SNAPSHOT_BYTES:
        raise ValueError('snapshot exceeds the client size limit')
    temp = None
    try:
        with tempfile.NamedTemporaryFile(dir=target.parent, prefix='.hoghunter-', delete=False) as stream:
            temp = Path(stream.name)
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp, target)
    finally:
        if temp is not None:
            temp.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--name', required=True, help='Non-sensitive display label')
    parser.add_argument('--disk', nargs=2, metavar=('LABEL', 'PATH'), action='append')
    args = parser.parse_args()
    try:
        write_snapshot(args.output, collect(args.name, args.disk or [('Root', '/')]))
    except (OSError, ValueError):
        parser.exit(1, 'Could not collect or save the Hog Hunter metrics snapshot.\n')


if __name__ == '__main__':
    main()
