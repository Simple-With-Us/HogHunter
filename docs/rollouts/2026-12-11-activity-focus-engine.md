# Activity Focus: The Reversible Priority Engine (HH-278, slice 1)

HH-278 asks for an Activity Focus mode:  when the owner picks an app, the
competitors around it yield some of the machine to it.  This is the first
slice, and it is the rules and the record, not the button.  Nothing here
touches a real process yet.

## What This Slice Is

`Sources/Storage/ActivityFocus.swift` holds the engine, and
`Sources/Storage/ActivityFocusJournalStore.swift` holds the record it keeps.
Every write goes through an injected seam, so the whole controller is driven
by doubles in `Tests/HogHunterTests/ActivityFocusTests.swift` and nothing in
the suite reaches a real priority value.

The rules the engine holds:

- **Nothing is written without a trustworthy baseline.**  A process whose
  original state could not be read for that exact identity is skipped,
  because a change that cannot be undone exactly is not a change Focus may
  make.
- **Nothing is written that cannot be undone.**  A process whose change is
  known to be irreversible is left alone before any write, and each change
  records the state it found and the state it wrote.
- **Each step stands on its own.**  The nice value and the Darwin background
  class are separate steps with separate baselines and separate restores, so
  a step whose baseline cannot be trusted is left alone while the other step
  still goes through.
- **A manual change made after Focus applied is never overwritten.**  The
  restore judges each step on its own, and refuses a step whose live value is
  neither the value Focus wrote nor the value it found.
- **A recycled pid is never restored.**  An identity carries the pid, the
  start time and the owner, and all three have to match.
- **The intent is written down before the setter runs.**  Each step records
  the value it was found at and the value it is about to write, so a crash in
  the window between the setter landing and the next save still leaves a
  record that says what changed and what it was changed from.
- **A journal that cannot be written stops the change it was meant to
  record**, because a change with no record cannot be put back.
- **A journal that cannot be read is not an empty journal.**  It may name
  changes that were never put back, so nothing is changed and nothing is
  erased until it is dealt with.
- **A boot that cannot be identified is not a boot the journal can be
  trusted against**, so nothing is changed and nothing is restored.

The Maintain tab is unchanged, and the read, the write and the activation
are a later slice.

## The Three Invariants the Review Asked For

The review of the first head named three things the engine did not hold, and
each one is a defect rather than a taste.  They are now the rules above, and
each has a double that fails when the rule is broken.

**The intent is recorded before the setter runs, and the restore judges each
step on its own.**  The first head compared the whole live state against the
whole state it had written, so a crash between the setter landing and the
next save left a journal that did not know the step had landed:  the live
state no longer matched the recorded state, the restore read that as a
manual change, and the process stayed lowered with no way back.  Each step
now carries a record of the value it was found at and the value it was
written to, that record is written down before the setter runs, and the
restore puts a step back when its live value is the value Focus wrote.  A
step whose live value is the value it was found at has nothing to put back,
and a step whose live value is neither was changed by something else and is
left alone.

**A journal that cannot be written stops the change, and a journal that
cannot be read is not an empty journal.**  The save seam used to return
nothing, so a failed save was swallowed and the change went ahead with no
record of it.  The save now reports the reason, and a save that failed
before a write means the write does not happen at all.  The store tells a
missing file apart from a file that cannot be read:  a missing file says
nothing was ever recorded, while an unreadable file may name changes that
were never put back, so the controller refuses to change anything and
refuses to erase the file.  The boot ID `unknown` is not an identification,
so a journal that cannot be tied to a verified boot is neither restored nor
extended.

**The reversibility gate is a separate question from the read.**  Reading the
state says what the process holds;  the gate says whether Focus is allowed to
change it at all.  A process that is known to be irreversible, because it
belongs to another user or because the permission to put it back is not
there, is left exactly as it was found and nothing is written to it.  That is
a different thing from a permission that was there and is gone later:  the
first is refused before any write and the process is untouched, and the
second fails while a step is being put back, so the entry stays in the
journal and the report names the missing permission.

## The Journal

The journal lives at
`~/Library/Application Support/HogHunter/focus-journal.json`, at mode 0600,
beside the history store.  It is written by replacing the file rather than
by editing it in place, so a crash never leaves half a record behind.

The first journal has nothing to replace:  `replaceItemAt` fails against a
file that is not there, and the failure was swallowed, so the record was
never created at all.  The first journal is moved into place instead.

The journal belongs to one boot.  The boot time is the only identifier of a
boot that is stable across the app's own restarts and different across a
restart of the machine, so a journal left over from a previous boot is never
restored:  the pids in it mean nothing after a restart, and the start times
they carry cannot be matched against a new process table.

## The Defect CI Found

The first head's tests were type-checked and never run, because a local
`xcodebuild` from a lane on the external volume raises a removable-volume
permission prompt on the owner's screen, so CI is the gate for this app.  CI
was therefore the first thing that ever executed them, and it found a defect
the type-check could not see.

The restore filtered the journal down to the processes that were still alive
before it looked at them, so an entry whose pid had been recycled produced
no outcome at all, and the caller
reached past the end of the outcome list.  That was a fatal index error in
`testARecycledPidIsNeverRestored`, and it took the later CI steps with it.

The journal is now read two ways, each for its own job:

- The write path keeps the live journal, so a change is never recorded
  against a process that is not there.
- The restore and the recovery read the boot journal, so an entry whose
  process is gone or recycled is reported as skipped instead of silently
  vanishing, and it is then dropped from the journal because there is
  nothing left to put back.

A step that landed is also recorded even when the read behind it now fails,
so the journal cannot lose the record of a write it already made.

## How It Was Verified

The pre-fix engine fails `testARecycledPidIsNeverRestored` with a fatal
index error, and the fixed engine passes the whole suite.

The run is a scratch SwiftPM package on the Mac holding the real engine and
the real test file and nothing else, so it exercises the same code CI
compiles.  It needs no app bundle, and therefore raises no removable-volume
permission prompt, which a local `xcodebuild` from a lane would.

Each of the three invariants is proved by a mutation rather than by an
assertion alone.  The engine is broken in exactly one way at a time and the
one test that names that defect has to fail:

- Replacing the per-step restore with the whole-state comparison it replaced
  makes `testACrashRightAfterTheSetterIsPutBackByRecovery` and
  `testACrashAfterTheBackgroundSetterIsPutBackByRecovery` fail, one for each
  setter.
- Writing the intent down after the setter instead of before it makes
  `testTheIntentIsRecordedBeforeTheSetterRuns` fail.
- Letting a failed journal save pass makes
  `testAFailedJournalSavePreventsTheChange` fail.
- Accepting an unidentified boot makes `testAnUnknownBootIsNotAUsableBoot`
  fail.
- Not asking the reversibility gate makes
  `testAProcessThatCouldNotBePutBackIsNotWrittenTo` fail.
- Treating an unreadable journal as a missing one makes
  `testAMissingJournalIsNotAnUnreadableOne` fail.
- Telling a permission lost later apart from any other failure makes
  `testAPermissionLostAfterTheChangeIsNotAKnownRefusal` fail.

## What Is Not Verified

The engine has no production writer, so nothing here has touched a real
priority value on a real process.

The iOS companion does not compile these files.  The `HogHunterIOS` target
lists its sources one by one, and none of them is under `Sources/Storage`,
so the engine is Mac-only until a later slice turns on the write path.
