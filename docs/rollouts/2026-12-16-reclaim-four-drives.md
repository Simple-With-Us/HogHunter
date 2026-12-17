# Reclaim Four Drives, and Keep Maintain Reclaiming on Its Own (HH-285, 2026-12-16)

Owner request, Wed, Dec 16, 2026, in the Z Code session, with a DaisyDisk screenshot of Macintosh HD that showed `cli` at 26.4 GB, 25.9 GB of it under `rollout`: "aggressively clean disk space on both drives on mac and both on server.  teach hog hunter to do a better job of doing this automatically and in its on demand features for anything that can't be automatic so that I don't need agents every time.  also, on the mac, there is a folder in a zcode folder called CLI and rollout inside that which is like 25gb on internal drive and idk why or if still needed."

This record is the living one for the issue.  It covers the one-off reclaim and the first three changes; the later ones are added here as they land.

## What the Four Drives Held

Measured with `df` on each host, before the work and again at 7:12 PM Central.

| Volume | Before | After | What went |
|---|---|---|---|
| Mac internal, `/System/Volumes/Data` (460 GB) | 72 GiB free | 95.5 GiB free | Seven Z Code model-io debug logs, 24 GB |
| Mac `/Volumes/External` (931 GB) | 215 GiB free | 265.8 GiB free | Eleven idle `mm-dd` staged build roots, about 52 GiB |
| Server `/` (300 GB) | 92 GiB available | 92.8 GiB available | Nothing: the engine's scan found nothing regenerable under its rules |
| Server `/mnt/fleet-extra` (245 GB) | 41 GiB available | 108.4 GiB available | 113 merged lanes, retired through `lane prune` |

Every delete stayed inside the standing rules: no lane with unpushed or uncommitted work, no keep marker, nothing in the Trash, no iCloud item, and no volume prune.

**The folder the owner asked about.** `~/.zcode/cli/rollout` holds Z Code's raw model request and response recordings, one `model-io-<session>.jsonl` per chat, written by the model-io recorder.  They are debug logs.  A chat's own history is in `~/.zcode/cli/db`, not there.  Seven files held 24 GB.  Z Code 3.19.0's recorder caps a log at 64 MiB and keeps the three newest when a new chat starts (read in its source on the server); why the Mac's logs were larger than that was not determined.  They were not needed, and they are gone.  The third change below makes the engine clear such logs itself.

## What Was Wrong on the Mac

The Mac's Maintain tick had reclaimed nothing for a day.  Its log said "scheduler tick exceeded 900s; exiting so the next tick can run" on tick after tick, and "watchdog could not check the alerts: the tick never finished its imports".

1. **One tick had no watchdog at all.** The watchdog was armed after three repository imports that were called leaf modules.  `vacuum.config` is not a leaf: importing any name from the package runs `vacuum/__init__.py`, which imports `vacuum.models`.  The Maintain runtime sits on the external drive, and on a host at load 215 with its swap full one tick spent 45 minutes and more inside those imports: no watchdog, no log line, no banner, and launchd starting no second tick.
2. **The lane doctor took the whole tick.** A watch tick that runs under pressure hands its steps 780 s of work budget.  The lane doctor's wait is the smaller of its adaptive timeout (up to 900 s) and what remained, so on the same afternoon it took all 713 s that were left.  The dependency step then failed on its own budget check, and lane retirement, which ran after it, was recorded "step not started".  The same doctor took 102 s once the load fell.

## What Changed

- **The watchdog is armed first** (`scripts/maintain.py`).  Everything above the arm uses the standard library alone, including three small copies of what the watchdog needs from the repository: `_TICK_WATCHDOG_SEC`, `_maintain_data_dir()` and `_owned_work_stopped()`.  The repository's imports follow the arm.  Tests hold each copy to its original, fail when a repository import sits above the arm, and show the wedge as it happened.
- **Each lane step gets a share of the time** (`scripts/vacuum/engine.py`).  A lane step with steps after it gets half of the work budget that remains; the last one gets all of it.  Within its step the lane doctor may take at most half (`lanes.load_report` takes `max_seconds`), and a doctor that overruns falls back to its cached report, which every step reason now names.  The step ends as ran and incomplete, not failed, and keeps the bytes it had freed.
- **Retirement runs before the dependency sweep** (`scripts/vacuum/config.py`).  Under pressure a merged lane is the better thing to clear first, and it does not depend on the doctor finishing.
- **A removal gets its whole wait or none** (`scripts/vacuum/janitor.py`).  With less than `REMOVAL_SECONDS` (120 s) left, the lanes that remain are left whole for the next run and the step reports itself incomplete.
- **Z Code's model-io logs are an `agent-state` delete target** (`scripts/hoghunter-clean`).  A log goes once it has been idle a day (`ZCODE_MODEL_IO_IDLE_MIN`) and nothing holds it open, by file and never by folder: only plain files named `model-io-*.jsonl` under `~/.zcode/cli/rollout` or `~/.zcode/cli/debug` qualify.  A chat still recording touches its log on every turn.  Nothing reads a log's contents.  The delete rechecks the file's identity, its idle time and its handles.  `config/reclaim-policy.json` and `docs/DEV-CLEANUP-PLAYBOOK.md` say so too.

A single step run by hand (`run_single_step`) still gets the whole budget: the shares are for a tick that has several steps to get through.

## Known Limits

- When `hoghunter_reclaim` uses its full 600 s, about 180 s remain for the lane steps.  Retirement then has 90 s and the doctor 45 s, so on a calm Mac the doctor is cut off and the steps run on the cached report.  The cache is refreshed by janitor runs, where retirement starts with nearly the whole budget.  The reclaim step's order and rule are unchanged on purpose.
- The server's `maintain.py` still lists merged lanes rather than retiring them; that is a separate change with its own issue.
- `~/.zcode/cli/log`, `~/.zcode/cli/db` and the rest of `~/.zcode` are not touched.  Only the two folders above are read, and only for the recorder's file names.

## Verification

Run in the lane on the server, under Python 3.14.

- `python3 scripts/test-robotic-vacuum.py`: 639 passed (2 skipped).  The eight tests of `TestLaneStepShares` fail on the four vacuum source files as they were on `main`, and the three new tests of `TestTickWatchdog` fail on that `maintain.py` (two failures and one error of the class's 20).
- `python3 scripts/test-maintain-runtime.py`: 29 passed.
- `python3 scripts/test-hoghunter-clean.py`: 364 passed.  The three model-io tests fail on the engine as it was on `main`: the rule offered no log.
- `python3 scripts/check-agents-size.py`: 38,905 raw bytes, about 10,150 bytes of headroom.

Not run on the Mac before the merge: the tick itself.  The Maintain runtime retargets to `main` on its own, and what the first ticks after the merge did is recorded here once they have run.

## Still To Come

- The engine does not read `/Volumes/External/mm-dd`, which sits outside the home volume, so the 52 GiB it held needed a person; it needs a staged root gated by its own volume's free space.
- The on-demand Disk Cleaner lists these logs and that staged build output only once the Swift scanner knows them.
- The server's merged lanes need a retirement strategy that runs on its own.
- Left for the owner to decide, because both are in use or are not regenerable by a rule: the 8.27 GB `localhost/botfleet/cua-local-vm:driver-0.20.0-v8` image on the server, and 3.6 GB of scratch under the server's `/tmp`.
- On the Mac: two video working copies (`vc-901`, `vc-902`, about 99 GiB) wait on a byte comparison, and six `mm-dd` roots were kept because their `.git/index` had just been rewritten; they are eligible a day later.
