import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from cloud_resources import collect, cpu_percent, write_snapshot


class CloudResourceTests(unittest.TestCase):
    def test_cpu_delta_ignores_reset_and_has_no_idle_double_count(self):
        self.assertEqual(cpu_percent([0] * 8, [10, 0, 10, 60, 20, 0, 0, 0]), 20)
        self.assertIsNone(cpu_percent([1] * 8, [0] * 8))
        self.assertIsNone(cpu_percent([1] * 8, [1] * 8))

    def test_snapshot_has_bounded_summary_and_leaves_paths_out(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'stat').write_text('cpu 1 2 3 100 5 6 7 8 90 100\n')
            (work / 'meminfo').write_text('MemTotal: 4096 kB\nMemAvailable: 1024 kB\n')

            def advance(_: float):
                (work / 'stat').write_text('cpu 11 2 3 110 5 6 7 8 900 1000\n')

            with patch('cloud_resources.os.statvfs', return_value=os.statvfs_result(
                (1024, 1024, 200, 130, 100, 0, 0, 0, 0, 255)
            )):
                sample = collect('Test Linux', [('Data', str(work))], proc=work, wait=advance)
            self.assertEqual(sample['schema_version'], 1)
            self.assertEqual(sample['cpu']['usage_percent'], 50)
            self.assertEqual(sample['memory'], {'total_bytes': 4194304, 'available_bytes': 1048576})
            self.assertEqual(sample['disks'], [{'drive': 'Data', 'total_bytes': 204800, 'free_bytes': 102400}])
            self.assertEqual(sample['gpus'], [])

            target = work / 'resources.json'
            write_snapshot(target, sample)
            original = target.read_text()
            self.assertEqual(json.loads(original), sample)
            self.assertNotIn(str(work), original)
            self.assertEqual(target.stat().st_mode & 0o777, 0o600)
            with self.assertRaises(ValueError):
                write_snapshot(target, {'oversize': 'x' * 65536})
            self.assertEqual(target.read_text(), original)
            self.assertEqual(list(work.glob('.hoghunter-*')), [])

    def test_refuses_duplicate_labels(self):
        with self.assertRaises(ValueError):
            collect('Linux', [('Data', '/'), ('Data', '/tmp')])
