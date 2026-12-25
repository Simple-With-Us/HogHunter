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

## Xcode Kept Its Build Cache on the External Volume

After the one-off reclaim the Mac's external volume still held 24.6 GB that nothing had offered: Xcode's DerivedData, where Xcode's own setting keeps it.  Xcode's Locations > Derived Data setting (`IDECustomDerivedDataLocation` in `~/Library/Preferences/com.apple.dt.Xcode.plist`) named `/Volumes/External/Excluded/Xcode/DerivedData`: six project folders of 2 to 6 GB, built between Dec 13 and Dec 16 at 2:17 AM, and four shared caches of about 1 GB each.  Xcode leaves the default `~/Library/Developer/Xcode/DerivedData` in place, empty, when its setting names another folder.

Two things read only the default:

1. **`hoghunter-clean`'s `xcode-artifacts` rule** listed the children of the default folder and nothing else.
2. **The Vacuum's `xcode_derived_data` step** ("Clear Xcode build cache") read Xcode's setting only when the default folder did not exist.  The default existed and was empty, so every full run answered "cleared 0 DerivedData project folders, kept 0 in use or changed recently".

What changed:

- **`xcode-artifacts` reads both folders** (`scripts/hoghunter-clean`).  The default folder is read as before.  The setting's folder is read only through its own gates: the path is its own real path with no link in it, a folder of this user's that is not a mount point, on a local disk (the engine reads `/sbin/mount`'s table and refuses a share, an unreadable table and a path no line names), outside `~/apps` and `~/Code` by real path, with no keep marker above it.  Each child must be positively Xcode's: nothing but Xcode's own entries at the top, none a link or another user's; Build and SourcePackages holding nothing Xcode and SwiftPM did not write; Xcode's `info.plist` beside a Build, or, for a resolution that never reached a build (three of the six project folders held only Logs and SourcePackages), Logs and SourcePackages with SwiftPM's `workspace-state.json`; the four shared caches by their exact names.  A child goes once nothing in it changed for 90 minutes, nothing holds it open and no build runs, and the delete asks every gate again right before it happens, Xcode's setting included.  The setting's folder and the child are pinned as found, by device and inode, and the delete runs through descriptors checked against that pin.  The setting's folder is pinned before its gate, and each child's pin must hang from it, so a folder put in its place after the gate offers nothing.  `config/reclaim-policy.json`, `docs/DEV-CLEANUP-PLAYBOOK.md`, `docs/agent-notes-detail.md` and `AGENTS.md` say the same.
- **The step follows the setting** (`scripts/vacuum/engine.py`).  `_xcode_derived_data_path` takes the folder Xcode's setting names when that is a DerivedData folder, and the default folder otherwise.  Its gates are the older step's and are unchanged (no open-handle check, no identification), as `The Vacuum's Older Steps` in the playbook records.

The step that runs this rule, `hoghunter_reclaim`, belongs to the `full` cadence, every four hours, and the rule is safe tier, so it applies in either band.  The first full run after this lands is the proof on the Mac.

## The Step Reports The Setting's Folder (2026-12-24)

Jet read the first full run on the new code (Dec 17) and asked why the older step could still clear a child the `xcode-artifacts` rule refuses.  It could.  From #485 `_xcode_derived_data_path` took the setting's folder, and the step's only gates are age, the keep marker, the link check and the build check; the order #486 gave the run puts reclaim first, but it makes the second step ask nothing of the first.  So the step reports that folder and clears none of it (`_report_idle_children`): its reason counts the child folders idle 90 minutes and names the Hog Hunter disk reclaim step, and the setting's folder is the `xcode-artifacts` rule's alone.  The same answer is given when that folder's path is typed in Settings > Maintenance (`_same_folder`), because typing it is how the deleting would have come back.  The default folder keeps the step's older behavior, also when Xcode's setting names it (`_is_default_derived_data`).

Jet's review of the first head found the hole that left: a typed path fell back to the older behavior whenever the look at Xcode's setting failed or timed out, named no folder the step may compare with, or the two folders could not be compared, so one failed `defaults read` put the deleting back within reach of that folder.  The step now needs a known answer before it clears a typed folder: the setting names another folder, or names none.  Anything else reports for that run and says why, before and after a reclaim that refused the same child.

Kody's review of the PR's second head found the code and the docs disagreeing on the default folder: the step reported it whenever Xcode's setting named it, while the docs said the default kept the older behavior.  The fleet's PR Autofix answered first (`b811df5b`, seat MA): the default folder is cleared as before when the setting names it (`_is_default_derived_data`), the default-folder tests no longer read the host's own setting, and the reason counts child folders, because the folder also holds Xcode's shared caches.  Kody's next pass asked for the typed default folder to be covered by a test, for the one sibling test that still read the host's setting, and for this record and the step's docstring to state the exception; the commit after it does that.

## The Rows The Cleaner Lists (2026-12-19)

The on-demand half was written in the lane and left uncommitted when the Z Code chat that wrote it ran out of context.  OpenCode took it, with review fixes (a type error in the volume refusal, cached resource values in the idle check, `/private/var` paths, hyphenated project names), and landed it as #491 (`f9e9a43`), which closed HH-285.  The salvage branch that PR's description names holds the lane's base commit and not these files, so this is the record of what they do; the mechanism is in § Automatic Disk Clean — Detail of `docs/agent-notes-detail.md`.

- **Off-volume DerivedData.**  The Disk Cleaner lists, unticked and row by row, each project folder and shared cache in the folder Xcode's setting names and each root staged under `/Volumes/External/mm-dd`.  A row appears only for what is positively Xcode's, and the clean asks every question again.  A row on another drive says that the safety snapshot does not cover it and that it goes to that drive's own Trash.
- **Z Code's model-io logs.**  Each `model-io-*.jsonl` under `~/.zcode/cli/rollout` or `~/.zcode/cli/debug` that has been idle an hour is an AI & Agent Junk row, unticked; the clean asks the idle time again.
- **The phone** lists both kinds under its existing cleaner opt-in, also unticked.  No route or opt-in changed.

## Known Limits

- When `hoghunter_reclaim` uses its full 600 s, about 180 s remain for the lane steps.  Retirement then has 90 s and the doctor 45 s, so on a calm Mac the doctor is cut off and the steps run on the cached report.  The cache is refreshed by janitor runs, where retirement starts with nearly the whole budget.  The reclaim step's order and rule are unchanged on purpose.
- The Vacuum's older `xcode_derived_data` step still clears by age in the default DerivedData folder, also when Xcode's setting names that folder, and in a path typed in Settings > Maintenance while Xcode's setting is known to name another folder or none, or the typed path is the default folder.  Any other folder Xcode's setting names is only reported there, and `_derived_data_dir_problem` keeps each folder the step may clear to a real DerivedData folder that is not the home folder or one of its parents.
- The server's `maintain.py` still lists merged lanes rather than retiring them; that is a separate change with its own issue (HH-286).
- `~/.zcode/cli/log`, `~/.zcode/cli/db` and the rest of `~/.zcode` are not touched.  Only the two folders above are read, and only for the recorder's file names.

## Verification

Run in the lane on the server, under Python 3.14.

- `python3 scripts/test-robotic-vacuum.py`: 639 passed (2 skipped).  The eight tests of `TestLaneStepShares` fail on the four vacuum source files as they were on `main`, and the three new tests of `TestTickWatchdog` fail on that `maintain.py` (two failures and one error of the class's 20).
- `python3 scripts/test-maintain-runtime.py`: 29 passed.
- `python3 scripts/test-hoghunter-clean.py`: 364 passed.  The three model-io tests fail on the engine as it was on `main`: the rule offered no log.
- `python3 scripts/check-agents-size.py`: 38,905 raw bytes, about 10,150 bytes of headroom.

After the Xcode change, in the same lane:

- `python3 scripts/test-hoghunter-clean.py`: 377 passed.  The thirteen new tests error on the engine as it was at `db700d1`, because none of the setting's functions existed.
- `python3 scripts/test-vacuum-lanes.py`: 235 passed.  `test_xcodes_setting_is_not_hidden_by_an_empty_default_folder` fails on the engine as it was: it cleared a folder in the default one and left Xcode's.
- `python3 scripts/test-robotic-vacuum.py`: 643 passed (2 skipped).
- `python3 scripts/check-agents-size.py`: 39,244 raw bytes, about 9,798 bytes of headroom.

After the HH-285 follow-up, in the same lane:

- `python3 scripts/test-vacuum-lanes.py`: 254 passed.  `test_xcodes_setting_is_not_hidden_by_an_empty_default_folder` now expects the setting's folder to be reported and nothing in it cleared, with the default folder left alone for the reclaim step; the report-behavior tests are in that count, among them the typed default folder's.
- `python3 scripts/test-robotic-vacuum.py`: 668 passed (2 skipped).

By hand on the Mac at 8:48 PM Central: a scratch copy of the new engine, run in its read-only mode (`--scan --band full --categories xcode-artifacts --json`), listed the ten folders in Xcode's setting folder, 24.5 GiB, refused none and deleted nothing, in 10 s.

Kody's review of the PR (head `c3655b6`) held its automatic approval on three risk rules and left two findings.  The first: the recheck and the delete both went by path, so a folder put in a project's place between them would go.  Fixed with the engine's own pinned delete, on HH-258's terms: the setting's folder and the child are pinned as found and the delete runs through descriptors checked against the pin.  Two tests cover it, and on the engine as first pushed the one that puts a real folder in the project's place after the recheck watches it deleted.  The second (head `53337c1`): the setting's folder was pinned after its gate and the listing, so a folder put in its place in between would be the one pinned, and its children would be offered on a gate that had judged another folder.  The folder is now pinned before its gate, checked once the gate has passed, and each child's pin must hang from it.  One test covers a replacement after the gate and after the listing, and on the engine at `53337c1` it watches the replacement offered.  The suite is 377 passed.

Not run on the Mac before the merge: the tick itself.  The Maintain runtime retargets to `main` on its own.

## What the First Ticks After the Merge Did

The Maintain runtime activated `db700d1` at 7:59 PM Central, three minutes after the merge, with the host at load 10 to 16.  The janitor tick that started at 7:59:22 PM ended with exit 0 after 449 s: `janitor_cache_reclaim` removed 25 of 25 items and freed 3.0 GB, and `janitor_worktree_retire` ended in 246 s with "no lanes eligible (1 refused); doctor report from cache (11009s old)", which is the limit above, the doctor cut off and the step on the cached report.  Before the merge the same janitor run spent 485 s in retirement and then failed the dependency step that followed with "maintenance work budget exhausted" after 714 s.  The watch ticks at 7:54, 8:11, 8:16, 8:21 and 8:26 PM each ended with exit 0 in under a second.

## Still To Come

- The engine does not read `/Volumes/External/mm-dd`: its roots are seats' work folders holding repositories, outside the home volume by design (HH-261 and the Dec 11 record), so the 52 GiB it held needed a person.  Reading that volume for them is an owner decision; the on-demand Disk Cleaner has offered them since #491 (The Rows The Cleaner Lists), row by row and unticked, and the rules still do not read them.
- The on-demand Disk Cleaner lists the model-io logs, that staged build output and the DerivedData in Xcode's setting folder only once the Swift scanner knows them.  Done in #491 on 2026-12-19: see The Rows The Cleaner Lists.
- The server's merged lanes need a retirement strategy that runs on its own.
- Left for the owner to decide, because both are in use or are not regenerable by a rule: the 8.27 GB `localhost/botfleet/cua-local-vm:driver-0.20.0-v8` image on the server, and 3.6 GB of scratch under the server's `/tmp`.
- On the Mac, for the owner: the video working copies (`vc-901`, `vc-902`, about 99 GiB) are byte-identical to their Photos library originals, 446 files of 446 compared on Dec 16, so they hold nothing the library does not; whether the conversion job that made them still needs them is the owner's call, and no rule names them because they are not caches.  Six `mm-dd` roots were kept because their `.git/index` had just been rewritten; they are eligible a day later.
