#!/usr/bin/env python3
"""Point the loaded Maintain LaunchAgent at another Hog Hunter checkout, and back.

HH-276.  `robotic-vacuum-migrate.sh` is the one-time move off the legacy
`com.jay.*` cleanup jobs.  It is not a safe way to change which checkout the
already-loaded `com.simplewithus.hoghunter.robotic-vacuum` job runs from:  it
overwrites the active plist without backing it up or unloading it first, and
its rollback removes the Hog Hunter job.  This script does only the retarget.

    robotic-vacuum-retarget.py --repo PATH [--dry-run] [--wait-seconds N]
    robotic-vacuum-retarget.py --rollback BACKUP_DIR [--dry-run] [--wait-seconds N]

What a retarget does:

- reads the active plist in ~/Library/LaunchAgents and changes one value, the
  script path in ProgramArguments.  Every other key (StartInterval, RunAtLoad,
  the environment, the log paths) is carried over as it is, so the schedule
  and settings do not change;
- backs up the active plist byte for byte, with what `launchctl print` said
  about the loaded job and a manifest, before it touches anything;
- waits until no tick is running, so a bootout never stops a tick halfway;
- boots the old job out, writes the new plist atomically, and boots it in;
- if the bootstrap fails, or the loaded job does not name the new script,
  puts the backed-up plist back and boots it in again, so the old path keeps
  running;
- never touches the legacy `com.jay.*` labels, any other job, or any setting.

A rollback puts the backed-up plist back byte for byte under the same label
and loads it, if it was loaded before, and checks the loaded job names the
old script again.

The immediate tick.  The plist keeps `RunAtLoad`, so bootstrapping it starts
one scheduler tick at once.  That tick is the same one launchd starts every
`StartInterval` seconds:  it runs at most one cadence, and only one that is
already due (`scripts/vacuum/scheduler.py`), so it changes nothing that the
next ordinary tick would not.  Turning `RunAtLoad` off to avoid it would
change the steady state after every reboot, so it stays as it was.  Proof
that the new checkout runs comes from the next interval tick after that one.

The test seams are environment variables:  HH_RETARGET_LAUNCHCTL,
HH_RETARGET_AGENTS_DIR, HH_RETARGET_BACKUP_ROOT and HH_RETARGET_UID.  Tests
point launchctl at a stub; nothing here should run against a real launchd
from a test.
"""

import argparse
import datetime
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time

LABEL = "com.simplewithus.hoghunter.robotic-vacuum"
SCRIPT_TAIL = os.path.join("scripts", "robotic-vacuum.py")
POLL_SECONDS = 5


class RetargetError(Exception):
    """A refusal or failure, with a message for the person running it."""


def launchctl_path():
    return os.environ.get("HH_RETARGET_LAUNCHCTL", "/bin/launchctl")


def agents_dir():
    return os.environ.get(
        "HH_RETARGET_AGENTS_DIR",
        os.path.join(os.path.expanduser("~"), "Library", "LaunchAgents"),
    )


def backup_root():
    return os.environ.get(
        "HH_RETARGET_BACKUP_ROOT",
        os.path.join(
            os.path.expanduser("~"),
            "Library",
            "Application Support",
            "HogHunter",
            "RoboticVacuum",
            "retarget-backup",
        ),
    )


def domain():
    uid = os.environ.get("HH_RETARGET_UID") or str(os.getuid())
    return "gui/%s" % uid


def service():
    return "%s/%s" % (domain(), LABEL)


def plist_dest():
    return os.path.join(agents_dir(), LABEL + ".plist")


def launchctl(*args):
    return subprocess.run(
        [launchctl_path()] + list(args),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        universal_newlines=True,
        timeout=60,
    )


def loaded_state():
    """(loaded, running, print output) for the job."""
    result = launchctl("print", service())
    if result.returncode != 0:
        return False, False, ""
    running = False
    for line in result.stdout.splitlines():
        if line.strip() == "state = running":
            running = True
            break
    return True, running, result.stdout


def wait_until_idle(wait_seconds):
    deadline = time.monotonic() + wait_seconds
    while True:
        loaded, running, _ = loaded_state()
        if not running:
            return loaded
        if time.monotonic() >= deadline:
            raise RetargetError(
                "A tick is still running after %d seconds; nothing was changed.  "
                "Run again once it ends." % wait_seconds
            )
        time.sleep(POLL_SECONDS)


def read_active():
    dest = plist_dest()
    if os.path.islink(dest):
        raise RetargetError("%s is a symbolic link; refusing to replace it." % dest)
    if not os.path.isfile(dest):
        raise RetargetError(
            "%s does not exist.  This retargets an installed job; it does not install one." % dest
        )
    with open(dest, "rb") as handle:
        raw = handle.read()
    try:
        data = plistlib.loads(raw)
    except Exception as exc:  # plistlib raises several types
        raise RetargetError("%s is not a readable plist (%s)." % (dest, exc.__class__.__name__))
    if not isinstance(data, dict) or data.get("Label") != LABEL:
        raise RetargetError("%s does not hold the %s job." % (dest, LABEL))
    args = data.get("ProgramArguments")
    if (
        not isinstance(args, list)
        or len(args) < 2
        or not isinstance(args[1], str)
        or not args[1].endswith(os.sep + SCRIPT_TAIL)
    ):
        raise RetargetError(
            "%s does not run %s as its second program argument; refusing to guess." % (dest, SCRIPT_TAIL)
        )
    return raw, data


def write_atomically(path, payload):
    directory = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(prefix="." + os.path.basename(path) + ".", dir=directory)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def bootstrap_and_check(script):
    """Load the plist at its destination and confirm the job names `script`."""
    result = launchctl("bootstrap", domain(), plist_dest())
    if result.returncode != 0:
        return "bootstrap exited %d" % result.returncode
    loaded, _, output = loaded_state()
    if not loaded:
        return "the job is not loaded after bootstrap"
    if script not in output:
        return "the loaded job does not name %s" % script
    return None


def bootout_if_loaded(loaded):
    if not loaded:
        return
    result = launchctl("bootout", service())
    if result.returncode != 0:
        raise RetargetError("bootout exited %d; nothing was changed." % result.returncode)


def make_backup_dir():
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    root = backup_root()
    os.makedirs(root, mode=0o700, exist_ok=True)
    path = os.path.join(root, "retarget-" + stamp)
    suffix = 1
    while os.path.exists(path):
        suffix += 1
        path = os.path.join(root, "retarget-%s-%d" % (stamp, suffix))
    os.mkdir(path, 0o700)
    return path


def retarget(repo, dry_run, wait_seconds):
    repo_real = os.path.realpath(repo)
    new_script = os.path.join(repo_real, SCRIPT_TAIL)
    if not os.path.isfile(new_script):
        raise RetargetError("%s does not exist." % new_script)
    raw, data = read_active()
    old_script = data["ProgramArguments"][1]
    if old_script == new_script:
        print("The job already runs %s; nothing to do." % new_script)
        return 0
    updated = dict(data)
    updated["ProgramArguments"] = list(data["ProgramArguments"])
    updated["ProgramArguments"][1] = new_script
    new_raw = plistlib.dumps(updated, fmt=plistlib.FMT_XML)

    print("Job:        %s" % LABEL)
    print("Old script: %s" % old_script)
    print("New script: %s" % new_script)
    if dry_run:
        print("Dry run: nothing changed.")
        return 0

    loaded_before, _, print_before = loaded_state()
    backup = make_backup_dir()
    with open(os.path.join(backup, "active.plist"), "wb") as handle:
        handle.write(raw)
    with open(os.path.join(backup, "loaded.txt"), "w") as handle:
        handle.write(print_before if loaded_before else "not loaded\n")
    manifest = {
        "label": LABEL,
        "dest": plist_dest(),
        "old_script": old_script,
        "new_script": new_script,
        "was_loaded": loaded_before,
        "created": datetime.datetime.now().isoformat(timespec="seconds"),
    }
    with open(os.path.join(backup, "manifest.json"), "w") as handle:
        json.dump(manifest, handle, indent=2)
        handle.write("\n")
    print("Backup:     %s" % backup)

    loaded = wait_until_idle(wait_seconds)
    bootout_if_loaded(loaded)
    write_atomically(plist_dest(), new_raw)
    if not loaded:
        # A job someone unloaded stays unloaded; the plist names the new
        # checkout for whenever it is loaded again.
        print("Retargeted the plist.  The job was not loaded, so it is still not loaded.")
        print("Rollback:   %s --rollback %s" % (sys.argv[0], backup))
        return 0
    problem = bootstrap_and_check(new_script)
    if problem is None:
        print("Retargeted.  The bootstrap starts one ordinary scheduler tick now (RunAtLoad).")
        print("Rollback:   %s --rollback %s" % (sys.argv[0], backup))
        return 0

    # Put the old job back exactly as it was.  The bootout only matters when
    # the new job loaded but named the wrong script; it fails harmlessly when
    # nothing is loaded.
    launchctl("bootout", service())
    write_atomically(plist_dest(), raw)
    restored = bootstrap_and_check(old_script)
    if restored is None:
        raise RetargetError(
            "The new job did not load (%s).  The old plist is back and loaded; backup kept in %s."
            % (problem, backup)
        )
    raise RetargetError(
        "The new job did not load (%s), and reloading the old plist failed too (%s).  "
        "The old plist is back on disk; load it with: launchctl bootstrap %s %s"
        % (problem, restored, domain(), plist_dest())
    )


def rollback(backup, dry_run, wait_seconds):
    manifest_path = os.path.join(backup, "manifest.json")
    saved_path = os.path.join(backup, "active.plist")
    if not (os.path.isfile(manifest_path) and os.path.isfile(saved_path)):
        raise RetargetError("%s is not a retarget backup." % backup)
    with open(manifest_path) as handle:
        manifest = json.load(handle)
    if manifest.get("label") != LABEL:
        raise RetargetError("%s belongs to another job." % backup)
    with open(saved_path, "rb") as handle:
        raw = handle.read()
    old_script = manifest["old_script"]
    print("Job:        %s" % LABEL)
    print("Restore:    %s" % old_script)
    if dry_run:
        print("Dry run: nothing changed.")
        return 0
    loaded = wait_until_idle(wait_seconds)
    bootout_if_loaded(loaded)
    write_atomically(plist_dest(), raw)
    if not manifest.get("was_loaded"):
        print("Restored the plist; it was not loaded before, so it is not loaded now.")
        return 0
    problem = bootstrap_and_check(old_script)
    if problem is not None:
        raise RetargetError(
            "The restored plist is in place but did not load (%s).  Load it with: launchctl bootstrap %s %s"
            % (problem, domain(), plist_dest())
        )
    print("Rolled back.  The bootstrap starts one ordinary scheduler tick now (RunAtLoad).")
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--repo", help="the checkout the job should run from")
    target.add_argument("--rollback", metavar="BACKUP_DIR", help="a backup a retarget made")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--wait-seconds", type=int, default=600)
    args = parser.parse_args(argv)
    try:
        if args.repo:
            return retarget(args.repo, args.dry_run, args.wait_seconds)
        return rollback(args.rollback, args.dry_run, args.wait_seconds)
    except RetargetError as exc:
        print("robotic-vacuum-retarget: %s" % exc, file=sys.stderr)
        return 3


if __name__ == "__main__":
    sys.exit(main())
