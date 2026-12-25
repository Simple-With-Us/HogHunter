# iOS Simulators Are Kept (HH-303)

**Owner directive, Dec 25, 2026 (Z Code chat):** Hog Hunter must stop deleting iOS simulators.  A monitoring app cannot hog what it is meant to guard, and it cannot delete the owner's simulators.

## What Ran Before

Read from the Mac's Maintain history and its disk on Dec 25, 2026:

- `core_simulator_caches` emptied `~/Library/Developer/CoreSimulator/Caches` at 4:18 PM, the 15th time in the kept history.
- `shutdown_simulators` shut down a booted simulator 3 times that day.
- The reclaim steps ran `hoghunter-clean`, whose `simulator-runtimes` rule offered older runtime bundles and whose `duplicate-sim-runtimes` rule asked `simctl` to delete a second image of a runtime version at 25 GB free or less.
- The Disk Cleaner listed the CoreSimulator caches among the developer caches, which the nightly Automatic Cleanup selects, and offered simulator devices as opt-in rows.

## What Changed

- `scripts/hoghunter-clean`: both simulator rules stay in the table and answer nothing; the simctl helpers, the delete operation and `--clean-ios27` are gone; all of `~/Library/Developer/CoreSimulator` is a never-touch prefix, where it was `Devices` alone.
- `scripts/vacuum/engine.py`: `core_simulator_caches` only reports why it did nothing, the way `simctl_delete_unavailable` already did.  `shutdown_simulators` still works when the owner switches it on, and both steps are off by default (`DEFAULT_OFF_STEPS`).
- `Sources/Storage/DiskCleaner.swift`: no CoreSimulator cache row, no simulator device rows, no simulator removal branch, and no CoreSimulator prefix among the allowed developer paths, so an item from an older scan that names one is refused at the safety gate.
- The app's Infisical defaults for the two step keys are `false`, the step catalog says what the steps do now, `scripts/clean.sh` stops listing the simulator caches, and `config/reclaim-policy.json` carries a `kept` tier for the two rules and a `neverDeleteSimulators` hard rule.
- The app's own default-off list (`MaintainStore.defaultOffSteps`) carries both step ids, as the engine's does.  Without Infisical a step missing from it seeds as on, and Push would have written that on value back.
- The lane step's keep-out list (`NEVER_TOUCH_UNDER_HOME` in `scripts/vacuum/lanes.py`) covers all of `~/Library/Developer/CoreSimulator`, where it listed `Devices` alone.

## Not Changed

DerivedData, the device support symbols for physical devices, and the CleanMyMac step the owner switched on (`cleanmymac clean junk --force`).  That CLI is closed source, and what it removes is its own decision.

## On The Mac, At Once

Both simulator steps were switched off in the Maintain settings file before the code landed, with a backup beside it, so the tick that launchd starts every 5 minutes could not clear the caches again.  That tick runs the managed runtime built from `main`, and a merge to `main` that changes the app publishes it through Sparkle within the hour.

## Verification

`scripts/test-hoghunter-clean.py` passes with 354 tests; the vacuum suites pass with 704 (2 skipped), 269, 43, 29 and 26 tests.  The three new engine tests fail on the previous code: it offers the 26.5 runtime bundle, it does not forbid `CoreSimulator/Caches`, and it still carries the simctl delete path.  The Swift tests run in CI.
