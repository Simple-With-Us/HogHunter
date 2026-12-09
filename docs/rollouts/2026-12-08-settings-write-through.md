# Settings Window Edits Write Through, and a Refresh Keeps a Newer Save (HH-272, HH-273, 2026-12-08)

HH-272 was filed while fixing HH-271 (Jet's report on PR 452), and HH-273 is the third Known Limit of that fix.  Both were confirmed by reading the source at `3fb9576`; neither was reproduced in the app.

## What Was Wrong

- **HH-272:  a Settings window edit never reached Infisical.**  The Settings window edits Active Refresh, CPU Above and the alert's minutes through `@AppStorage`.  The edit reached `HogStore.defaultsChanged`, which adopted it with `loadingSettings` set, so the write-through never ran, and the next refresh put back the value Infisical held.  HH-271's Push sent the three as a stopgap.
- **A value that was not a finite number trapped.**  The refresh interval's write-through built `String(Int(refreshInterval))` before it checked whether to write, so an Infisical value of `inf`, or one too large for `Int`, stopped the app when a refresh applied it.
- **HH-273 (A):  a save that landed during a refresh's fetch was undone.**  The fetch read the older value, the save landed and updated the cache, and then the refresh replaced the cache with what it had read.  `HogStore` applied that older value and persisted it, `MaintainStore` copied it into `config.json`, and the saved key's folder was dropped, until the next refresh.  Push's own proving refresh could overlap a handed-off save the same way.
- **HH-273 (B):  a refresh applied over a write still going out.**  The cache ended right, because the write's `store.set` came last, but `HogStore` had already applied the older value over the edit, and nothing applied it again.  A cleared webhook stayed wrong:  the refresh put the old address back, and every later refresh skips an empty value, so the old address stayed until a project change.

## What Changed

- **Settings window edits write through (HH-272).**  `HogStore.adoptSettingsWindowEdits` takes an edit as a difference between the defaults and the store, and sends it.  `defaultsChanged` calls it, and so does an Infisical apply on the same target, before its `persist()`, so an edit `@AppStorage` has written but the store has not picked up yet survives the apply.  Only a value that differs counts, so `persist()` and an apply, which leave the two equal, send nothing.
- **One writer per setting.**  `sendKnobToInfisical` sends a setting on a chain of its own.  It waits 300 ms for further edits, so a slider drag or a held stepper sends one value.  A newer edit cancels an older write that has not started and waits for one that has, so the latest value lands last.  The value is read when the write goes out, and the connection is the one current at the edit.  Nothing is sent while Infisical is not configured.  The Settings window, the phone and Push all use it.
- **A write cancelled during its wait still waits for the older write.**  Review found that a write a newer edit cancelled during its 300 ms wait ended at once, without waiting for an older write still going out, so the newest write could run beside that older one and lose to it.  HH-271's retention save (`MaintainStore.saveWorktreeRetireMinDays`) had the same flaw, although the HH-271 rollout said it already kept saves in order.  Both chains now wait for the older write on every path, and only then check whether they were cancelled.  The step and host chains already waited first.  The retention save's write also runs to the end now, in a task a newer save's cancel cannot reach, as the step and settings writes do:  before, a newer save cut an older save's request off mid-flight, and the Advanced tab showed a false Infisical error.
- **Push sends nothing of its own over Infisical.**  Its step 1 is gone.  Push hands Active Refresh, CPU Above and the alert's minutes to their writer only when Infisical is missing them, like the Maintain settings, and leaves a value Infisical holds alone.  `InfisicalSeedError.couldNotRead` no longer carries a count, and the Seed caption says what Push does now.
- **The cache keeps a newer save (HH-273 A).**  `InfisicalSettings.set` counts each write that lands, and records the count at each key's latest one.  `refresh()` notes the count before its first await, and its replace keeps the cache's value, and its folder, for any key written since.  Every other key is replaced, so a key deleted in Infisical still disappears.  The count only grows, so a refresh under a new connection never keeps a key an older connection wrote, and a value is kept only when the target is unchanged.
- **The store keeps a write still going out (HH-273 B).**  `HogStore.pendingKnobWrites` holds each setting with a write not yet finished, and a same-target apply skips them.  A cleared webhook therefore stays cleared.  A project switch resets everything, as before.
- **Values that are not finite are ignored.**  An apply and a load skip a refresh interval or threshold that is not finite, and `infisicalNumber` formats every write without converting to `Int` unless the value is a whole number that fits.
- **The webhook stays a local edit in the Settings window.**  It is a secret, written to Infisical only from the phone's checked `https` address, as before.  The Settings window's edit is adopted in the same place as the others, so an apply's `persist()` cannot drop it, but it is not sent.

## Tests

`InfisicalWriteOrderTests` uses a fake Infisical that can park a fetch after it has read, so a save lands between the read and the replace, and can hold one key's write until the test releases it.

- **A refresh that overlaps a save** keeps the saved value in the cache, and only for that refresh:  the next one takes what Infisical holds.
- **A key deleted in Infisical** still disappears from the cache when a save overlaps the refresh.
- **A refresh during a write** of CPU Above does not put the older value back in the store.
- **A cleared webhook** stays cleared through a refresh that read the old address.
- **A Settings window edit**, made through the defaults the way `@AppStorage` does, reaches Infisical, and a quick run of edits sends only the latest value.
- **An apply that runs before the store has picked up an edit** keeps the edit over the value Infisical holds and still sends it.
- **Two quick edits after a write has started** (450, then 500, while the write of 400 is held) land after it:  Infisical takes 400, then 500, and nothing lands while the 400 is held.
- **Two quick retention saves after one has started** do the same, and `config.json` ends on the latest value.
- **An Infisical value of `inf`** is ignored, not applied.

`InfisicalSeedTests` drops the step 1 tests.  Through `HogStore`, Push hands a missing CPU Above to its writer, which sends this Mac's `300`, and leaves the refresh interval (a fractional `2.5`) and the minutes Infisical holds alone.  Before a first fetch, Push reads first and leaves a value Infisical holds alone.

The first commit (`46145e2f`) ran the eight new write-order tests against main's sources.  CI ran 1,586 tests with 22 failures, all in `InfisicalWriteOrderTests`, and each of the eight failed:

- the overlapping refresh left the cache on `30`, not the saved `40`;
- the cleared webhook came back as the old address;
- a Settings window edit wrote nothing to Infisical;
- two quick edits wrote `["450.0", "500.0"]` while the held `400` was still going out;
- two quick retention saves wrote `6` before the held `4`, ending `["6", "4"]`.

The non-finite test was left out of that run, because on main it traps and would stop the run.  The second commit is the fix.

## Known Limits

- The Settings window does not write the alert webhook to Infisical.  Whether it should is the owner's call, because the webhook is a secret and the Advanced tab tells admins to fill secrets in the Infisical dashboard.  Until then, a webhook set in the Settings window holds only while Infisical holds no webhook.
- A failed write still keeps the local value until the next successful refresh puts back what Infisical holds, as before.
- `MaintainStore`'s SSH host, and the server status that reads it, show the older value while a save of a newer one is still going out, until that save ends.  A refresh never writes the host to `config.json`; only the save's launcher does.
- An edit and a dashboard change to the same setting are ordered only by when they reach Infisical:  the later one wins.
