#!/usr/bin/env python3
"""HogHunter host-local lost-work consumer. Requires a fresh local Lane Doctor v2 report."""
from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

from vacuum.lanes import lane_settings
from vacuum.lost_work import mapping, observations, qualified_report, read_private, record


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--report', type=Path, required=True)
    parser.add_argument('--state-dir', type=Path, required=True)
    args = parser.parse_args()
    try:
        if not args.report.is_absolute() or not args.state_dir.is_absolute():
            raise ValueError('absolute private local paths required')
        if args.report.resolve(strict=True) != args.report or args.state_dir.resolve(strict=True) != args.state_dir:
            raise ValueError('non-canonical input paths')
        report = read_private(args.report, upstream=True)
        home, now = Path.home(), time.time()
        validated = qualified_report(report, lane_settings({}, home, env={}), home, now)
        approved, revision, commissioned_at = mapping(args.state_dir / 'allowlist.json')
        if validated.generated_at <= commissioned_at:
            raise ValueError('report predates checkout pin')
        known = {f"{entry['repo']}:{entry['lane']}" for entry in approved.values()}
        result, _ = record(args.state_dir, validated.generated_at, observations(report, approved), revision=revision, known=known)
    except (OSError, ValueError, TypeError, KeyError, OverflowError, RecursionError):
        print(json.dumps({'state': 'unchecked'}))
        return 2
    print(json.dumps(result))
    return 0 if result['state'] == 'checked' else 2


if __name__ == '__main__':
    sys.exit(main())
