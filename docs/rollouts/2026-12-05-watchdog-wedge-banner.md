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
- **At most one banner every six hours, across ticks** (`_WEDGE_BANNER_EVERY_SEC`).  The marker is `watchdog-wedge-banner.json` in the Maintain data folder (`~/Library/Application Support/HogHunter/Maintain`, from `DEFAULT_DATA_DIR`), holding `{"posted_at": <wall-clock seconds>}`.  The folder is created when it is missing.  The marker is written to a new temporary file beside it, opened with `O_CREAT|O_EXCL|O_NOFOLLOW`, given mode 0600 with `fchmod`, and renamed into place, so a reader never sees half of one and the umask cannot leave it unreadable.  The watchdog stops a tick with `os._exit`, which runs no cleanup, so a record it cuts short leaves its temporary file; the next record removes those (`.watchdog-wedge-banner.json.<pid>.<8 hex>.tmp`, plain files untouched for an hour, never through a link).
- **Links and other files.**  A link at the marker's path is never followed.  A link, a folder or anything else that is not a plain file is refused and left as it is, and no banner is posted.  The marker is checked by name before it is opened and again on what was opened, so a pipe put in its place between the two is refused too.  A link put there between the two is the one exception (Known Limits).
- **Nothing in the marker can silence the banner.**  Any error while a plain marker is opened, read, parsed or checked makes it due, whatever the error.  That covers a file that cannot be opened (mode 000), one that is not JSON or nests too deep to parse (`RecursionError` on Python 3.9), and a time that is not a number, is `true`, is not finite, is too big for a float (`OverflowError`) or is ahead of the clock.  A due marker is rewritten and the banner goes out.  The first version caught only the errors json names, so an integer too big for a float, or deep nesting on 3.9, raised before the marker was rewritten and kept the banner silent on every tick.
- **Posted first, recorded only once it went out.**  The marker is written only after the post succeeded, as the team's Kody rule for saved data asks (persist only after every gate passes).  A post that fails records nothing, so the next wedged tick tries again.  A banner that went out but cannot be recorded is still a banner, and the log says so: "watchdog posted a banner saying the tick is stuck in its imports, but could not record it in the Maintain data folder, so the next wedged tick may post another".  With a deterministic wedge and a data folder that cannot be written, that is a banner about every 20 minutes, which is better than a wedge nobody hears about.  The first version recorded first and posted nothing when it could not record (Review on PR 450).
- **Inside the bounded alert thread.**  The banner runs in the same thread as the alert check, joined for at most `_WATCHDOG_ALERT_JOIN_SEC` (30 s), so a notifier that hangs or raises cannot hold up the lock barrier.  An error is caught in the thread and written to the log.
- **The log says what happened to the banner.**  "watchdog could not check the alerts: the tick never finished its imports" is still written each time the watchdog finds no check (when it fires, and hourly while it waits).  The next line says what happened to the banner, once the banner returns: it was posted; it was posted but could not be recorded; none went out because one was recorded less than six hours ago, because `HOGHUNTER_NO_NOTIFY` turns banners off, because this is not macOS, or because the marker is a link or not a plain file; or the post failed, with the error.  An outcome the log does not know gets a line of its own.  A banner still running when the 30 s join ends writes its line late, or never if the tick exits first (Known Limits).
- **Injection for tests.**  The notifier, the clock, the marker path, the environment and the platform are parameters of `_wedge_banner`, and `_watchdog_alerts` takes the banner itself.  Each test injects them or replaces what a default would reach.  The one that takes every default points HOME at a temporary folder and replaces the module's `subprocess.run`, so no test runs osascript or touches the real data folder.

## Review Round

Two reviewers checked the first version on Dec 5 and confirmed six findings by probe.  All six are fixed here.

1. A marker holding an integer too big for a float, or deeply nested JSON on Python 3.9, raised past the marker check before the marker was rewritten, so the banner stayed silent for good.  Any error while the marker is read, parsed or checked now makes it due.
2. No test ran the banner the way the watchdog calls it, with every default.  One does now.
3. The log said nothing when no banner went out because one went out recently, `HOGHUNTER_NO_NOTIFY` turned banners off, or the host was not macOS.  Every outcome now has a line.
4. No test covered a plain marker that cannot be opened.  One does now, and it is due.
5. The switch test said no marker was read but checked only that none was written.  It now fails if the marker is looked up, read or written.
6. This document claimed more than the code and tests showed.  It is corrected here.

## Review on PR 450

Kody's review of `222c120e` raised three findings, all taken.  Each has a test that fails against that head's `maintain.py`:

1. **The marker was written before the post.**  A post that failed still recorded `posted_at` and kept the banner quiet for six hours, against the team's rule that saved data is persisted only after every gate passes.  The banner is now posted first and recorded only once it went out (What Changed).  Tests: the notifier, did-not-show, could-not-check and cannot-be-recorded tests.
2. **The umask could leave the marker unreadable.**  Kody said the open would fail with EACCES.  A probe on the server and on the owner's Mac showed it does not: the open succeeds under any umask, but under one that masks the owner's read bit (777) the marker is left mode 000, the next tick cannot read it and counts it as due, and the six-hour limit does not hold (under 277 or 377 it is left 0400, readable).  The record now sets mode 0600 with `fchmod`.  Test: `test_the_marker_is_left_readable_whatever_the_umask`.
3. **A record cut short left its temporary file for good.**  `os._exit` runs no cleanup, and a wedged tick is exactly when the watchdog exits.  The next record removes such leftovers once they are an hour old.  Test: `test_a_record_removes_temporary_records_a_watchdog_exit_left_behind`, which also leaves a fresh leftover, other names, a link and the store's own `partial-run.json` temporaries alone.

## Pre-Merge Review

An adversarial review of the Kody round, with a skeptic checking each finding, confirmed two defects, both in text rather than code:

- **AGENTS.md still described the old order.**  Its sentence on the watchdog said no banner is posted when the marker cannot be written.  It now says the marker is written only after a banner went out, so a failed post is tried again and a marker that cannot be written lets every wedged tick post one.  The HH-258 record's two mentions of the six-hour limit now say it holds while the banner can be recorded.
- **The hang test could not tell a recorded post from an unrecorded one.**  It looked for "watchdog posted a banner", which the posted-but-unrecorded line also begins with, and never read the marker.  It now checks for the exact posted line, the absence of "could not record", and the marker's time.  A copy of `maintain.py` that refuses to record the hung post now fails it.

The review found nothing below the watchdog's arm in the banner path, an outcome with no log line, or a way for the sweep to delete a live record, the marker or anything that is not its own temporary file.

## Tests

`TestWatchdogWedgeBanner` in `scripts/test-robotic-vacuum.py`, 18 tests:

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
- A banner that did not show (`osascript` slow, missing, not permitted or exiting non-zero) is logged as failed, never as posted, and records nothing, so the next wedged tick tries again.  Off macOS nothing is recorded or posted.
- A marker whose folder cannot be made still posts, tick after tick, and the log says it could not be recorded; a link (live or dangling) or a folder at the marker's path posts nothing and is left alone.
- Under a umask of 277, 377 or 777 the marker is left 0600 and the next banner is recent.
- A record removes a temporary record an hour old and leaves a fresh one, other names, a link and the store's temporaries alone, and a failed look for them does not fail the record.
- A pipe put in place of the marker between the first look and the open is refused and left alone.
- The marker is replaced through a rename, never written in place.
- The text is two sentences with one real sentence gap.

Each piece was shown to matter by taking it out of a scratch copy of the lane and running the class: 43 mutants, each failing the test written for it.  23 are the first round's, run again against the new code; one of them, an unparseable marker read as recent, now takes out the new guard, because the old one is gone.  The other 20 were written for this round, and they cover every mutant the reviewers named but one: `math.isfinite` on the time, which the first version had.  Once the range check and the new guard were in place it could not change any outcome (NaN and both infinities fail the range check, and an integer too big for a float raises into the guard), so no test could tell it apart, and it was removed.

## Verification

Run on the server under Python 3.14, and on the owner's Mac on Dec 5 in a throwaway copy with HOME pointed at a throwaway folder, under Homebrew Python 3.15.2 and the system Python 3.9.6, at the code this round commits.  `TestWatchdogWedgeBanner` passed under all three.  So did the rest of `test-robotic-vacuum.py`, but for two server-maintenance tests that fail under 3.9 on unchanged `main` too (HH-269).  The banner path ran with an injected notifier, or with the module's `subprocess.run` replaced, so no banner was posted and osascript never ran.  The LaunchAgent on the owner's Mac runs the tick as `/opt/homebrew/bin/python3 scripts/robotic-vacuum.py --tick scheduler` (read from its plist on Dec 5), and `robotic-vacuum.py` loads `maintain.py` in the same process, so the tick runs under Python 3.15.2.  The first version of this record said launchd runs maintain under `/usr/bin/python3`, Python 3.9; the 3.9 run above still covers that interpreter.  `maintain.py` and the tests also parse under the 3.9 grammar (`ast.parse` with `feature_version=(3, 9)`).  In the tests a parser that raises stands in for 3.9's `RecursionError`, because Python 3.14 at its default stack reads 4,000 brackets as plain bad JSON.  A separate probe parsed them in a thread with a 256 KiB stack, got a real `RecursionError`, and the fixed code made the marker due, rewrote it and posted.

## Known Limits

- A tick that wedges before the watchdog is armed (in the standard library, `vacuum.config`, `vacuum.lock` or `vacuum.budget`, all imported first) has no watchdog at all, so it is neither stopped nor reported.
- The banner says only that the tick is stuck before its alert check.  It cannot say which import, or whether the disk is low, because the check that would say so cannot run.
- A macOS banner is the only channel, and it is gone once dismissed.  The next one comes six hours later at the earliest.
- A data folder that cannot be written lets a deterministic wedge post a banner about every 20 minutes, since nothing records the last one.
- The Maintain data folder is created with the process umask when it is missing.  Under a umask that masks the owner's write bit a folder made that way cannot hold the marker, and the banner is then posted but not recorded.  The engine makes that folder long before any tick wedges.
- The second log line comes only once the banner returns.  A banner still running when the alert thread's 30 s join ends, such as one stuck reading or writing its marker on a disk that stops answering, writes its line late, or never if the tick exits first.
- The marker lives in the default Maintain data folder.  A config that moves `data_dir` does not move it, because the watchdog cannot read the config while the tick is wedged.
- Only the marker itself is checked for a link.  A Maintain data folder that is itself a link is followed, as the store already follows it.
- A link put at the marker's path between the first look and the open is not followed, but it is not refused either: the open fails, the marker counts as due, and the rename replaces the link itself, never what it points to.  A probe on Linux showed this; it was not run on macOS.
