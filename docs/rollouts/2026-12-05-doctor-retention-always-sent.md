# The Engine Always Sends Its Lane Retention to the Doctor (HH-268, 2026-12-05)

Found on Sat, Dec 5, 2026, while checking the HH-258 deploy on the owner's Mac, under the owner's December 3 direction to help Hog Hunter do a better job of maintaining the disk and the December 5 direction to address the open issues fully.  This restores the owner's chosen setting.  It changes no policy.

## What Was Wrong

The engine asks the AFC lane doctor (`~/apps/lane ls --json`) which merged worktrees may be retired and which lanes' dependencies may be cleaned.  `vacuum.lanes.validate_report` refuses a report whose `cleaner_min_days` is not the configured retention, so a report built for another floor never removes anything.

`_doctor_argv` sent `--cleaner-retention-days` only when the configured retention differed from `DEFAULT_RETIRE_MIN_DAYS`.  That assumed Hog Hunter's default was also the doctor's.  It was until November 24: both were 7 days, and the owner's live override of 3 days differed, so the flag was sent.  HH-236 (PR 393) then made 3 days the shipped default.  From then on the configured 3 matched the default, the flag was left off, the doctor applied its own `FRESH_DAYS` of 7, and every report was refused with "doctor cleaner_min_days is 7, expected 3".

On the owner's Mac the live Maintain config asks for 3 days.  The last report the engine accepted (`lane-doctor-report.json`) was written on November 24 at 5:25 AM, just before PR 393 landed.  Every maintenance run since has skipped `pressure_apps_deps` with that reason, and lane retirement, which reads the same report, retired nothing.

The test fixture hid it.  Its fake doctor reported `cleaner_min_days` 3 whatever it was asked, so no test saw a doctor whose own floor differs.

## What Changed

- **The retention always travels.**  `_doctor_argv` adds `--cleaner-retention-days <configured days>` every time, the default included, so the engine never depends on the doctor's own default.  A configured doctor command that already carries the flag is handled as before: one exact match is kept, and a malformed, repeated or conflicting value refuses to run.
- **A report that does not say its floor is refused.**  The doctor's schema 2, the oldest the engine accepts, always carries `cleaner_min_days` as a number, and the engine always asks for a floor, so a report without one proves nothing about the floor it applied.  `validate_report` refuses it whatever the configured retention.  Before, such a report was accepted when the configured retention was Hog Hunter's default, on the assumption that it was also the doctor's.
- **`DEFAULT_RETIRE_MIN_DAYS` is unchanged.**  It is still Hog Hunter's shipped 3 days and still the fallback for an invalid setting.

The Mac's lane doctor accepts the flag (`~/apps/lane ls --help` lists it, AFC checkout of December 4).  The flag shipped in AFC PR 1176 on October 30.  A doctor older than that rejects the flag, and the engine then falls back to its cached report under the usual checks, as it already did for any retention other than the default.

## What It Restores

With the next maintenance run that reads the doctor, merged worktrees idle and older than 3 days are retired again, and `pressure_apps_deps` cleans the dependencies of lanes the doctor lists.  Both act only on what the doctor's cleaner contract and the engine's own gates already allow.  Nothing new is deleted that the owner's setting did not already ask for before November 24.

## Tests

`scripts/test-vacuum-lanes.py`:

- `test_shipped_default_loads_from_a_doctor_whose_own_floor_differs` runs a fake doctor that applies 7 days unless told otherwise.  With the old flag condition it fails with the Mac's own error, "doctor cleaner_min_days is 7, expected 3"; with the fix the report loads and the doctor was sent `--cleaner-retention-days 3`.
- `test_configured_retention_is_passed_to_doctor_every_time` checks that the shipped default and the doctor's own 7 are both sent, along with the earlier nondefault, exact-match and conflict cases.
- `test_report_retention_metadata_must_match_and_a_silent_report_is_refused_for_every_retention` checks that a report without `cleaner_min_days`, or with it as a string, is refused for 1, 3, 5, 7 and 90 days, and that the same report stating its floor loads.
- `test_no_command_is_refused_before_the_cache_even_with_the_retention_flag` (Review Round, below).

## Review Round

An independent review on Dec 5 found one defect in the first version, reproduced with a scratch script.  `lane_settings` turns an unusable doctor command (an empty list, or an override with an unterminated quote) into no command, and `load_report` refuses no command with "no doctor command configured".  Once the flag was always added, no command became a command named `--cleaner-retention-days`; its run failed, and `load_report` fell back to a cached report up to 24 hours old and called it good.  `_doctor_argv` now leaves no command as no command, and `test_no_command_is_refused_before_the_cache_even_with_the_retention_flag` holds both forms against a young cache.  The same review corrected the `lane_settings` docstring, which still said an invalid retention falls back to 7 days; it falls back to 3.

Kody's review of `ee434252` raised three findings, all taken:

- **A silent report was still judged against an assumed floor.**  The first version accepted a report without `cleaner_min_days` when the configured retention was 7, the doctor's own default, but the doctor had been told the floor, so its default proves nothing.  Such a report is now refused for every retention, and `DOCTOR_OWN_RETIRE_DAYS` is gone.  No real doctor sends one: schema 2 always carries the floor.  A floor sent as a string is refused the same way.  Test: `test_report_retention_metadata_must_match_and_a_silent_report_is_refused_for_every_retention`.
- **`INFISICAL.md` still said the retention defaults to 7 and an invalid value falls back to 7.**  It now says 3 for both, and that the engine always sends the floor.
- **The cleanup playbook no longer said the doctor must accept the flag.**  It now says every retention needs a doctor that does, and what happens with an older one.

Kody's follow-up on `dabc4930` found two leftovers, fixed next: the playbook's Behavior paragraph still said the retention defaults to 7, and this record's Tests list still named the test the review removed.  `CHANGELOG.md` still calls the 7-day floor a code constant in an entry for an old release; that entry is history and is left as it was.

## Pre-Merge Review

An adversarial review of the review round found no code defect, and one in text this PR rewrote.  `INFISICAL.md` and the playbook kept two older clauses word for word: a doctor timeout of 5 minutes, and that a timeout or spawn error fails closed.  The timeout is 420 s, raised after a slow run to at most 900 s (`adaptive_doctor_timeout`), and a spawn error, timeout, non-zero exit or bad JSON falls back to a cached report under 24 hours old that passes the same checks, as the playbook's own line on older doctors already said.  Both lines now say what the code does.

## Known Limits

The engine no longer names the doctor's own default at all.  The tests play a doctor whose default is 7 (`DOCTOR_FRESH_DAYS` in `scripts/test-vacuum-lanes.py`, AFC's `FRESH_DAYS`), and no test can read AFC from this repository, so that number is restated there.  A doctor older than AFC PR 1176 rejects the flag for every retention now, the default included, and the engine then uses its cached report, under the usual checks, until it is 24 hours old.
