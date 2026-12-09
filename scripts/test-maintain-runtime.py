#!/usr/bin/env python3
"""Maintain rollout fixtures.  Never run a scheduler or a real launchd job."""
import contextlib
import importlib.util
import io
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("maintain_runtime", HERE / "maintain-runtime.py")
runtime = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runtime)
A, B = "a" * 40, "b" * 40


def archive(extra=None):
    pack = io.BytesIO()
    entries = {str(name): b"pass\n" for name in runtime.REQUIRED}
    entries.update(extra or {})
    with tarfile.open(fileobj=pack, mode="w") as target:
        for name, data in entries.items():
            item = tarfile.TarInfo(name)
            item.size = len(data)
            target.addfile(item, io.BytesIO(data))
    return pack.getvalue()


class MaintainRuntimeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / "runtime-v1").write_bytes(runtime.MARKER)
        (self.root / "revisions").mkdir()
        (self.root / "objects.git").mkdir()

    def mock_git(self, sha, data=None, failure=None):
        def run(args, **kwargs):
            if "fetch" in args:
                self.assertIn(runtime.UPSTREAM, args)
                self.assertIn("+refs/heads/main:refs/remotes/origin/main", args)
            if "merge-base" in args:
                self.assertEqual(args[-3:], ["--is-ancestor", A, sha])
            if failure in args:
                raise subprocess.CalledProcessError(1, args)
            value = (sha + "\n").encode() if "rev-parse" in args else (
                (archive() if data is None else data) if "archive" in args else b""
            )
            return subprocess.CompletedProcess(args, 0, value)
        return patch.object(runtime, "git", side_effect=run)

    def test_new_revision_switches_pointer_not_previous_bytes(self):
        with self.mock_git(A):
            first = runtime.update(self.root, expected=A)
        with self.mock_git(B):
            second = runtime.update(self.root)
        self.assertEqual(runtime.active(self.root), second)
        self.assertEqual((first / runtime.LAUNCHER).read_bytes(), b"pass\n")
        self.assertEqual(second.name, B)

    def test_fetch_failure_uses_last_good_revision_and_forwards_args(self):
        with self.mock_git(A):
            first = runtime.update(self.root)
        with self.mock_git(B, failure="fetch"), patch.object(runtime.os, "execv") as execute:
            runtime.run_tick(self.root, ["--tick", "scheduler"])
        self.assertEqual(runtime.active(self.root), first)
        self.assertEqual(execute.call_args.args[1][1:], [str(first / runtime.LAUNCHER), "--tick", "scheduler"])

    def test_rewritten_main_is_refused_and_pointer_is_untouched(self):
        with self.mock_git(A):
            first = runtime.update(self.root)
        with self.mock_git(B, failure="merge-base"), self.assertRaises(subprocess.CalledProcessError):
            runtime.update(self.root)
        self.assertEqual(runtime.active(self.root), first)

    def test_invalid_candidate_does_not_replace_pointer(self):
        with self.mock_git(A):
            first = runtime.update(self.root)
        for data, error in ((archive({"scripts/maintain.py": b"def syntax!"}), SyntaxError),
                            (archive({"scripts/../outside.py": b"pass"}), runtime.MaintainRuntimeError)):
            with self.mock_git(B, data=data), self.assertRaises(error):
                runtime.update(self.root)
            self.assertEqual(runtime.active(self.root), first)
            self.assertFalse((self.root / "revisions" / B).exists())

    def test_import_failure_keeps_last_good_revision(self):
        with self.mock_git(A):
            first = runtime.update(self.root)
        failed_import = archive({"scripts/robotic-vacuum.py": b"import missing_test_module\n"})
        with self.mock_git(B, data=failed_import), self.assertRaises(subprocess.CalledProcessError):
            runtime.update(self.root)
        self.assertEqual(runtime.active(self.root), first)

    def test_staging_requires_exact_reviewed_sha(self):
        with self.mock_git(B), self.assertRaises(runtime.MaintainRuntimeError):
            runtime.install(self.root, expected=A)
        self.assertIsNone(runtime.active(self.root))
        self.assertFalse((self.root / runtime.LAUNCHER).exists())

    def test_existing_unmanaged_root_stays_unchanged(self):
        (self.root / "runtime-v1").unlink()
        existing = sorted(p.name for p in self.root.iterdir())
        with self.assertRaises(runtime.MaintainRuntimeError):
            runtime.install(self.root, expected=A)
        self.assertEqual(sorted(p.name for p in self.root.iterdir()), existing)

    def test_promote_failure_keeps_previous_pointer(self):
        with self.mock_git(A):
            first = runtime.update(self.root)
        with self.mock_git(B), patch.object(runtime.os, "replace", side_effect=OSError("unavailable")):
            with self.assertRaises(OSError):
                runtime.update(self.root)
        self.assertEqual(runtime.active(self.root), first)

    def test_refresh_contention_reuses_last_good_revision(self):
        with self.mock_git(A), contextlib.redirect_stdout(io.StringIO()):
            first = runtime.update(self.root)
        with runtime.locked(self.root), patch.object(runtime.os, "execv") as execute:
            runtime.run_tick(self.root, [])
        self.assertEqual(execute.call_args.args[1][1], str(first / runtime.LAUNCHER))

    def test_first_launch_never_attempts_scheduler_without_staged_revision(self):
        with self.mock_git(B, failure="fetch"), patch.object(runtime.os, "execv") as execute:
            with self.assertRaises(subprocess.CalledProcessError):
                runtime.run_tick(self.root, ["--tick", "scheduler"])
        execute.assert_not_called()


if __name__ == "__main__":
    unittest.main(verbosity=2)
