#!/usr/bin/env python3
"""Verify the final Sparkle ZIP does not change the identities macOS sees."""

import argparse
from pathlib import Path
import subprocess
import tempfile


# Reviewed production identity policy. Developer ID renewal within this team
# keeps the same requirement. A deliberate identity/packaging migration must
# update this policy in source review, never through an environment override.
TEAM = "CC8UTF7ATG"
APP_ID = "com.simplewithus.hoghunter.macos"
SPARKLE = "Contents/Frameworks/Sparkle.framework/Versions/Current/"
COMPONENTS = {
    "Contents/MacOS/HogHunter": APP_ID,
    SPARKLE + "Autoupdate": "Autoupdate",
    SPARKLE + "Updater.app/Contents/MacOS/Updater": "org.sparkle-project.Sparkle.Updater",
    SPARKLE + "XPCServices/Downloader.xpc/Contents/MacOS/Downloader": "org.sparkle-project.DownloaderService",
    SPARKLE + "XPCServices/Installer.xpc/Contents/MacOS/Installer": "org.sparkle-project.InstallerLauncher",
}
ROOT = Path(__file__).resolve().parent


def expected_requirement(identifier, team):
    return (
        f'identifier {identifier} and anchor apple generic and '
        'certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and '
        'certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and '
        f'certificate leaf[subject.OU] = {team}'
    )


def allowed_requirements(identifier):
    # codesign prints a value bare when it is a plain token and quoted when
    # it is not: the one-word identifier "Autoupdate" prints bare, the team
    # id prints bare because it starts with a letter.  Both spellings are
    # the same requirement, so every spelling combination is allowed.
    identifiers = {identifier, f'"{identifier}"'}
    teams = {TEAM, f'"{TEAM}"'}
    return {expected_requirement(i, t) for i in identifiers for t in teams}


def command(*args):
    output = subprocess.run(args, check=True, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    return output.stdout


def check_components(app, run):
    root = app.resolve(strict=True)
    for relative, identifier in COMPONENTS.items():
        path = (root / relative).resolve(strict=True)
        if root not in path.parents or not path.is_file():
            raise ValueError(f"{relative}: expected a file inside the update bundle")
        architectures = run("/usr/bin/lipo", "-archs", str(path)).split()
        if not architectures or len(architectures) != len(set(architectures)):
            raise ValueError(f"{relative}: missing or invalid architecture list")
        for architecture in architectures:
            details = run("/usr/bin/codesign", "-d", "--arch", architecture, "-r-", str(path))
            prefix = "designated => "
            requirements = [line[len(prefix):] for line in details.splitlines() if line.startswith(prefix)]
            if len(requirements) != 1 or requirements[0] not in allowed_requirements(identifier):
                actual = requirements[0] if len(requirements) == 1 else f"{len(requirements)} designated lines {requirements!r}"
                raise ValueError(
                    f"{relative} ({architecture}): unexpected designated requirement: "
                    f"got {actual!r}, expected {expected_requirement(identifier, TEAM)!r}")


def check_archive(archive, run=command):
    with tempfile.TemporaryDirectory(prefix="hoghunter-verify-update-") as directory:
        run_root = Path(directory).resolve()
        run("/usr/bin/ditto", "-x", "-k", str(archive.resolve(strict=True)), str(run_root))
        app = run_root / "HogHunter.app"
        if app.is_symlink() or not app.is_dir() or sorted(run_root.iterdir()) != [app]:
            raise ValueError("expected exactly one HogHunter.app in the update ZIP")
        check_components(app, run)
        # This existing guard also checks the main bundle id, Developer ID and
        # seal. On the extracted ZIP it checks the actual payload we will ship.
        run(str(ROOT / "check-mac-identity.sh"), str(app))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    args = parser.parse_args()
    try:
        check_archive(args.archive)
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"Update signing policy failed: {exc}\n")
    print("Verified the packaged Hog Hunter and Sparkle signing requirements.")


if __name__ == "__main__":
    main()
