#!/usr/bin/env python3
"""Maintain rollout fixtures.  Never run a scheduler or a real launchd job."""
import contextlib
import errno
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("maintain_runtime", HERE / "maintain-runtime.py")
runtime = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = runtime
spec.loader.exec_module(runtime)
A, B, C = "a" * 40, "b" * 40, "c" * 40
PAYLOAD_SOURCE = (HERE / "maintain-runtime.py").read_bytes()
POLICY_SOURCE = (HERE.parent / runtime.POLICY).read_bytes()
# Candidate policies the gate refuses: not JSON, and JSON that is not an object.
BAD_POLICIES = (b'{"version": 1,\n', b'[{"version": 1}]\n')


def archive(extra=None):
    pack = io.BytesIO()
    entries = {str(name): b"pass\n" for name in runtime.REQUIRED}
    entries[str(runtime.PAYLOAD)] = PAYLOAD_SOURCE
    entries[str(runtime.POLICY)] = POLICY_SOURCE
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
        (self.root / "revisions").mkdir(mode=0o700)
        (self.root / "objects.git").mkdir(mode=0o700)

    def mock_git(self, sha, data=None, failure=None, same_tree=None):
        def run(args, **kwargs):
            if "fetch" in args:
                self.assertIn(runtime.UPSTREAM, args)
                self.assertIn("+refs/heads/main:refs/remotes/origin/main", args)
            if "merge-base" in args:
                self.assertEqual(args[-3], "--is-ancestor")
                self.assertEqual(args[-1], sha)
            if failure in args:
                raise subprocess.CalledProcessError(1, args)
            if "rev-parse" in args:
                value = (((same_tree or sha) + "\n") * 2 if args[-1].endswith(":config") else sha + "\n")
                value = value.encode()
            else:
                value = (archive() if data is None else data) if "archive" in args else b""
            return subprocess.CompletedProcess(args, 0, value)
        return patch.object(runtime, "git", side_effect=run)

    def test_new_revision_switches_pointer_not_previous_bytes(self):
        with self.mock_git(A):
            first = runtime.update(self.root, expected=A)
        with self.mock_git(B):
            second = runtime.update(self.root)
        self.assertEqual(runtime.active(self.root), second)
        self.assertEqual((first.path / runtime.LAUNCHER).read_bytes(), b"pass\n")
        self.assertEqual(second.commit, B)

    def test_fetch_failure_uses_last_good_revision_and_forwards_args(self):
        with self.mock_git(A):
            first = runtime.update(self.root)
        with self.mock_git(B, failure="fetch"), patch.object(runtime.os, "execv") as execute, \
                patch.object(runtime, "prepare_from_payload", side_effect=OSError("test")):
            runtime.run_tick(self.root, ["--tick", "scheduler"])
        self.assertEqual(runtime.active(self.root), first)
        self.assertEqual(execute.call_args.args[1][1:], ["-B", str(first.path / runtime.LAUNCHER), "--tick", "scheduler"])

    def test_rewritten_main_is_refused_and_pointer_is_untouched(self):
        with self.mock_git(A):
            first = runtime.update(self.root)
        with self.mock_git(B, failure="merge-base"), self.assertRaises(subprocess.CalledProcessError):
            runtime.update(self.root)
        self.assertEqual(runtime.active(self.root), first)

    def test_invalid_candidate_does_not_replace_pointer(self):
        with self.mock_git(A):
            first = runtime.update(self.root)
        for data, error in ((archive({"scripts/maintain.py": b"def syntax!"}), runtime.MaintainRuntimeError),
                            (archive({"scripts/../outside.py": b"pass"}), runtime.MaintainRuntimeError)):
            with self.mock_git(B, data=data), self.assertRaises(error):
                runtime.update(self.root)
            self.assertEqual(runtime.active(self.root), first)
            self.assertFalse((self.root / "revisions" / (B * 2)).exists())

    def test_packaged_policy_is_a_json_object(self):
        # The CI check on the file this repository ships.  It only reads it.
        runtime.validate_policy(POLICY_SOURCE)

    def test_policy_validation_refuses_what_the_loader_cannot_use(self):
        # A BOM and UTF-16 would pass json.loads(bytes), but not the loader,
        # which reads the file as UTF-8 text.
        for data in (*BAD_POLICIES, b"", b"null", b'"text"', b"7", b"\xef\xbb\xbf{}",
                     "{}".encode("utf-16"), b"[" * 100000):
            with self.subTest(data=data[:20]), self.assertRaisesRegex(runtime.MaintainRuntimeError,
                                                                      "packaged policy"):
                runtime.validate_policy(data)

    def tick_with_candidate_policy(self, data, *, planner_checks):
        """One real run_tick towards B, whose archive carries `data` as policy.

        Git and exec are stubbed.  `planner_checks=False` stands for an active
        planner from before the policy check: it stages the candidate and
        proposes it, so the stable gate has to refuse it.
        """
        spawn = runtime.protocol_stdout

        def child(args, **kwargs):
            if "--plan-managed" not in args:
                return spawn(args, **kwargs)  # the real startup probe
            with contextlib.nullcontext() if planner_checks else patch.object(runtime, "validate_policy"):
                reply = runtime.payload_reply(args[-1], root=self.root, expected=args[-2])
            self.assertEqual(reply["status"], "deferred" if planner_checks and data in BAD_POLICIES
                             else "prepared")
            return json.dumps(reply).encode()

        with self.mock_git(B, data=archive({str(runtime.POLICY): data})), \
                patch.object(runtime, "protocol_stdout", side_effect=child), \
                patch.object(runtime.os, "execv") as execute, \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as log:
            runtime.run_tick(self.root, ["--tick", "scheduler"])
        execute.assert_called_once()
        return execute.call_args.args[1][1:], log.getvalue()

    def test_bad_policy_candidate_keeps_the_receipt_and_dispatches_it_once(self):
        with self.mock_git(A), contextlib.redirect_stdout(io.StringIO()):
            known_good = runtime.update(self.root)
        receipt = (self.root / "current.json").read_bytes()
        expected = ["-B", str(known_good.path / runtime.LAUNCHER), "--tick", "scheduler"]
        for planner_checks in (True, False):
            for data in BAD_POLICIES:
                with self.subTest(data=data, planner_checks=planner_checks):
                    ran, log = self.tick_with_candidate_policy(data, planner_checks=planner_checks)
                    self.assertEqual(ran, expected)
                    self.assertEqual((self.root / "current.json").read_bytes(), receipt)
                    self.assertIn("packaged policy", log)
                    # A planner without the check leaves its tree behind; the
                    # next case needs a fresh candidate.
                    runtime.shutil.rmtree(self.root / "revisions" / (B * 2), ignore_errors=True)

    def test_valid_policy_candidate_activates_and_dispatches_once(self):
        with self.mock_git(A), contextlib.redirect_stdout(io.StringIO()):
            runtime.update(self.root)
        ran, _ = self.tick_with_candidate_policy(POLICY_SOURCE, planner_checks=True)
        latest = runtime.active(self.root)
        self.assertEqual((latest.commit, latest.path.name), (B, B * 2))
        self.assertEqual(ran, ["-B", str(latest.path / runtime.LAUNCHER), "--tick", "scheduler"])

    def test_import_failure_keeps_last_good_revision(self):
        with self.mock_git(A):
            first = runtime.update(self.root)
        failed_import = archive({"scripts/robotic-vacuum.py": b"import missing_test_module\n"})
        with self.mock_git(B, data=failed_import), self.assertRaisesRegex(runtime.MaintainRuntimeError, B):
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
            with self.assertRaises(runtime.MaintainRuntimeError):
                runtime.update(self.root)
        self.assertEqual(runtime.active(self.root), first)

    def test_refresh_contention_reuses_last_good_revision(self):
        with self.mock_git(A), contextlib.redirect_stdout(io.StringIO()):
            first = runtime.update(self.root)
        with runtime.locked(self.root), patch.object(runtime.os, "execv") as execute, \
                patch.object(runtime, "prepare_from_payload", side_effect=RecursionError("test")):
            runtime.run_tick(self.root, [])
        self.assertEqual(execute.call_args.args[1][2], str(first.path / runtime.LAUNCHER))

    def test_same_source_tree_advances_main_without_allocating_another_release(self):
        with self.mock_git(A):
            first = runtime.update(self.root)
        with self.mock_git(B, same_tree=A, failure="archive"):
            latest = runtime.update(self.root)
        self.assertEqual(latest.commit, B)
        self.assertEqual(latest.path, first.path)
        self.assertEqual(list((self.root / "revisions").iterdir()), [first.path])

    def test_low_disk_space_defers_update_without_deleting_revisions(self):
        with self.mock_git(A):
            first = runtime.update(self.root)
        usage = runtime.shutil._ntuple_diskusage(100, 98, 2)
        with self.mock_git(B), patch.object(runtime.shutil, "disk_usage", return_value=usage), \
                self.assertRaisesRegex(runtime.MaintainRuntimeError, "disk reserve"):
            runtime.update(self.root)
        self.assertEqual(runtime.active(self.root), first)
        self.assertEqual(list((self.root / "revisions").iterdir()), [first.path])

    def test_payload_plan_never_promotes_and_bootstrap_verifies_before_dispatch(self):
        with self.mock_git(A):
            previous = runtime.update(self.root)
        with self.mock_git(B):
            proposal = runtime.payload_reply("unit", root=self.root, expected=B)
        self.assertEqual(proposal["status"], "prepared")
        self.assertEqual(runtime.active(self.root), previous)

        def child(args, **kwargs):
            self.assertEqual(args[-4], "--plan-managed")
            self.assertEqual(args[-2], B)
            reply = {**proposal, "nonce": args[-1]}
            return json.dumps(reply).encode()

        with self.mock_git(B), patch.object(runtime, "protocol_stdout", side_effect=child), \
                patch.object(runtime, "smoke_start"), patch.object(runtime.os, "execv") as execute:
            runtime.run_tick(self.root, ["--tick", "scheduler"])
        execute.assert_called_once()
        self.assertEqual(runtime.active(self.root).commit, B)
        self.assertEqual(execute.call_args.args[1][2], str(runtime.active(self.root).path / runtime.LAUNCHER))

    def test_empty_and_noop_payloads_cannot_be_activated(self):
        with self.mock_git(A):
            previous = runtime.update(self.root)
        for source in (b"", b"pass\n", b"raise SystemExit(0)\n"):
            with self.mock_git(B, data=archive({str(runtime.PAYLOAD): source})), \
                    self.assertRaisesRegex(runtime.MaintainRuntimeError, B):
                runtime.update(self.root)
            self.assertEqual(runtime.active(self.root), previous)

    def test_broken_already_active_payload_does_not_strand_later_main(self):
        with self.mock_git(A):
            previous = runtime.update(self.root)
        # Represent a module that broke after a prior activation. It exits
        # cleanly with no reply, the exact regression found in review.
        (previous.path / runtime.PAYLOAD).write_bytes(b"pass\n")
        with self.mock_git(B), patch.object(runtime.os, "execv") as execute:
            runtime.run_tick(self.root, ["--tick", "scheduler"])
        self.assertEqual(runtime.active(self.root).commit, B)
        execute.assert_called_once()
        self.assertEqual(execute.call_args.args[1][2],
                         str(runtime.active(self.root).path / runtime.LAUNCHER))

    def test_unexpected_update_errors_dispatch_old_scheduler_exactly_once(self):
        with self.mock_git(A):
            previous = runtime.update(self.root)
        with patch.object(runtime, "refresh_main", return_value=B), \
                patch.object(runtime, "prepare_from_payload", side_effect=RecursionError("bad payload")), \
                patch.object(runtime, "update", side_effect=TypeError("bad stable candidate")), \
                patch.object(runtime.os, "execv") as execute:
            runtime.run_tick(self.root, ["--tick", "scheduler"])
        execute.assert_called_once()
        self.assertEqual(execute.call_args.args[1][2], str(previous.path / runtime.LAUNCHER))
        self.assertEqual(runtime.active(self.root), previous)

    def test_failed_scheduler_dispatch_does_not_retry_or_reverse(self):
        with self.mock_git(A):
            previous = runtime.update(self.root)
        with self.mock_git(B):
            candidate = runtime.update(self.root)
        with patch.object(runtime, "refresh_main", return_value=B), \
                patch.object(runtime, "prepare_from_payload") as plan, \
                patch.object(runtime, "update") as rescue, \
                patch.object(runtime.os, "execv", side_effect=OSError("sentinel")) as execute, \
                self.assertRaisesRegex(OSError, "sentinel"):
            runtime.run_tick(self.root, ["--tick", "scheduler"])
        execute.assert_called_once()
        plan.assert_not_called()
        rescue.assert_not_called()
        self.assertEqual(runtime.active(self.root), candidate)
        self.assertNotEqual(candidate, previous)

    def test_no_staged_revision_never_dispatches(self):
        with patch.object(runtime.os, "execv") as execute:
            with self.assertRaisesRegex(runtime.MaintainRuntimeError, "no staged scheduler"):
                runtime.run_tick(self.root, ["--tick", "scheduler"])
        execute.assert_not_called()

    def test_installed_entry_still_dispatches_when_main_has_not_moved(self):
        # Real OS exec, with a local Git fixture; no store or launchd.
        origin = self.root / "git-fixture"
        subprocess.run(["/usr/bin/git", "init", "-q", "-b", "main", str(origin)], check=True)
        subprocess.run(["/usr/bin/git", "-C", str(origin), "-c", "user.name=Test",
                        "-c", "user.email=test@example.invalid", "commit", "-q",
                        "--allow-empty", "-m", "fixture"], check=True)
        sha = subprocess.check_output(["/usr/bin/git", "-C", str(origin), "rev-parse", "HEAD"], text=True).strip()
        fixture = archive({str(runtime.LAUNCHER): b"import sys\nprint('scheduler fixture', *sys.argv[1:])\n"})
        with self.mock_git(sha, data=fixture):
            runtime.install(self.root, sha)
        wrapper = self.root / runtime.LAUNCHER
        wrapper.write_text(wrapper.read_text().replace(runtime.UPSTREAM, str(origin)))
        run = subprocess.run([sys.executable, str(wrapper), "--tick", "scheduler"],
                             text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
        self.assertEqual(run.stdout.strip(), "scheduler fixture --tick scheduler")
        self.assertNotIn("Maintain main check deferred", run.stderr)

    def test_polite_stale_planner_cannot_hide_repeated_main_advances(self):
        with self.mock_git(A):
            before = runtime.update(self.root)
        for sha, status in ((B, "deferred"), (C, "prepared")):
            baseline = runtime.active(self.root)

            def child(args, **kwargs):
                self.assertEqual(args[-2], sha)
                reply = {"abi": runtime.ABI_VERSION, "nonce": args[-1], "status": status,
                         "commit": baseline.commit, "tree": baseline.path.name}
                return json.dumps(reply).encode()

            with self.mock_git(sha) as git, patch.object(runtime, "protocol_stdout", side_effect=child), \
                    patch.object(runtime, "smoke_start"), patch.object(runtime.os, "execv") as execute:
                runtime.run_tick(self.root, ["--tick", "scheduler"])
            self.assertEqual(sum("fetch" in args.args[0] for args in git.call_args_list), 1)
            execute.assert_called_once()
            self.assertEqual(runtime.active(self.root).commit, sha)
            self.assertEqual(execute.call_args.args[1][2], str(runtime.active(self.root).path / runtime.LAUNCHER))
        self.assertEqual((before.path / runtime.LAUNCHER).read_bytes(), b"pass\n")

    def test_protocol_output_is_capped_and_excess_output_never_leaks(self):
        with patch.object(runtime.subprocess, "Popen", wraps=subprocess.Popen) as spawn:
            with self.assertRaisesRegex(runtime.MaintainRuntimeError, "^oversized updater reply$"):
                runtime.protocol_stdout(
                    [sys.executable, "-c", "import os, time; os.write(1, b'HIDDEN' * 25000); time.sleep(20)"],
                    timeout=3)
            spawn.assert_called_once()
        # Exactly 1 KiB is valid (the JSON decoder may reject the content).
        got = runtime.protocol_stdout([sys.executable, "-c", "print('a' * 1024, end='')"], timeout=3)
        self.assertEqual(got, b"a" * 1024)

    def test_protocol_timeout_reaps_child_even_when_it_closes_stdout_first(self):
        for source in ("import time; time.sleep(20)", "import os, time; os.close(1); time.sleep(20)"):
            procs = []
            real_popen = subprocess.Popen

            def launch(*args, **kwargs):
                proc = real_popen(*args, **kwargs)
                procs.append(proc)
                return proc

            with patch.object(runtime.subprocess, "Popen", side_effect=launch):
                with self.assertRaisesRegex(runtime.MaintainRuntimeError, "timed out"):
                    runtime.protocol_stdout([sys.executable, "-c", source], timeout=0.3)
            self.assertIsNotNone(procs[0].returncode)
            with self.assertRaises(ChildProcessError):
                os.waitpid(procs[0].pid, os.WNOHANG)

    def test_protocol_nonzero_exit_does_not_signal_an_already_reaped_pid(self):
        with patch.object(runtime.os, "killpg") as kill:
            with self.assertRaisesRegex(runtime.MaintainRuntimeError, "child exited 7"):
                runtime.protocol_stdout([sys.executable, "-c", "raise SystemExit(7)"], timeout=3)
        kill.assert_not_called()

    def test_oversize_candidate_probe_is_rejected_before_activation(self):
        with self.mock_git(A):
            baseline = runtime.update(self.root)
        oversized = archive({str(runtime.PAYLOAD): b"print('hidden-probe-output' * 3000)\n"})
        with self.mock_git(B, data=oversized), self.assertRaisesRegex(runtime.MaintainRuntimeError,
                                                                     "oversized updater reply"):
            runtime.update(self.root)
        self.assertEqual(runtime.active(self.root), baseline)

    def test_oversize_active_planner_uses_stable_path_and_runs_scheduler_once(self):
        with self.mock_git(A):
            previous = runtime.update(self.root)
        (previous.path / runtime.PAYLOAD).write_text("print('hidden-planner-output' * 3000)\n")
        output = io.StringIO()
        with self.mock_git(B), patch.object(runtime.os, "execv") as execute, \
                contextlib.redirect_stderr(output):
            runtime.run_tick(self.root, ["--tick", "scheduler"])
        self.assertIn("oversized updater reply", output.getvalue())
        self.assertNotIn("hidden-planner-output", output.getvalue())
        self.assertEqual(runtime.active(self.root).commit, B)
        execute.assert_called_once()

    def test_logs_enospc_do_not_block_dispatch_on_deferred_or_successful_update(self):
        with self.mock_git(A):
            baseline = runtime.update(self.root)
        error = OSError(errno.ENOSPC, "log volume full")
        with self.mock_git(B, failure="fetch"), patch("builtins.print", side_effect=error), \
                patch.object(runtime.os, "execv") as execute:
            runtime.run_tick(self.root, ["--tick", "scheduler"])
        execute.assert_called_once()
        self.assertEqual(runtime.active(self.root), baseline)
        with self.mock_git(B), patch("builtins.print", side_effect=error), \
                patch.object(runtime, "prepare_from_payload", side_effect=RecursionError("bad payload")), \
                patch.object(runtime.os, "execv") as execute:
            runtime.run_tick(self.root, ["--tick", "scheduler"])
        execute.assert_called_once()
        self.assertEqual(runtime.active(self.root).commit, B)


if __name__ == "__main__":
    unittest.main(verbosity=2)
