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
- **Nothing is written that cannot be undone.**  Each change records the
  state it found and the state it wrote, and the restore puts back the state
  it found.
- **Each step stands on its own.**  The nice value and the Darwin background
  class are separate steps with separate baselines and separate restores, so
  a step whose baseline cannot be trusted is left alone while the other step
  still goes through.
- **A manual change made after Focus applied is never overwritten.**  The
  restore checks that the live state is still the state Focus wrote, and
  refuses when it is not.
- **A recycled pid is never restored.**  An identity carries the pid, the
  start time and the owner, and all three have to match.
- **The journal is written before the change**, so a crash in between leaves
  a record that recovery can reconcile against the live state.

The Maintain tab is unchanged, and the read, the write and the activation
are a later slice.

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
index error, and the fixed engine passes all nineteen tests of the suite.

The run is a scratch SwiftPM package on the Mac holding the real engine and
the real test file and nothing else, so it exercises the same code CI
compiles.  It needs no app bundle, and therefore raises no removable-volume
permission prompt, which a local `xcodebuild` from a lane would.  A new
test, `testRecoveryReportsAProcessThatIsGone`, covers the recovery path for
a process that is gone, which the old suite did not.

## What Is Not Verified

The engine has no production writer, so nothing here has touched a real
priority value on a real process.

The iOS companion does not compile these files.  The `HogHunterIOS` target
lists its sources one by one, and none of them is under `Sources/Storage`,
so the engine is Mac-only until a later slice turns on the write path.
