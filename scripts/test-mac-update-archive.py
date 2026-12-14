#!/usr/bin/env python3
"""Fixture tests for release signing policy; no macOS, signing keys, or launch."""

import importlib.util
from pathlib import Path
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("check-mac-update-archive.py")
SPEC = importlib.util.spec_from_file_location("update_archive", SCRIPT)
POLICY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(POLICY)


class UpdateArchiveTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.app = self.root / "HogHunter.app"
        self.make_bundle(self.app)
        self.architectures = "arm64 x86_64"
        self.override = {}
        self.calls = []

    @staticmethod
    def make_bundle(app):
        for relative in POLICY.COMPONENTS:
            file = app / relative
            file.parent.mkdir(parents=True, exist_ok=True)
            file.touch()

    def run_tool(self, tool, *args):
        self.calls.append((tool, args))
        path = Path(args[-1])
        if tool == "/usr/bin/lipo":
            return self.architectures
        if tool == "/usr/bin/codesign":
            relative = next(p for p in POLICY.COMPONENTS if str(path).endswith("/" + p))
            arch = args[2]
            if (relative, arch) in self.override:
                return self.override[(relative, arch)]
            name = POLICY.COMPONENTS[relative]
            return "designated => " + POLICY.expected_requirement(name, f'"{POLICY.TEAM}"') + "\n"
        if tool == "/usr/bin/ditto":
            self.make_bundle(path / "HogHunter.app")
            return ""
        if Path(tool).name == "check-mac-identity.sh":
            return ""
        self.fail(f"Unexpected tool: {tool}")

    def test_checks_every_slice_of_all_five_components(self):
        POLICY.check_components(self.app, self.run_tool)
        self.assertEqual(sum(tool == "/usr/bin/codesign" for tool, _ in self.calls), 10)

    def test_does_not_pin_the_architecture_set_or_leaf_certificate(self):
        self.architectures = "arm64"
        POLICY.check_components(self.app, self.run_tool)
        self.assertEqual(sum(tool == "/usr/bin/codesign" for tool, _ in self.calls), 5)

    def test_rejects_drift_in_non_default_slice(self):
        relative = POLICY.SPARKLE + "Updater.app/Contents/MacOS/Updater"
        self.override[(relative, "x86_64")] = "designated => " + POLICY.expected_requirement(
            POLICY.COMPONENTS[relative], "OTHERTEAM1")
        with self.assertRaisesRegex(ValueError, "Updater.*x86_64"):
            POLICY.check_components(self.app, self.run_tool)

    def test_rejects_missing_or_adhoc_requirement(self):
        for requirement in ("", '# designated => cdhash H"1234"'):
            with self.subTest(requirement=requirement):
                self.override[("Contents/MacOS/HogHunter", "arm64")] = requirement
                with self.assertRaisesRegex(ValueError, "unexpected designated requirement"):
                    POLICY.check_components(self.app, self.run_tool)

    def test_rejects_missing_helper(self):
        (self.app / (POLICY.SPARKLE + "Autoupdate")).unlink()
        with self.assertRaises(FileNotFoundError):
            POLICY.check_components(self.app, self.run_tool)

    def test_rejects_a_helper_resolving_outside_the_bundle(self):
        path = self.app / (POLICY.SPARKLE + "Autoupdate")
        outside = self.root / "other"
        outside.touch()
        path.unlink()
        path.symlink_to(outside)
        with self.assertRaisesRegex(ValueError, "inside the update bundle"):
            POLICY.check_components(self.app, self.run_tool)

    def test_runs_existing_seal_check_on_extracted_zip(self):
        archive = self.root / "HogHunter.zip"
        archive.touch()
        POLICY.check_archive(archive, run=self.run_tool)
        self.assertEqual(self.calls[0][0], "/usr/bin/ditto")
        self.assertEqual(Path(self.calls[-1][0]).name, "check-mac-identity.sh")
        extracted_app = Path(self.calls[0][1][-1]) / "HogHunter.app"
        self.assertEqual(self.calls[-1][1], (str(extracted_app),))
        self.assertNotEqual(extracted_app, self.app)

if __name__ == "__main__":
    unittest.main()
