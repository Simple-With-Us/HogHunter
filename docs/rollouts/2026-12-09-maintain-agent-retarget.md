# Maintain Agent Retarget (HH-276)

## Why

The Mac's Maintain LaunchAgent, `com.simplewithus.hoghunter.robotic-vacuum`, runs `~/Code/HogHunter/scripts/robotic-vacuum.py`.  That checkout is the owner's integration tree, and on December 9 it was on a merged peer branch at `8d51ea4`.  So merged script fixes such as HH-269 and HH-274 never reached the job.  Jet confirmed this read-only on the Mac.

`scripts/robotic-vacuum-migrate.sh` cannot safely move an installed job to another checkout.  It is the one-time move off the legacy `com.jay.*` jobs: it overwrites the active plist without backing it up or unloading it first, and its rollback removes the Hog Hunter job (Jet's review, Zulip `HH-274 Maintain store temp files`).

## What changed

`scripts/robotic-vacuum-retarget.py` changes only the checkout an installed job runs from.

- It changes one value in the active plist, the script path in `ProgramArguments`, and carries every other key over unchanged, so the schedule, `RunAtLoad`, the environment and the log paths do not change.
- Before it touches anything, it backs up the active plist byte for byte, together with what `launchctl print` said about the loaded job and a manifest.  The backup goes under `~/Library/Application Support/HogHunter/RoboticVacuum/retarget-backup/`.
- It waits up to `--wait-seconds` (600) until no tick is running, so it never boots out a tick halfway, and changes nothing if one is still running.
- It boots the old job out, writes the new plist atomically and boots it in, then checks that the loaded job names the new script.  Everything after the bootout runs inside one guard.  Any failure there, whether an error `launchctl` returns or an exception such as a failed write or a `launchctl` timeout, reads the job's real state and puts the previous plist back, loaded as it was.  A `launchctl` call that timed out is judged by reading the state back, never by its exit code alone, so a bootstrap that timed out after loading the job still counts.  A rollback uses the same guard: if it fails, the retargeted job stays in place and loaded.
- A job that was not loaded stays unloaded.
- It never touches the legacy `com.jay.*` labels, any other job or any setting.
- `--rollback BACKUP_DIR` puts the backed-up plist back byte for byte under the same label, loads it if it was loaded before, and checks that the loaded job names the old script.
- `--dry-run` prints the change and does nothing else.

`scripts/test-robotic-vacuum-retarget.py` runs all of this against a stub `launchctl` in CI.  No test reaches a real launchd.

### The immediate tick

The plist keeps `RunAtLoad`, so the bootstrap starts one scheduler tick at once.  That tick is the same one launchd starts every 300 seconds: it runs at most one cadence, and only one that is already due (`scripts/vacuum/scheduler.py`).  It changes nothing that the next ordinary tick would not.  Turning `RunAtLoad` off would change the steady state after every reboot, so it stays.  Proof that the new checkout runs comes from the interval tick after it.

### The housekeeper lock

Checking that no tick is running and booting the job out are two separate `launchctl` calls, so an interval tick could start between them (Kody on #465).  The script therefore holds the same housekeeper lock the ticks take (`~/.claude-disk-janitor/.housekeeper.lock`, through `scripts/vacuum/lock.py`) from before the idle check until the switch ends, rollback included.  A tick that starts in that window finds the lock held and steps aside instead of cleaning, records no run and tries again at the next interval.  So the bootout can only stop a tick that is not cleaning.  The bootstrap's `RunAtLoad` tick steps aside the same way when it starts before the lock is released.  If a cleaning run holds the lock for longer than `--wait-seconds`, nothing changes.

## Running it (waits for the owner)

This changes a background job on the owner's Mac, so nothing here has run there.  The owner chooses one route:

**A. Managed checkout (HH-276).**

1. Create a checkout that stays on `main`, outside the owner's integration tree, such as `~/apps/lanes/_managed/hoghunter/maintain-runtime`, detached at `origin/main`.  Settle how it is kept current before relying on it.  The AFC runtime under `~/apps/lanes/_managed/fleet/` is the model.
2. From that checkout: `python3 scripts/robotic-vacuum-retarget.py --repo <checkout> --dry-run`, then the same command without `--dry-run`.  Keep the backup path it prints.
3. The shims in `scripts/shims/` find the repository through `HOGHUNTER_REPO`, or `~/Code/HogHunter` when it is unset.  Check whether anything still calls them, and set the variable where it does.
4. Proof: after the bootstrap tick, wait for the next interval tick.  It counts when `launchctl print` names the managed path, the log shows that tick finished with exit 0, the checkout is at the `main` commit, and the HH-274 sweep of stale temp files (`prune_stale_temps`) has run, so the leftover `partial-run.json.*.tmp` files are gone.
5. Rollback: `python3 scripts/robotic-vacuum-retarget.py --rollback <backup dir>`.

**B. Switch the integration tree.**  `git -C ~/Code/HogHunter switch main`.  code-main-keeper then keeps it current.  This needs no script, but it breaks again whenever someone leaves the tree on a branch.
