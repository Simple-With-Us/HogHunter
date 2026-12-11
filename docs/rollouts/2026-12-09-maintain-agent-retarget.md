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

## Fleet-OPS owns the plist

The Mac's plist is not the only copy.  Fleet-OPS keeps the canonical one at `automation/mac/launchagents/com.simplewithus.hoghunter.robotic-vacuum.plist`, and the Mac automation sync (`automation/mac/sync/mac-automation-sync.py`) compares every tracked plist with the live copy on each run.  When the bytes differ it writes the Fleet-OPS copy over the live one and reloads the job, whether or not that file changed in Fleet-OPS.  So a path change made only on the Mac, by this script or by hand, lasts until the next sync.  On December 9 a retarget made before Fleet-OPS changed was put back about five minutes later, which is how this was found (Jet, Zulip `HH-274 Maintain store temp files`).

Three rules follow:

- **Change Fleet-OPS first.**  Any change to this job's path, schedule or settings lands in the Fleet-OPS plist before anything changes on the Mac.  Fleet-OPS #398 (`84d8a96a`) points the canonical copy at the managed runtime.
- **Switch after the merge, before the next sync.**  The sync's own reload does not take the housekeeper lock and does not wait for a running tick.  For a switch that does, run this script after the Fleet-OPS change merges and before the next sync, and check that it writes the same bytes as the Fleet-OPS blob.  The sync then finds the live copy already matching and only checks that the job is loaded.
- **Roll back through Fleet-OPS.**  `--rollback` alone is undone at the next sync, because the sync puts the Fleet-OPS copy back.  A rollback reverts the Fleet-OPS change first, then switches the same way.

## Running it

This changes a background job on the owner's Mac.  Jet ran route A on December 9 after Fleet-OPS #398 merged, finishing at 6:22 PM with the live plist byte-identical to the Fleet-OPS blob (`c6d2636b`).

Runtime proof, as Jet read it on the Mac over SSH with no manual tick, sync or further switch:

- The first ordinary scheduled run from the managed runtime exited 0 at 6:27 PM.  The managed receipt named Hog Hunter `main` at `87fc4c4f`.
- The next natural Fleet-OPS sync (run 56, logged at 7:04 PM) mirrored Fleet-OPS `84d8a96a` and installed 0 plists, with 0 drift.  The loaded path and the live plist (`c6d2636b`) were unchanged after it, with the 300-second interval and last exit 0.
- The HH-274 sweep of stale temp files ran on the managed runtime's first run, before the 6:04 PM revert, and removed six files.

The routes:

**A. Managed checkout (HH-276).**

1. From the exact reviewed main revision containing the updater, use
   `python3 scripts/maintain-runtime.py --stage <full-reviewed-main-sha>`.
   It stages a separate runtime at `~/apps/lanes/_managed/hoghunter/maintain-runtime` and prints the launcher path.  Verify the staged commit; this command neither edits the integration checkout nor loads a job.
2. Land the same path in the Fleet-OPS plist first (see Fleet-OPS owns the plist; done in Fleet-OPS #398).  Then, from the same reviewed source and before the next sync, run
   `python3 scripts/robotic-vacuum-retarget.py --repo "$HOME/apps/lanes/_managed/hoghunter/maintain-runtime" --dry-run`.
   Compare the old and new paths before running without `--dry-run`, and check the result is byte-identical to the Fleet-OPS blob.  Keep the backup path it prints.
3. The shims in `scripts/shims/` find the repository through `HOGHUNTER_REPO`, or `~/Code/HogHunter` when it is unset.  Check whether anything still calls them, and set the variable where it does.
4. Proof: after the bootstrap tick, wait for the next interval tick.  It counts when `launchctl print` names the managed path, the log shows that tick finished with exit 0, the managed `current.json` receipt and activation log name the expected `main` commit, and the HH-274 sweep of stale temp files (`prune_stale_temps`) has run, so the leftover `partial-run.json.*.tmp` files are gone.
5. Rollback: revert the Fleet-OPS change (#398), then, after that revert merges and before the next sync, run `python3 scripts/robotic-vacuum-retarget.py --rollback <backup dir>`.  Check the restored bytes match the reverted Fleet-OPS blob; if they do not, the next sync replaces them.  A `--rollback` with no Fleet-OPS revert is undone at the next sync.

**B. Switch the integration tree.**  `git -C ~/Code/HogHunter switch main`.  code-main-keeper then keeps it current.  This needs no script, but it breaks again whenever someone leaves the tree on a branch.  Since #398 it also needs the Fleet-OPS plist to name `~/Code/HogHunter` again.


### Automatic updates

The existing 300-second LaunchAgent runs the managed launcher instead of
the integration checkout.  Each tick reads the public Hog Hunter
`refs/heads/main` with a bounded unauthenticated fetch.  The first stage
requires an exact expected main SHA.  Subsequent ticks accept only commits
that descend from the active revision.  The managed bare Git store is private,
and no credentials, hooks, user Git configuration, working branches, or
second LaunchAgent are needed.

The launcher stages a content-addressed snapshot of `scripts/` and `config/`.
It rejects bad archive paths and links, requires the scheduler and policy
files, requires the packaged policy to be a UTF-8 JSON object, checks
Python syntax, and probes the scheduler’s `--help` and the
updater payload with an isolated home before changing the pointer.  These
probes return before the Maintain store opens; they are not scheduler ticks. 
The atomically replaced pointer affects only
the next exec: a running tick keeps the same physical script and helper files.
If the network, ancestry, staging, or preflight fails, the last known good
revision still runs on that tick.  No update rewrites a working checkout, and
no tick is retried after exec as the first attempt may already have done work.

The policy check (HH-277) is `validate_policy` in `maintain-runtime.py`.  CI runs it on the packaged `config/robotic-vacuum.json` through
`scripts/test-maintain-runtime.py`, and that is what keeps a bad policy off
`main`.  The launcher staged for the December 9 switch predates the check and
gets it only when it is next replaced by the reviewed procedure below.  Until
then it still activates such a tree: a newer planner's refusal reads as a
deferral, and the launcher stages the tip with its own older code.  The check
never revisits the active revision, and it does not look inside the object's
sections.

The installed launcher conducts one bounded fetch and retains sole
authority to activate a validated receipt and dispatch cleanup.  If main
moved, it starts the active revision’s updateable `maintain-runtime.py` as a
bounded planner for that exact fetched commit; that planner uses the same
local Git objects without another fetch.  The planner cannot start
cleanup or activate a revision through its protocol; it reports a staged
candidate, which the stable launcher checks against fetched main and then
activates.  Startup probes require a versioned response to a fresh challenge;
an empty module, no-op, or bare success is not a passing probe.  The
launcher accepts at most 1 KiB of protocol stdout, with a fixed deadline
and no stderr forwarding.  A flood, hang or bad response is not
activated; the child process group is stopped and the leader is reaped.

A missing, broken, or malformed planner cannot stop maintenance or strand
future fixes.  The stable launcher stages the verified tip itself after
a failed plan, an explicit deferral, or a stale response.  It does not
repeat the fetch.  If the stable path also fails before dispatch, the
verified baseline still gets one run.  Best-effort launcher diagnostics
include what advanced or why staging was deferred; a full log disk
cannot prevent scheduler dispatch.  Cleanup is exec’d exactly once, outside
the fallback; a scheduler failure after activation is never interpreted as
permission to repeat cleanup or automatically reverse the active release.
The installed bootstrap is a reviewed deployment artifact.  If that stable
code itself needs replacing, stage a fresh managed root from reviewed main
and use the same retarget procedure and backup to switch it; never rewrite a
running launcher in place.  Changes to the planner ABI must keep the installed
bootstrap’s challenge and planner protocol compatible until that switch;
an incompatible planner is not activated.

The source accepted here is the repository’s protected main tip, not a second
independent review channel.  The required macOS CI job runs the updater and
retarget fixtures as well as the separate release-safety job.

A merge that leaves both source trees unchanged advances the main receipt
without staging another copy or rerunning probes.  New archives are limited
to 12 MiB and staging will not deliberately consume the final 256 MiB of
free disk space; the deferred update log names the candidate and reason. 
The updater does not delete older trees, because existing script references
or recovery work may still use them.  This is a free-space guard, not a fixed
release count that stops future updates on a healthy disk.  An ordinary tick
after rollout is the runtime receipt; a green fixture or activation message
alone is not.

Rollback of the **retarget** means a failed switch can restore the previous
plist and loaded job instead of silently leaving cleanup disabled.  It does
not revert `main` or change the working checkout.  For a failed code release,
land its fix or revert on `main` so the next validated descendant advances
normally; use the documented retarget rollback if the scheduler itself needs
to return to the prior job before then.  That rollback starts with a revert of
the Fleet-OPS plist, as route A step 5 says, or the next sync undoes it.
