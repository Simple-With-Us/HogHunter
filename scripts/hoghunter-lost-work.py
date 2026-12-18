#!/usr/bin/env python3
"""Report dirty lanes from Lane Doctor or audit old server lane commits against main."""
from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

if sys.flags.isolated:
    sys.path.insert(0, str(Path(__file__).resolve().parent))

from vacuum.lanes import lane_settings
from vacuum.lost_work import mapping, observations, qualified_report, read_private, record


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument('--report', type=Path)
    source.add_argument('--server-lanes', action='store_true', help='use the local fleet-server-lanes inventory')
    source.add_argument('--local-branches', action='store_true', help='include branches without checkouts')
    source.add_argument('--find-task', help='private local branch lookup by issue ID')
    parser.add_argument('--archive-squashes', action='store_true', help='retain proven squash tips in Git archive refs')
    parser.add_argument('--verify-github', action='store_true', help='check live branch tips through the seat relay')
    parser.add_argument('--state-dir', type=Path, required=True)
    args = parser.parse_args()
    if args.verify_github and not args.server_lanes:
        parser.error('--verify-github requires --server-lanes')
    if args.archive_squashes and not args.local_branches:
        parser.error('--archive-squashes requires --local-branches')
    try:
        if args.find_task is not None:
            from vacuum.branch_audit import find_task
            result = find_task(args.state_dir, args.find_task)
            print(json.dumps(result))
            return 0 if result['state'] == 'checked' else 2
        if args.local_branches:
            from vacuum.branch_audit import tick
            if (sys.platform != 'linux' or not args.state_dir.is_absolute()
                    or args.state_dir.resolve(strict=True) != args.state_dir):
                raise ValueError('canonical private Linux state required')
            result = tick((Path.home() / 'Code').resolve(strict=True), args.state_dir, args.archive_squashes)
            print(json.dumps(result))
            return 0 if result['state'] == 'checked' else 2
        if args.server_lanes:
            from vacuum.commit_audit import server_tick
            if (sys.platform != 'linux' or not args.state_dir.is_absolute()
                    or args.state_dir.resolve(strict=True) != args.state_dir):
                raise ValueError('canonical private Linux state required')
            result = server_tick(Path.home() / '.local/state/fleet-tools/server-lanes.json',
                                 args.state_dir, live=args.verify_github)
            print(json.dumps(result))
            return 0 if result['state'] == 'checked' else 2
        if not args.report.is_absolute() or not args.state_dir.is_absolute():
            raise ValueError('absolute private local paths required')
        if args.report.resolve(strict=True) != args.report or args.state_dir.resolve(strict=True) != args.state_dir:
            raise ValueError('non-canonical input paths')
        report = read_private(args.report)
        home, now = Path.home(), time.time()
        validated = qualified_report(report, lane_settings({}, home, env={}), home, now)
        approved, revision, commissioned_at = mapping(args.state_dir / 'allowlist.json')
        if validated.generated_at <= commissioned_at:
            raise ValueError('report predates checkout pin')
        known = {f"{entry['repo']}:{entry['lane']}" for entry in approved.values()}
        result, _ = record(args.state_dir, validated.generated_at, observations(report, approved), revision=revision, known=known)
    except (OSError, ValueError, TypeError, KeyError, AttributeError, OverflowError, RecursionError):
        print(json.dumps({'state': 'unchecked'}))
        return 2
    print(json.dumps(result))
    return 0 if result['state'] == 'checked' else 2


if __name__ == '__main__':
    sys.exit(main())
