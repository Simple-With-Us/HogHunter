# Push Seeds Missing Settings (HH-271, 2026-12-05)

Found by Jet (OpenAI dot) on PR 452 (HH-270), Saturday, December 5, in Zulip Work-In-Progress › HH-270 App retention default.  Confirmed in source before the fix.

## What Was Wrong

- **A stale retention value could land last.**  Push (`SettingsView.pushCurrent`) read every value before its first write, then awaited one key at a time, in dictionary order.  `MaintainStore.saveWorktreeRetireMinDays` writes the same key on its own latest-wins chain.  A Maintenance save made while Push waited on another key finished first, and Push then wrote the value it had read at the start.  Its closing refresh copied that older value into the store and into `config.json`, which the scheduler reads.  Both writes carried the same connection generation, so nothing ordered them.
- **Push replaced the owner's values with defaults.**  Every key but four got its shipped default, whatever Infisical held.  The Maintain step toggles are read from Infisical first when it is connected, so a step the owner turned on, such as Remote Server Maintenance, showed its default again in the Mac app (scheduled runs read `config.json`, which Push did not change).  Reclaim and interval values set in the dashboard went back too, and a Cleanup Frequency the Mac kept locally was replaced by the shipped 24 hours.  The HH-270 rollout said nothing applied those values; the step toggles and the cleaning regimen were the exceptions.

## What Changed

`InfisicalSeed` (`Sources/Infisical/InfisicalSeed.swift`) is Push now, and `HogStore.pushToInfisical` calls it.  It seeds what Infisical is missing, and overwrites only three settings.

1. **Active Refresh, CPU Above and the alert's minutes** (`hoghunter.refreshInterval`, `hoghunter.alertThresholdPercent` and `hoghunter.alertSustainedMinutes`) go first, with this Mac's values, read all at once before Push awaits anything.  A Settings window edit of them does not write through (it arrives in `HogStore.defaultsChanged`; HH-272), so Push is the Mac's way to send one, and a refresh during any await would reset it first.  Each goes only when the cached copy of Infisical holds something else (`300.0` and `300` count as the same, and a fractional `2.5` is not rounded), and only when a fetch filled that cache:  before a first fetch these values are not edits, and the first refresh replaces them.  A step 1 setting that matched the cache and was not sent is checked again in step 3.
2. **Push refreshes and shows that this refresh fetched:**  the same connection, `lastRefresh` moved, and no error.  It first waits out a refresh or credential save already running, because `refresh()` returns at once while one is.  If the read cannot be shown, Push seeds nothing and says so, because an empty or stale cache can make a setting Infisical holds look missing.
3. **A setting Infisical holds is left alone.**  A missing setting the app writes itself (the retention, the SSH host, and the six catalog steps that have a key in `InfisicalKey.allNonSecret`) goes to that setting's own writer, which reads this Mac's value when it runs, so Push holds no copy of it.  Any other missing setting gets this Mac's local value where the app keeps one (the cleaning regimen's, read when Push reaches it), else its shipped default.  A step 1 setting Push could not compare before the read is sent here when Infisical is missing it.
4. **There is no closing refresh.**  `InfisicalSettings.set` already updates the cache, and a refresh overlapping a handed-off save could put an older value back in it.

The three writers Push hands settings to now all finish an older save before a newer one, so the latest save wins:

- `saveWorktreeRetireMinDays` already did.
- `setStepEnabled` now keeps the newest save of each step, and a newer save waits for it.  The cancel drops an older save that has not started.  One that has started runs its Infisical write and its launcher to the end, in tasks the cancel cannot reach, so `config.json` follows every value Infisical took even when the newer save then fails.  A superseded save publishes no state.
- `setStepEnabled` and `setCoolifyHost` now remember the value the newest save asked for, until that save ends, and Push's hand-off re-sends that value.  `coolifyHost` changes only once a save lands, and another step's finished save reloads every toggle from disk and the cache, so handing off the shown value could have replaced a save still in flight with an older one.

Push goes through `InfisicalKey.allNonSecret` in order.  When a write fails after Push has sent, seeded or handed something off, the notice says what already went out.  The Seed caption in the Advanced tab says what the button does now, and the button keeps its name, Push Current Values to Infisical.

## Tests

`InfisicalSeedTests` uses a fake Infisical whose writes the next fetch returns, and which can hold one key's write until the test releases it.

- **Jet's case.**  Infisical lacks the retention and this Mac holds 7.  Push, run through `HogStore`, is parked on `hoghunter.reclaim.criticalFreeGb` when a Maintenance save of 5 lands; then Push resumes.  Only the 5 is ever written, and after a refresh Infisical, the cache, the store and `retire_min_days` all hold 5.
- **Held values.**  Values Infisical holds (a reclaim threshold, two steps and the retention) are never written.
- **An empty project.**  The retention arrives once, as this Mac's 4, through its own writer.  The six owned steps and the SSH host go to their writers, which run the launcher, and the other 28 settings get their defaults.
- **A Settings window edit.**  An Alerts setting (the sustained minutes) changed through the defaults, the way `@AppStorage` does it, is sent before Push's refresh and survives that refresh.  The two that match, one of them a fractional refresh interval, are not sent.
- **An unfetched cache.**  Before a first fetch, a step 1 value is not sent over one Infisical holds, and it is seeded where Infisical is missing it.
- **A failed read** seeds nothing.  When a step 1 value went out first, the error and the notice count it.
- **A failed write** partway reports the settings already seeded.
- **A host save in flight** when Push hands the host off is re-sent and never replaced by the older host.
- **A step save in flight** when Push hands the step off is re-sent with the value the owner asked for, even after another step's save reloaded the toggles.
- **A newer step toggle** waits for the older save of that step, and the older save still runs its launcher.  When the newer write fails, `config.json`, Infisical and the toggle agree on the older value.
- **A missing regimen setting** is seeded with this Mac's local value, and a held one is left alone.  Through `HogStore`, each of the six regimen fields seeds its own key.
- **The notice** uses U+00A0 sentence gaps.

The first commit (`7732cda9`) ran these tests against the pre-HH-271 behaviour:  the old Push algorithm in `InfisicalSeed`, with its writes in `InfisicalKey.allNonSecret` order and the retention read live in `HogStore.pushToInfisical` as `SettingsView.pushCurrent` did, and main's step and host writers.  CI ran 1,577 tests with 59 failures, all in `InfisicalSeedTests`:  14 of its 15 tests failed, and only the notice test, which checks helpers both commits share, passed.  Jet's case wrote `["5", "7"]`, the captured 7 landing after the Maintenance save of 5, and the step toggle test saw the older value land last (`["true", "false"]`).  The second commit is the fix.

## Known Limits

- The phone (`HogStore.applyRemoteSettings`) also writes the three step 1 settings, so they keep two writers.  A phone change made during Push can still cross Push's write of the same setting.  Push is their writer on the Mac only because of the Settings window gap in HH-272; once that is fixed, Push need not send them.
- Step 1 compares with the cached copy of Infisical, not a fresh read, so a dashboard edit made since the last refresh can still be overwritten by a differing value from this Mac.
- Push no longer runs a closing refresh, but the refresh it runs to prove its read (step 2) can overlap a save made during Push, for example a Maintenance or phone retention save.  Infisical keeps the newer value, and the cache, the store and `config.json` can show the older one until the next refresh.  That race is not closed here.
- Push never seeds the five catalog steps that have no key in `InfisicalKey.allNonSecret` (`resource_sample`, `hoghunter_reclaim`, `pm2_logs`, `npm_cache` and `simctl_delete_unavailable`), as before HH-271.  Until one is saved at the Mac, the app reads its toggle from `config.json`.
- A first seed hands each missing step listed in `InfisicalKey.allNonSecret`, and the SSH host, to writers that run the Maintain script, the same as the Mac's own controls.

## Update, December 8 (HH-272, HH-273)

The first three Known Limits are closed by `docs/rollouts/2026-12-08-settings-write-through.md`.  A Settings window edit of Active Refresh, CPU Above or the alert's minutes now writes through, so Push no longer sends them:  step 1 is gone, and Push hands each of the three to its own writer only when Infisical is missing it.  The phone and the Settings window share that writer, so their writes are ordered.  A refresh that overlaps a save, Push's proving refresh included, no longer puts the older value back.  The step 1 tests above were replaced with tests of the new hand-off.  One correction:  `saveWorktreeRetireMinDays` did not always finish an older save before a newer one, as What Changed says.  A save cancelled during its 300 ms wait ended without waiting for an older save still going out, so the newest save could run beside it and lose.  That is fixed too.
