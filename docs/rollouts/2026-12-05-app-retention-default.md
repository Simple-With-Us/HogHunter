# The Mac App Uses the Shipped 3-Day Worktree Retention (HH-270, 2026-12-05)

Found by Kody on PR 451 (HH-268), Saturday, December 5.  HH-236 (PR 393, November 24) made 3 days the shipped merged-worktree retention, and the engine, `config/robotic-vacuum.json`, `INFISICAL.md` and the cleanup playbook all say 3.  The Mac app still said 7.

## What Was Wrong

- The Maintenance settings text read "default 7 days".
- `MaintainStore.worktreeRetireMinDays` started at 7 until the config was read, and a value out of range was reset to 7 on save.  Loading already fell back to 3.
- `InfisicalDefaults.values` seeded `hoghunter.maintain.janitor.retireMinDays` as "7".  Settings' **Push Current Values to Infisical** writes those defaults for every key the app does not set from a live value, and the retention was one of them.  Pressing it would have replaced the owner's 3 in Infisical, and `MaintainStore` then copies the Infisical value into the Maintain config the engine reads, so merged worktrees would have waited 7 days.

## What Changed

- `MaintainDefaults.worktreeRetireMinDays` (3) in `Sources/Storage/MaintainStore.swift` is the one Swift number for the shipped retention.  It is a plain enum, so any isolation context can read it, and it stays out of `CompanionMaintainLimits` because the iPhone target compiles that file and has no use for the number; a change there would also send a TestFlight build.
- The settings text, the store's starting value, its load fallbacks, its out-of-range reset and the Infisical default all read it.
- Push now sends the retention's live value, the one Maintain knob the app writes to Infisical itself, as it already did for the refresh interval and the alert thresholds.

## Tests

- `InfisicalSettingsTests` holds the Infisical default at "3", the constant at 3 and inside the 1 to 90 day range.
- `MaintainInfisicalTests.testAnOutOfRangeRetentionFallsBackToTheShippedDefaultAndWritesNothing` sets 0, 91 and -3, and checks that the store falls back to the default and writes nothing to Infisical or the config.

The Swift suites run in CI on macOS; this server has no Swift toolchain, and running the app's tests on the owner's Mac would launch the test host on his screen.

## Known Limits

Push still sends shipped defaults for the other Maintain keys it does not read live (for example the low-free-space threshold).  Nothing applies those values today: the engine reads these knobs only from its environment, and the app's launcher (`MaintainStore`) passes it only the retention from Infisical.  A change that passes more of them would have to send their live values from Push first.

**Corrected by HH-271** (`2026-12-05-push-seeds-missing-settings.md`).  The retention was not the one Maintain knob the app writes itself:  the step toggles and the SSH host write through too.  Nor did nothing apply those values:  the app reads the step toggles and the cleaning regimen from Infisical when connected, so Push's defaults reset them in the Mac app.  Push also read the retention once and could land it after a newer Maintenance save.  HH-271 replaced the live-value send with a hand-off to each setting's own writer.  Push now seeds what Infisical is missing and still sends the three General and Alerts values when Infisical holds others.
