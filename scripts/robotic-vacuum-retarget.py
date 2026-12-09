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
- if anything after the bootout fails, an error launchctl returns or an
  exception (a failed write, a launchctl timeout), it reads the job's real
  state and puts the backed-up plist back, loaded as it was, so the old path
  keeps running.  An ambiguous launchctl outcome is settled by reading the
  state back, never by its exit code alone;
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
import contextlib
import datetime
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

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


def run_launchctl(*args):
    """The exit code, or None when the outcome is unknown (timeout, OS error)."""
    try:
        return launchctl(*args).returncode
    except (subprocess.TimeoutExpired, OSError):
        return None


LOADED, NOT_LOADED, UNKNOWN = "loaded", "not loaded", "unknown"


def query():
    """(state, running, print output).  A print that times out is UNKNOWN."""
    try:
        result = launchctl("print", service())
    except (subprocess.TimeoutExpired, OSError):
        return UNKNOWN, False, ""
    if result.returncode != 0:
        return NOT_LOADED, False, ""
    running = any(line.strip() == "state = running" for line in result.stdout.splitlines())
    return LOADED, running, result.stdout


DEFAULT_LOCK = "~/.claude-disk-janitor/.housekeeper.lock"


@contextlib.contextmanager
def housekeeper_lock(wait_seconds):
    """Hold the housekeeper lock the ticks take, for the whole switch.

    Checking that no tick is running and booting the job out are two
    separate calls, so an interval tick can start between them (Kody on
    #465).  With the lock held, such a tick steps aside instead of cleaning,
    records no run and tries again at the next interval, so the bootout can
    only stop a tick that is not cleaning.  The bootstrap's RunAtLoad tick
    steps aside the same way when it starts before the lock is released.
    """
    here = os.path.dirname(os.path.abspath(__file__))
    if here not in sys.path:
        sys.path.insert(0, here)
    from vacuum.lock import HousekeeperLock, LockHeld

    path = Path(os.path.expanduser(os.environ.get("HH_RETARGET_LOCK", DEFAULT_LOCK)))
    # HOUSEKEEPER_LOCK_OWNER=1 is the lock's re-entrancy marker for a process
    # that already holds it.  This command is never that process, and an
    # inherited marker would make HousekeeperLock skip acquiring altogether
    # (Kody on #465), so it is cleared:  this command always takes the lock
    # for itself.  If a parent really holds it, the take fails as held.
    os.environ.pop("HOUSEKEEPER_LOCK_OWNER", None)
    deadline = time.monotonic() + wait_seconds
    while True:
        lock = HousekeeperLock(path)
        try:
            lock.__enter__()
            break
        except (LockHeld, TimeoutError):
            if time.monotonic() >= deadline:
                raise RetargetError(
                    "The housekeeper lock stayed held for %d seconds; nothing was changed.  "
                    "Run again once the cleaning run ends." % wait_seconds
                )
            time.sleep(POLL_SECONDS)
    try:
        yield
    finally:
        lock.__exit__(None, None, None)


def wait_until_idle(wait_seconds):
    """Whether the job is loaded, once no tick is running.  Changes nothing."""
    deadline = time.monotonic() + wait_seconds
    while True:
        state, running, _ = query()
        if state == UNKNOWN:
            raise RetargetError("launchctl print did not answer; nothing was changed.")
        if not running:
            return state == LOADED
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


def on_disk():
    try:
        with open(plist_dest(), "rb") as handle:
            return handle.read()
    except OSError:
        return None


def bootstrap_and_check(script):
    """Load the plist at its destination; None when the loaded job names `script`.

    The bootstrap's exit code is not trusted either way:  the job's real
    state is read back after it, so a bootstrap that timed out after loading
    the job counts, and one that claimed success without loading does not.
    """
    code = run_launchctl("bootstrap", domain(), plist_dest())
    state, _, output = query()
    if state == LOADED and script in output:
        return None
    how = "timed out" if code is None else "exited %d" % code
    if state == LOADED:
        return "bootstrap %s and the loaded job does not name %s" % (how, script)
    return "bootstrap %s and the job is %s" % (how, state)


def put_back(raw, script, loaded):
    """Return the job to `raw` on disk and `loaded`, checking the real state first.

    Returns a sentence saying where things ended up.  Never raises.
    """
    try:
        state, _, output = query()
        intact = on_disk() == raw
        if intact:
            if loaded and state == LOADED and script in output:
                return "The previous job is in place, unchanged."
            if not loaded and state == NOT_LOADED:
                return "The previous plist is in place and, as before, not loaded."
        if state != NOT_LOADED:
            run_launchctl("bootout", service())
        if not intact:
            # Only ever an atomic replace:  a plain write that fails partway
            # would truncate the live plist.  When the prior bytes are
            # already on disk nothing is written at all.
            try:
                write_atomically(plist_dest(), raw)
            except Exception as exc:
                return "Could not write the previous plist back (%s); the copy in the backup is intact." % (
                    exc.__class__.__name__,
                )
        if not loaded:
            return "The previous plist is back and, as before, not loaded."
        problem = bootstrap_and_check(script)
        if problem is None:
            return "The previous plist is back and loaded."
        return "The previous plist is back on disk but did not load (%s).  Load it with: launchctl bootstrap %s %s" % (
            problem,
            domain(),
            plist_dest(),
        )
    except BaseException as exc:  # the report must still reach the person
        return "Putting the previous job back stopped (%s); the copy in the backup is intact." % (
            exc.__class__.__name__,
        )


def describe(exc):
    if isinstance(exc, RetargetError):
        return str(exc)
    text = str(exc)
    return exc.__class__.__name__ + (": " + text if text else "")


def switch(target_raw, target_script, prior_raw, prior_script, loaded):
    """Move the job from the prior plist to the target one, or put the prior back.

    Everything after the first change runs inside one guard:  any failure,
    an error a call returns or an exception it raises, ends in put_back()
    to the prior bytes and loaded state, which reads the real state first.
    """
    try:
        if loaded:
            code = run_launchctl("bootout", service())
            if code != 0:
                state, _, _ = query()
                if state != NOT_LOADED:
                    raise RetargetError(
                        "bootout %s and the job is %s"
                        % ("timed out" if code is None else "exited %d" % code, state)
                    )
        write_atomically(plist_dest(), target_raw)
        if not loaded:
            return None
        problem = bootstrap_and_check(target_script)
        if problem is not None:
            raise RetargetError(problem)
        return None
    except BaseException as exc:
        return "%s.  %s" % (describe(exc), put_back(prior_raw, prior_script, loaded))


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

    state_before, _, print_before = query()
    if state_before == UNKNOWN:
        raise RetargetError("launchctl print did not answer; nothing was changed.")
    backup = make_backup_dir()
    with open(os.path.join(backup, "active.plist"), "wb") as handle:
        handle.write(raw)
    with open(os.path.join(backup, "loaded.txt"), "w") as handle:
        handle.write(print_before if state_before == LOADED else "not loaded\n")
    manifest = {
        "label": LABEL,
        "dest": plist_dest(),
        "old_script": old_script,
        "new_script": new_script,
        "was_loaded": state_before == LOADED,
        "created": datetime.datetime.now().isoformat(timespec="seconds"),
    }
    with open(os.path.join(backup, "manifest.json"), "w") as handle:
        json.dump(manifest, handle, indent=2)
        handle.write("\n")
    print("Backup:     %s" % backup)

    with housekeeper_lock(wait_seconds):
        loaded = wait_until_idle(wait_seconds)
        failure = switch(new_raw, new_script, raw, old_script, loaded)
    if failure is not None:
        raise RetargetError("The retarget did not complete: %s  Backup kept in %s." % (failure, backup))
    if loaded:
        print("Retargeted.  The bootstrap starts one ordinary scheduler tick now (RunAtLoad).")
    else:
        print("Retargeted the plist.  The job was not loaded, so it is still not loaded.")
    print("Rollback:   %s --rollback %s" % (sys.argv[0], backup))
    return 0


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
        saved = handle.read()
    old_script = manifest["old_script"]
    current_raw, current = read_active()
    current_script = current["ProgramArguments"][1]
    print("Job:        %s" % LABEL)
    print("Restore:    %s" % old_script)
    if dry_run:
        print("Dry run: nothing changed.")
        return 0
    with housekeeper_lock(wait_seconds):
        loaded = wait_until_idle(wait_seconds)
        want_loaded = bool(manifest.get("was_loaded"))
        if loaded and not want_loaded:
            raise RetargetError(
                "The job was not loaded when the backup was taken but is loaded now; nothing was changed.  "
                "Unload it first if that is what you want."
            )
        if want_loaded and not loaded:
            # Load the restored plist even though the current one is not loaded:
            # the backup says the job ran.  A failure leaves the current plist
            # back on disk, unloaded, as it was.
            try:
                write_atomically(plist_dest(), saved)
                problem = bootstrap_and_check(old_script)
                if problem is not None:
                    raise RetargetError(problem)
            except BaseException as exc:
                raise RetargetError(
                    "The rollback did not complete: %s.  %s"
                    % (describe(exc), put_back(current_raw, current_script, False))
                )
        else:
            failure = switch(saved, old_script, current_raw, current_script, loaded)
            if failure is not None:
                raise RetargetError("The rollback did not complete: %s" % failure)
    if want_loaded:
        print("Rolled back.  The bootstrap starts one ordinary scheduler tick now (RunAtLoad).")
    else:
        print("Restored the plist; it was not loaded before, so it is not loaded now.")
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
