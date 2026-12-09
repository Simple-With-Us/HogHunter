#!/usr/bin/env python3
"""Tests for robotic-vacuum-retarget.py (HH-276), against a stub launchctl.

Nothing here reaches a real launchd:  every test points HH_RETARGET_LAUNCHCTL
at a stub that keeps its state in a JSON file and records each call.
"""

import importlib.util
import json
import os
import plistlib
import shutil
import stat
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location(
    "robotic_vacuum_retarget", os.path.join(HERE, "robotic-vacuum-retarget.py")
)
retarget = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(retarget)

LABEL = retarget.LABEL

STUB = r'''#!/usr/bin/env python3
import json, os, plistlib, sys
state_path = os.environ["FAKE_LAUNCHCTL_STATE"]
with open(state_path) as f:
    state = json.load(f)
args = sys.argv[1:]
state["calls"].append(args)
code = 0
out = ""
if args[0] == "print":
    if state["loaded"] is None:
        code = 113
    else:
        running = state["running_polls"] > 0
        if running:
            state["running_polls"] -= 1
        out = "%s = {\n\tstate = %s\n\targuments = {\n" % (args[1], "running" if running else "not running")
        for a in state["loaded"]["args"]:
            out += "\t\t%s\n" % a
        out += "\t}\n}\n"
elif args[0] == "bootout":
    if state["loaded"] is None or state.get("fail_bootout"):
        code = 5
    else:
        state["loaded"] = None
elif args[0] == "bootstrap":
    path = args[2]
    with open(path, "rb") as f:
        data = plistlib.load(f)
    needle = state.get("fail_bootstrap_if")
    if state["loaded"] is not None:
        code = 37
    elif needle and needle in data["ProgramArguments"][1]:
        code = 5
    else:
        state["loaded"] = {"path": path, "args": data["ProgramArguments"]}
else:
    code = 64
with open(state_path, "w") as f:
    json.dump(state, f)
sys.stdout.write(out)
sys.exit(code)
'''


def plist_for(script, run_at_load=True):
    return {
        "Label": LABEL,
        "ProgramArguments": ["/usr/bin/python3", script, "--tick", "scheduler"],
        "StartInterval": 300,
        "RunAtLoad": run_at_load,
        "ProcessType": "Background",
        "EnvironmentVariables": {"PATH": "/usr/bin:/bin", "JANITOR_MAX_LOAD": "250"},
    }


class RetargetTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="hh-retarget-test-")
        self.agents = os.path.join(self.tmp, "LaunchAgents")
        os.mkdir(self.agents)
        self.backups = os.path.join(self.tmp, "backups")
        self.old_repo = os.path.join(self.tmp, "Code", "HogHunter")
        self.new_repo = os.path.join(self.tmp, "managed", "maintain-runtime")
        for repo in (self.old_repo, self.new_repo):
            os.makedirs(os.path.join(repo, "scripts"))
            open(os.path.join(repo, "scripts", "robotic-vacuum.py"), "w").close()
        self.old_script = os.path.join(os.path.realpath(self.old_repo), "scripts", "robotic-vacuum.py")
        self.new_script = os.path.join(os.path.realpath(self.new_repo), "scripts", "robotic-vacuum.py")
        self.dest = os.path.join(self.agents, LABEL + ".plist")
        with open(self.dest, "wb") as f:
            plistlib.dump(plist_for(self.old_script), f)
        with open(self.dest, "rb") as f:
            self.original = f.read()
        # Legacy jobs the retarget must leave alone.
        self.legacy = os.path.join(self.agents, "com.jay.mac-cleanup.plist")
        with open(self.legacy, "wb") as f:
            f.write(b"legacy bytes")
        self.stub = os.path.join(self.tmp, "launchctl")
        with open(self.stub, "w") as f:
            f.write(STUB)
        os.chmod(self.stub, stat.S_IRWXU)
        self.state_path = os.path.join(self.tmp, "state.json")
        self.write_state(loaded={"path": self.dest, "args": plist_for(self.old_script)["ProgramArguments"]})
        self.env = mock.patch.dict(
            os.environ,
            {
                "HH_RETARGET_LAUNCHCTL": self.stub,
                "HH_RETARGET_AGENTS_DIR": self.agents,
                "HH_RETARGET_BACKUP_ROOT": self.backups,
                "HH_RETARGET_UID": "501",
                "FAKE_LAUNCHCTL_STATE": self.state_path,
                "HH_RETARGET_LOCK": os.path.join(self.tmp, "janitor", ".housekeeper.lock"),
            },
        )
        self.lock_path = os.path.join(self.tmp, "janitor", ".housekeeper.lock")
        self.env.start()
        self.poll = mock.patch.object(retarget, "POLL_SECONDS", 0)
        self.poll.start()

    def tearDown(self):
        self.poll.stop()
        self.env.stop()
        shutil.rmtree(self.tmp)

    def write_state(self, loaded, running_polls=0, fail_bootstrap_if=None, fail_bootout=False):
        with open(self.state_path, "w") as f:
            json.dump(
                {
                    "loaded": loaded,
                    "running_polls": running_polls,
                    "fail_bootstrap_if": fail_bootstrap_if,
                    "fail_bootout": fail_bootout,
                    "calls": [],
                },
                f,
            )

    def state(self):
        with open(self.state_path) as f:
            return json.load(f)

    def verbs(self):
        return [call[0] for call in self.state()["calls"]]

    def run_main(self, *argv):
        with mock.patch("sys.stdout"), mock.patch("sys.stderr"):
            return retarget.main(list(argv))

    def only_backup(self):
        entries = os.listdir(self.backups)
        self.assertEqual(len(entries), 1)
        return os.path.join(self.backups, entries[0])

    def test_retarget_changes_only_the_script_path(self):
        self.assertEqual(self.run_main("--repo", self.new_repo), 0)
        with open(self.dest, "rb") as f:
            now = plistlib.load(f)
        expected = plist_for(self.new_script)
        self.assertEqual(now, expected)
        # The schedule and the immediate tick stay as they were.
        self.assertIs(now["RunAtLoad"], True)
        self.assertEqual(now["StartInterval"], 300)
        self.assertEqual(self.state()["loaded"]["args"][1], self.new_script)

    def test_retarget_backs_up_the_exact_active_plist_and_loaded_job(self):
        self.run_main("--repo", self.new_repo)
        backup = self.only_backup()
        with open(os.path.join(backup, "active.plist"), "rb") as f:
            self.assertEqual(f.read(), self.original)
        with open(os.path.join(backup, "loaded.txt")) as f:
            self.assertIn(self.old_script, f.read())
        with open(os.path.join(backup, "manifest.json")) as f:
            manifest = json.load(f)
        self.assertEqual(manifest["old_script"], self.old_script)
        self.assertEqual(manifest["new_script"], self.new_script)
        self.assertTrue(manifest["was_loaded"])

    def test_retarget_unloads_before_writing_and_loads_after(self):
        self.run_main("--repo", self.new_repo)
        verbs = self.verbs()
        self.assertLess(verbs.index("bootout"), verbs.index("bootstrap"))
        self.assertEqual(verbs[-1], "print")

    def test_legacy_labels_are_untouched(self):
        self.run_main("--repo", self.new_repo)
        with open(self.legacy, "rb") as f:
            self.assertEqual(f.read(), b"legacy bytes")
        for call in self.state()["calls"]:
            self.assertNotIn("com.jay", " ".join(call))

    def test_failed_bootstrap_keeps_the_old_path_running(self):
        self.write_state(
            loaded={"path": self.dest, "args": plist_for(self.old_script)["ProgramArguments"]},
            fail_bootstrap_if="maintain-runtime",
        )
        self.assertEqual(self.run_main("--repo", self.new_repo), 3)
        with open(self.dest, "rb") as f:
            self.assertEqual(f.read(), self.original)
        self.assertEqual(self.state()["loaded"]["args"][1], self.old_script)

    def test_failed_bootout_changes_nothing(self):
        self.write_state(
            loaded={"path": self.dest, "args": plist_for(self.old_script)["ProgramArguments"]},
            fail_bootout=True,
        )
        self.assertEqual(self.run_main("--repo", self.new_repo), 3)
        with open(self.dest, "rb") as f:
            self.assertEqual(f.read(), self.original)
        self.assertNotIn("bootstrap", self.verbs())

    def test_rollback_restores_the_same_label_byte_for_byte(self):
        self.run_main("--repo", self.new_repo)
        backup = self.only_backup()
        self.assertEqual(self.run_main("--rollback", backup), 0)
        with open(self.dest, "rb") as f:
            self.assertEqual(f.read(), self.original)
        loaded = self.state()["loaded"]
        self.assertEqual(loaded["path"], self.dest)
        self.assertEqual(loaded["args"][1], self.old_script)
        with open(self.legacy, "rb") as f:
            self.assertEqual(f.read(), b"legacy bytes")

    def test_waits_for_a_running_tick_before_booting_out(self):
        self.write_state(
            loaded={"path": self.dest, "args": plist_for(self.old_script)["ProgramArguments"]},
            running_polls=3,
        )
        self.assertEqual(self.run_main("--repo", self.new_repo), 0)
        calls = self.state()["calls"]
        first_bootout = [c[0] for c in calls].index("bootout")
        self.assertGreaterEqual(first_bootout, 4)

    def test_gives_up_on_a_tick_that_keeps_running_without_changing_anything(self):
        self.write_state(
            loaded={"path": self.dest, "args": plist_for(self.old_script)["ProgramArguments"]},
            running_polls=10 ** 6,
        )
        self.assertEqual(self.run_main("--repo", self.new_repo, "--wait-seconds", "0"), 3)
        with open(self.dest, "rb") as f:
            self.assertEqual(f.read(), self.original)
        self.assertNotIn("bootout", self.verbs())

    def test_dry_run_changes_nothing(self):
        self.assertEqual(self.run_main("--repo", self.new_repo, "--dry-run"), 0)
        with open(self.dest, "rb") as f:
            self.assertEqual(f.read(), self.original)
        self.assertFalse(os.path.exists(self.backups))
        self.assertNotIn("bootout", self.verbs())

    def test_refuses_without_an_installed_job(self):
        os.unlink(self.dest)
        self.assertEqual(self.run_main("--repo", self.new_repo), 3)
        self.assertFalse(os.path.exists(self.dest))

    def test_refuses_a_checkout_without_the_script(self):
        empty = os.path.join(self.tmp, "empty")
        os.mkdir(empty)
        self.assertEqual(self.run_main("--repo", empty), 3)
        with open(self.dest, "rb") as f:
            self.assertEqual(f.read(), self.original)

    def test_refuses_a_symlinked_plist(self):
        real = os.path.join(self.tmp, "real.plist")
        shutil.move(self.dest, real)
        os.symlink(real, self.dest)
        self.assertEqual(self.run_main("--repo", self.new_repo), 3)
        self.assertTrue(os.path.islink(self.dest))

    def test_same_target_is_a_no_op(self):
        self.assertEqual(self.run_main("--repo", self.old_repo), 0)
        self.assertEqual(self.verbs(), [])
        self.assertFalse(os.path.exists(self.backups))

    # Failures after the bootout (Jet's review of #465 at f1c1679a).

    def fault(self, rule):
        """Route launchctl through `rule(real, args)` to inject a failure."""
        real = retarget.launchctl

        def wrapped(*args):
            return rule(real, args)

        return mock.patch.object(retarget, "launchctl", wrapped)

    def dest_names_new(self):
        with open(self.dest, "rb") as f:
            return "maintain-runtime" in plistlib.load(f)["ProgramArguments"][1]

    def assert_old_job_running(self):
        with open(self.dest, "rb") as f:
            self.assertEqual(f.read(), self.original)
        loaded = self.state()["loaded"]
        self.assertIsNotNone(loaded)
        self.assertEqual(loaded["args"][1], self.old_script)

    def test_write_failure_after_bootout_reloads_the_old_job(self):
        real_write = retarget.write_atomically
        calls = []

        def failing_once(path, payload):
            calls.append(path)
            if len(calls) == 1:
                raise OSError(28, "No space left on device")
            return real_write(path, payload)

        with mock.patch.object(retarget, "write_atomically", failing_once):
            self.assertEqual(self.run_main("--repo", self.new_repo), 3)
        self.assert_old_job_running()
        self.assertIn("bootstrap", self.verbs())

    def test_persistent_write_failure_reloads_the_intact_plist_without_writing(self):
        writes = []

        def always_fails(path, payload):
            writes.append(path)
            raise OSError(28, "No space left on device")

        real_open = open

        def no_plain_writes(path, mode="r", *args, **kwargs):
            if path == self.dest and "w" in mode:
                raise AssertionError("the live plist must never be opened for a plain write")
            return real_open(path, mode, *args, **kwargs)

        with mock.patch.object(retarget, "write_atomically", always_fails), mock.patch(
            "builtins.open", no_plain_writes
        ):
            self.assertEqual(self.run_main("--repo", self.new_repo), 3)
        self.assertEqual(len(writes), 1)
        self.assert_old_job_running()

    def test_bootstrap_timeout_before_loading_restores_the_old_job(self):
        def rule(real, args):
            if args[0] == "bootstrap" and self.dest_names_new():
                raise retarget.subprocess.TimeoutExpired("launchctl", 60)
            return real(*args)

        with self.fault(rule):
            self.assertEqual(self.run_main("--repo", self.new_repo), 3)
        self.assert_old_job_running()

    def test_bootstrap_timeout_after_loading_is_read_back_as_success(self):
        def rule(real, args):
            result = real(*args)
            if args[0] == "bootstrap":
                raise retarget.subprocess.TimeoutExpired("launchctl", 60)
            return result

        with self.fault(rule):
            self.assertEqual(self.run_main("--repo", self.new_repo), 0)
        self.assertEqual(self.state()["loaded"]["args"][1], self.new_script)

    def test_verification_timeout_restores_the_old_job(self):
        seen = {"bootstrapped_new": False, "timed_out": False}

        def rule(real, args):
            if args[0] == "bootstrap" and self.dest_names_new():
                seen["bootstrapped_new"] = True
            if args[0] == "print" and seen["bootstrapped_new"] and not seen["timed_out"]:
                seen["timed_out"] = True
                raise retarget.subprocess.TimeoutExpired("launchctl", 60)
            return real(*args)

        with self.fault(rule):
            self.assertEqual(self.run_main("--repo", self.new_repo), 3)
        self.assertTrue(seen["timed_out"])
        self.assert_old_job_running()

    def test_bootout_timeout_that_did_unload_is_read_back_and_continues(self):
        def rule(real, args):
            result = real(*args)
            if args[0] == "bootout":
                raise retarget.subprocess.TimeoutExpired("launchctl", 60)
            return result

        with self.fault(rule):
            self.assertEqual(self.run_main("--repo", self.new_repo), 0)
        self.assertEqual(self.state()["loaded"]["args"][1], self.new_script)

    def test_rollback_write_failure_keeps_the_retargeted_job(self):
        self.assertEqual(self.run_main("--repo", self.new_repo), 0)
        with open(self.dest, "rb") as f:
            retargeted = f.read()
        backup = self.only_backup()
        real_write = retarget.write_atomically
        calls = []

        def failing_once(path, payload):
            calls.append(path)
            if len(calls) == 1:
                raise OSError(5, "Input/output error")
            return real_write(path, payload)

        with mock.patch.object(retarget, "write_atomically", failing_once):
            self.assertEqual(self.run_main("--rollback", backup), 3)
        with open(self.dest, "rb") as f:
            self.assertEqual(f.read(), retargeted)
        self.assertEqual(self.state()["loaded"]["args"][1], self.new_script)

    def test_rollback_bootstrap_timeout_keeps_the_retargeted_job(self):
        self.assertEqual(self.run_main("--repo", self.new_repo), 0)
        with open(self.dest, "rb") as f:
            retargeted = f.read()
        backup = self.only_backup()

        def rule(real, args):
            if args[0] == "bootstrap" and not self.dest_names_new():
                raise retarget.subprocess.TimeoutExpired("launchctl", 60)
            return real(*args)

        with self.fault(rule):
            self.assertEqual(self.run_main("--rollback", backup), 3)
        with open(self.dest, "rb") as f:
            self.assertEqual(f.read(), retargeted)
        self.assertEqual(self.state()["loaded"]["args"][1], self.new_script)

    # The housekeeper lock (Kody on #465):  a tick that starts between the
    # idle check and the bootout must find the lock held and step aside.

    def test_the_lock_is_held_across_the_bootout_and_released_after(self):
        held_at = {}

        def rule(real, args):
            held_at.setdefault(args[0], os.path.isdir(self.lock_path))
            return real(*args)

        with self.fault(rule):
            self.assertEqual(self.run_main("--repo", self.new_repo), 0)
        self.assertTrue(held_at["bootout"])
        self.assertTrue(held_at["bootstrap"])
        self.assertFalse(os.path.exists(self.lock_path))

    def test_rollback_holds_the_lock_too(self):
        self.assertEqual(self.run_main("--repo", self.new_repo), 0)
        backup = self.only_backup()
        held = []

        def rule(real, args):
            if args[0] == "bootout":
                held.append(os.path.isdir(self.lock_path))
            return real(*args)

        with self.fault(rule):
            self.assertEqual(self.run_main("--rollback", backup), 0)
        self.assertEqual(held, [True])
        self.assertFalse(os.path.exists(self.lock_path))

    def test_a_held_lock_changes_nothing(self):
        sys.path.insert(0, HERE)
        from vacuum.lock import HousekeeperLock

        peer = HousekeeperLock(retarget.Path(self.lock_path))
        peer.__enter__()
        try:
            # The peer's re-entrancy marker is still set, as an inherited one
            # would be (Kody on #465):  the retarget must not walk in on it.
            self.assertEqual(os.environ.get("HOUSEKEEPER_LOCK_OWNER"), "1")
            self.assertEqual(self.run_main("--repo", self.new_repo, "--wait-seconds", "0"), 3)
        finally:
            os.environ["HOUSEKEEPER_LOCK_OWNER"] = "1"
            peer.__exit__(None, None, None)
        with open(self.dest, "rb") as f:
            self.assertEqual(f.read(), self.original)
        self.assertNotIn("bootout", self.verbs())

    def test_an_unloaded_job_stays_unloaded(self):
        self.write_state(loaded=None)
        self.assertEqual(self.run_main("--repo", self.new_repo), 0)
        self.assertIsNone(self.state()["loaded"])
        self.assertNotIn("bootstrap", self.verbs())
        with open(self.dest, "rb") as f:
            self.assertEqual(plistlib.load(f)["ProgramArguments"][1], self.new_script)
        backup = self.only_backup()
        self.assertEqual(self.run_main("--rollback", backup), 0)
        with open(self.dest, "rb") as f:
            self.assertEqual(f.read(), self.original)
        self.assertIsNone(self.state()["loaded"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
