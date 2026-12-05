# The Watchdog Posts a Banner When a Tick Wedges in Its Imports (HH-262, 2026-12-05)

Owner approval: Sat, Dec 5, 2026, in the Claude session: "Address all still open issues fully and do as you advise".  HH-262 is the residual Kody raised on PR 441 (HH-258).

## What Was Wrong

`scripts/maintain.py` arms the tick watchdog before the vacuum imports, so a tick that wedges in those imports is still stopped.  Since HH-258 the watchdog also runs the alert check itself, in a bounded thread, because a stopped tick never reaches its own.  That check, `_check_alerts_now`, is defined below the vacuum imports and needs them, and an import from the watchdog would wait on the tick's.  A watchdog that fired while the tick was still inside those imports found no check to run, so it wrote "watchdog could not check the alerts: the tick never finished its imports" to the maintain log and stopped there.

When the wedge is deterministic, every tick wedges the same way.  Each is stopped after `TICK_WATCHDOG_SEC` (900 s), launchd starts the next about five minutes later, and the owner was never told.

## What Changed

When the watchdog finds no check to run, it posts a macOS banner of its own (`_wedge_banner` in `scripts/maintain.py`).

- **Title and text.**  "Hog Hunter", and "The maintenance tick is stuck before it could check the disk alerts.  Hog Hunter keeps trying, and the maintain log says more.", with a real U+00A0 plus a space between the two sentences.
- **Standard library only.**  Everything the banner needs is defined above the watchdog's arm, because nothing below the arm exists while the tick is wedged.  The only vacuum module it uses is `vacuum.config`, for `DEFAULT_DATA_DIR` and `expand_path`, which was already imported before the arm and imports only the standard library (as do `vacuum/__init__.py` and `vacuum.models`, which load with it).  `subprocess` and `stat` are now imported at the top of `maintain.py`.  One test runs the watchdog's own call, `_watchdog_alerts()` with no arguments, after removing from the module every name bound below the arm (read from the source with `ast`), with HOME pointed at a temporary folder and the module's `subprocess.run` replaced by a fake.  The banner goes out through osascript's argument list, the marker lands in the Maintain data folder under HOME, and no module is loaded during the call that was not loaded before it.  `Path.home()` reads HOME, and loads `pwd` only when HOME is unset (read in Python 3.14's source).
- **Posting.**  `osascript -e 'display notification ...'` as an argument list, never through a shell, with a 10 s timeout, and only on macOS (`_post_wedge_banner`).  It raises when no banner showed: `osascript` missing, slower than 10 s, or exiting non-zero.  The watchdog then logs that the banner failed, never that it was posted.  Off macOS nothing is recorded or posted at all.  Unlike `notify_macos`, it does not first ask whether the app is running, which takes a `pgrep`; it posts the plain Script Editor banner.
- **`HOGHUNTER_NO_NOTIFY`.**  Read exactly as `vacuum.alerts` reads it: any value but empty, 0, false, no or off suppresses the banner, and then no marker is looked up, read or written.  `vacuum.alerts` imports the store, so it cannot be imported before the arm, and `maintain.py` keeps its own copy of the name and the falsy set (`_WEDGE_NO_NOTIFY_ENV`, `_WEDGE_NO_NOTIFY_FALSY`).  A test holds both to `alerts.NO_NOTIFY_ENV` and `alerts._FALSY` and compares the two readings value by value.
- **At most one banner every six hours, across ticks** (`_WEDGE_BANNER_EVERY_SEC`).  The marker is `watchdog-wedge-banner.json` in the Maintain data folder (`~/Library/Application Support/HogHunter/Maintain`, from `DEFAULT_DATA_DIR`), holding `{"posted_at": <wall-clock seconds>}`.  The folder is created when it is missing.  The marker is written to a new temporary file beside it, opened with `O_CREAT|O_EXCL|O_NOFOLLOW`, and renamed into place, so a reader never sees half of one.
- **Links and other files.**  A link at the marker's path is never followed.  A link, a folder or anything else that is not a plain file is refused and left as it is, and no banner is posted.  The marker is checked by name before it is opened and again on what was opened, so a pipe put in its place between the two is refused too.  A link put there between the two is the one exception (Known Limits).
- **Nothing in the marker can silence the banner.**  Any error while a plain marker is opened, read, parsed or checked makes it due, whatever the error.  That covers a file that cannot be opened (mode 000), one that is not JSON or nests too deep to parse (`RecursionError` on Python 3.9), and a time that is not a number, is `true`, is not finite, is too big for a float (`OverflowError`) or is ahead of the clock.  A due marker is rewritten and the banner goes out.  The first version caught only the errors json names, so an integer too big for a float, or deep nesting on 3.9, raised before the marker was rewritten and kept the banner silent on every tick.
- **No banner when the marker cannot be written.**  The banner is recorded before it is posted, and posted only when the record succeeded.  A banner that cannot be recorded would go out with every tick, about every 20 minutes for a deterministic wedge, so posting nothing is the better failure.  The log says so: "watchdog posted no banner: it could not record one in the Maintain data folder".  The other side of that choice: a post that fails after it was recorded waits out the six hours like one that went out, and the log says it failed.
- **Inside the bounded alert thread.**  The banner runs in the same thread as the alert check, joined for at most `_WATCHDOG_ALERT_JOIN_SEC` (30 s), so a notifier that hangs or raises cannot hold up the lock barrier.  An error is caught in the thread and written to the log.
- **The log says what happened to the banner.**  "watchdog could not check the alerts: the tick never finished its imports" is still written each time the watchdog finds no check (when it fires, and hourly while it waits).  The next line says what happened to the banner, once the banner returns: it was posted; none went out because one was recorded less than six hours ago, because `HOGHUNTER_NO_NOTIFY` turns banners off, because this is not macOS, because the marker is a link or not a plain file, or because it could not be recorded; or the post failed, with the error.  An outcome the log does not know gets a line of its own.  A banner still running when the 30 s join ends writes its line late, or never if the tick exits first (Known Limits).
- **Injection for tests.**  The notifier, the clock, the marker path, the environment and the platform are parameters of `_wedge_banner`, and `_watchdog_alerts` takes the banner itself.  Each test injects them or replaces what a default would reach.  The one that takes every default points HOME at a temporary folder and replaces the module's `subprocess.run`, so no test runs osascript or touches the real data folder.

## Review Round

Two reviewers checked the first version on Dec 5 and confirmed six findings by probe.  All six are fixed here.

1. A marker holding an integer too big for a float, or deeply nested JSON on Python 3.9, raised past the marker check before the marker was rewritten, so the banner stayed silent for good.  Any error while the marker is read, parsed or checked now makes it due.
2. No test ran the banner the way the watchdog calls it, with every default.  One does now.
3. The log said nothing when no banner went out because one went out recently, `HOGHUNTER_NO_NOTIFY` turned banners off, or the host was not macOS.  Every outcome now has a line.
4. No test covered a plain marker that cannot be opened.  One does now, and it is due.
5. The switch test said no marker was read but checked only that none was written.  It now fails if the marker is looked up, read or written.
6. This document claimed more than the code and tests showed.  It is corrected here.

## Tests

`TestWatchdogWedgeBanner` in `scripts/test-robotic-vacuum.py`, 16 tests:

- The banner posts once when the check is missing, with every name below the arm removed, and not again on the next tick 20 minutes later.
- The watchdog's own call, with every default and every name below the arm removed, posts through osascript's argument list, writes the marker under HOME's Maintain data folder, loads no new module, and logs "one was recorded less than six hours ago" on the next tick.
- Not again within six hours, and again at six hours.
- A marker with no usable time does not silence the banner: garbage, the wrong type, `true`, NaN, the infinities, a time ahead of the clock, an integer too big for a float (either sign), deep nesting, a byte order mark, a file past the 4,096-byte cap, and a parser that raises `RecursionError`, `MemoryError`, `OverflowError` or `RuntimeError`.
- A plain marker that cannot be opened (mode 000) is due: it is replaced and the banner goes out.  Skipped when run as root.
- Not when `HOGHUNTER_NO_NOTIFY` suppresses it.  The marker's reader, path and writer are mocks that raise, and none is called.
- Every "could not check the alerts" line is followed by what happened to the banner, for each outcome, and for one the log does not know.
- The copied switch matches `vacuum.alerts`, by value and by reading.
- Not when the check exists, whether it passes or fails.
- A notifier that raises or hangs, or a banner that raises, does not hold up the watchdog.
- The default notifier uses an argument list, no shell and a timeout, and runs only on macOS.
- A banner that did not show (`osascript` slow, missing, not permitted or exiting non-zero) is logged as failed, never as posted, and off macOS nothing is recorded or posted.
- A marker whose folder cannot be made posts nothing, tick after tick; a link (live or dangling) or a folder at the marker's path posts nothing and is left alone.
- A pipe put in place of the marker between the first look and the open is refused and left alone.
- The marker is replaced through a rename, never written in place.
- The text is two sentences with one real sentence gap.

Each piece was shown to matter by taking it out of a scratch copy of the lane and running the class: 43 mutants, each failing the test written for it.  23 are the first round's, run again against the new code; one of them, an unparseable marker read as recent, now takes out the new guard, because the old one is gone.  The other 20 were written for this round, and they cover every mutant the reviewers named but one: `math.isfinite` on the time, which the first version had.  Once the range check and the new guard were in place it could not change any outcome (NaN and both infinities fail the range check, and an integer too big for a float raises into the guard), so no test could tell it apart, and it was removed.

## Verification

Run on Linux only, under Python 3.14.  The banner path ran with an injected notifier, or with the module's `subprocess.run` replaced, so no banner was posted and osascript never ran.  launchd runs maintain under `/usr/bin/python3`, Python 3.9 on the owner's Mac (HH-258 rollout).  `maintain.py` and the tests parse under the 3.9 grammar (`ast.parse` with `feature_version=(3, 9)`) and use only standard library calls 3.9 has, but they did not run under 3.9.  In the tests a parser that raises stands in for 3.9's `RecursionError`, because Python 3.14 at its default stack reads 4,000 brackets as plain bad JSON.  A separate probe parsed them in a thread with a 256 KiB stack, got a real `RecursionError`, and the fixed code made the marker due, rewrote it and posted.

## Known Limits

- A tick that wedges before the watchdog is armed (in the standard library, `vacuum.config`, `vacuum.lock` or `vacuum.budget`, all imported first) has no watchdog at all, so it is neither stopped nor reported.
- The banner says only that the tick is stuck before its alert check.  It cannot say which import, or whether the disk is low, because the check that would say so cannot run.
- A macOS banner is the only channel, and it is gone once dismissed.  The next one comes six hours later at the earliest.
- A post that fails after it was recorded is not tried again until the six hours are up.
- The second log line comes only once the banner returns.  A banner still running when the alert thread's 30 s join ends, such as one stuck reading or writing its marker on a disk that stops answering, writes its line late, or never if the tick exits first.
- The marker lives in the default Maintain data folder.  A config that moves `data_dir` does not move it, because the watchdog cannot read the config while the tick is wedged.
- Only the marker itself is checked for a link.  A Maintain data folder that is itself a link is followed, as the store already follows it.
- A link put at the marker's path between the first look and the open is not followed, but it is not refused either: the open fails, the marker counts as due, and the rename replaces the link itself, never what it points to.  A probe on Linux showed this; it was not run on macOS.
