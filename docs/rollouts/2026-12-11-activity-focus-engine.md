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
- **A missing record fails closed.**  The record of a change has to be in
  the journal before the setter runs, so a change with no record of it never
  happens at all.
- **A read that could not be answered prunes nothing.**  Only a read that
  says the process is gone drops an entry, because only then is there
  nothing left to put back.
- **One entry per process, and it keeps the value the process was found at
  the first time.**  A second change to the same process never replaces that
  baseline and never raises the yield.
- **A step that was put back is retired, and the retirement is written
  down.**  A retired step is no longer Focus's work, so a later manual
  change back to the value Focus wrote is not put back a second time.
- **The reversibility gate is asked of each step on its own.**  A step that
  could not be put back is not written, and the other step still goes
  through.
- **A step is owned only by the write Focus confirmed last.**  A live value
  that is only an older write is a change somebody else made and is left
  alone, and the one exception is a write that is still in flight, whose
  intent was written down before the setter ran.
- **A retirement is written to the disk before the next step is put back.** 
  A retirement that lived in memory only would be lost by a restart, and a
  later manual change back to the value Focus wrote would be put back a
  second time.
- **A journal that cannot be written is reported, not swallowed.**  A
  restore that cannot record what it put back says so, because the record
  is the only thing that tells a restart what was already done.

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

## The Rollback Cases the Second Review Named

The second review of the branch named three rollback cases the engine did not
hold, and each one was a defect rather than a taste.  They are now rules, and
each has a double that fails when the rule is broken.

**A missing entry fails closed.**  The record of a change had one slot for
two things, the value the step was found at and the value it was written to,
so a second write to the same step had nowhere to go and the record of the
change was replaced by the value that was already lowered.  The record is now
a list of attempts under the value the step was found at the first time, so
the way back is kept whatever the number of writes.

The read says three things now, not two:  the state, the process is gone, or
the read could not be answered.  The third one is the one the review needed,
because a read that could not be answered is not proof that the process is
gone.  The record of a change has to be in the journal before the setter
runs, and if it is not there the setter does not run at all, so a failed
identity read between the first save and the per-step save cannot leave a
process changed with no record of what it changed.

An unknown read keeps the entry, because the entry is the only thing that
says what was changed.  Only a read that says the process is gone drops it,
and then there is nothing left to put back.

**One entry per process, and the first baseline is kept.**  A second change
to the same process finds the entry that process already owns instead of
adding another one, and the value it is about to write is measured from the
value the process was found at the first time.  A second change therefore
never raises the yield and never loses the way back.

**A step that was put back is retired.**  A partial restore puts back the
steps it completed and leaves the others alone, and the steps it completed
are retired and that retirement is written down.  A retired step is no
longer Focus's work, so a manual change back to the value Focus wrote is not
mistaken for Focus's own work and put back a second time.

**The reversibility gate is asked of each step on its own.**  It is still
asked before anything is written, and a step that could not be put back is
not written while the other step still goes through.

The write path is still unactivated, and nothing in this slice holds a
privilege it did not hold before.

## The Ownership Gaps the Third Review Named

The third review of the branch named two gaps that had nothing to do
with the rollback cases, and both were about who owns a value at what
moment.

**A step is owned by the last write Focus confirmed, and by nothing
older.**  The restore used to accept any value that appeared anywhere in
the record of the step, so after a confirmed change from 5 to 10 a
manual change back to 5 looked like Focus's own work and was
overwritten.  The record of a step now names the values that are Focus's
own work right now, which is the value the last confirmed write landed
and, when a setter is still in flight, the value that write was about to
put there.  Everything older in the record is a value somebody else
chose and is left alone.

**A retirement reaches the disk before the next step is put back.**  The
restore and the recovery marked a step as retired in the journal and
wrote the journal once at the end, so a partial restore whose last save
failed left a retirement that existed only in memory, and the next start
would put back a step that had already been put back.  Each retirement
is now committed to the disk before the next step is put back, and a
save that fails is reported as a failure instead of being swallowed.

Both have doubles that fail when the rule is broken:
`testAManualChangeBackToAnEarlierWriteIsLeftAlone`,
`testARetiredStepIsStillRetiredAfterAReopen`,
`testARetirementThatReachedTheDiskSurvivesAFailedFinalSave` and
`testAFailedFinalSaveIsReported`.

## The Ownership Rules the Fourth Review Named

The fourth review of the branch named one more gap in who owns a value, and
it was the same shape as the gap before it:  the engine knew something and
did not write it down.

**A definite mismatch ends the ownership of that step, and the end of it
reaches the disk.**  The restore flagged a live value that was neither the
value the step was found at nor a value Focus wrote, and it called that a
change somebody else made, but it left the step in the journal as Focus's
work.  So a value that later happened to match an earlier write of Focus's
was taken back up as Focus's own work and put back, overwriting a manual
change.  A mismatch now ends the ownership of that step, and the end of it
is written to the journal before the restore moves on, so a reopen reads it
and a second Stop does not reclaim it.

**Only that step is retired.**  The two steps of a candidate are judged on
their own, so a step whose value was changed by something else ends there and
the other step still goes through its own put-back.  The step that had the
definite mismatch is the one whose ownership ends, and the step that was
still Focus's own work is still put back.

**An unknown read and a failed restore keep the step retriable.**  A read
that could not be answered says nothing about the value, and a put-back that
did not land leaves the value holding what Focus wrote, so in both cases the
step is still Focus's work and can be tried again.  The intent to put a step
back is therefore taken back when the put-back does not land, and an unknown
read keeps the entry in the journal.

**The intent to put a step back is on the disk before the setter runs.**
That was the limitation the third review said the next slice had to carry,
and this slice closes it.  The journal says a put-back of that step is in
flight before the setter is called, so a restart can tell a setter that never
ran from one that ran and was never written down.  When the two cannot be
told apart, the value is left alone and the refusal is reported, because the
backend cannot prove the change was Focus's.  A save that carries the intent
and fails stops the put-back before the setter runs.

**A save that carries the intent and fails leaves the step retriable.**
That was the defect a code review named after this slice was written.  The
mark that says a put-back is in flight was set in the journal in memory
before the save, and the save that failed left it there, so the journal that
was written afterwards said a put-back was in flight when the setter had
never run.  A later restore could not tell that apart from a put-back that
ran and was never written down, so it refused to put the value back and the
change stayed on the process for good.  The mark is taken back when the
save that carries it fails, so the step is still Focus's work and the next
restore puts it back.

The doubles that carry these are `testAMismatchEndsTheOwnershipOfThatStep`,
`testTheOwnershipIsNotReclaimedAfterAReopen`,
`testASecondStopWithoutAReopenLeavesTheManualValueAlone`,
`testAnUnknownReadKeepsTheOwnershipRetriable`,
`testAFailedRestoreOfAStillOwnedValueKeepsTheOwnershipRetriable`,
`testTheIntentToPutABackIsOnTheDiskBeforeTheSetterRuns`,
`testAFailedIntentSaveStopsThePutBack`,
`testAFailedIntentSaveLeavesTheStepRetriable` and
`testAPutBackInFlightIsNotOverwrittenAfterAManualChange`.

## The Rule the Fifth Review Named

A code review of the branch named one more defect, and it was in the same
place as the one before it:  the engine knew something and did not write it
down.

**A fresh write of a step ends a put-back of that step that was still in
flight.**  The mark that says a put-back is in flight is left behind when a
save that carries it fails, or when the app dies between that save and the
setter.  A later write of the same step appended a new attempt to the same
record and left the mark on it, so the record said a put-back was still in
flight when the value on the process was one Focus had just written.  Every
restore and every recovery then read the mark, could not tell that put-back
apart from a change somebody else had made, and refused to put the value
back.  The process kept the priority Focus gave it for good, and no later
restore could undo that, because the mark was never taken back.

The new write supersedes the old put-back, so the mark is cleared when the
new attempt is appended to the record.  The value on the process is then one
Focus wrote, which is exactly what a put-back needs to see, and the step can
be put back the way it was found.

The double that carries this is `testAFreshWriteEndsAPutBackThatWasInFlight`.
It puts a put-back in flight and leaves the mark on the disk, writes the step
again, and asks for the value to be put back.  Before the fix it failed:  the
value stayed at the priority Focus gave it and the restore reported that the
journal said a put-back was in flight.

## How It Was Verified

The pre-fix engine fails `testARecycledPidIsNeverRestored` with a fatal
index error, and the fixed engine passes the whole suite.

**The command and its result.**  A review of the pull request asked for the
command that proves the claim above and its result, so they are recorded here.  The
files are the ones at commit `93cd598ac38cdb1a2599386bfe1a7937b6cf0709`, fetched from the
repository rather than copied by hand, and every request is pinned to that
commit, so the result below is the result for that exact code:

```sh
mkdir -p /tmp/hhverify-pkg/Sources/HogHunter /tmp/hhverify-pkg/Tests/HogHunterTests
gh api "repos/Simple-With-Us/HogHunter/contents/Sources/Storage/ActivityFocus.swift?ref=93cd598ac38cdb1a2599386bfe1a7937b6cf0709" --jq .content \
  | tr -d '\n' | base64 --decode > /tmp/hhverify-pkg/Sources/HogHunter/ActivityFocus.swift
gh api "repos/Simple-With-Us/HogHunter/contents/Sources/Storage/ActivityFocusJournalStore.swift?ref=93cd598ac38cdb1a2599386bfe1a7937b6cf0709" --jq .content \
  | tr -d '\n' | base64 --decode > /tmp/hhverify-pkg/Sources/HogHunter/ActivityFocusJournalStore.swift
gh api "repos/Simple-With-Us/HogHunter/contents/Tests/HogHunterTests/ActivityFocusTests.swift?ref=93cd598ac38cdb1a2599386bfe1a7937b6cf0709" --jq .content \
  | tr -d '\n' | base64 --decode > /tmp/hhverify-pkg/Tests/HogHunterTests/ActivityFocusTests.swift
cat > /tmp/hhverify-pkg/Package.swift <<'EOF'
// swift-tools-version:5.9
import PackageDescription
let package = Package(
    name: "HogHunter",
    targets: [
        .target(name: "HogHunter"),
        .testTarget(name: "HogHunterTests", dependencies: ["HogHunter"]),
    ]
)
EOF
cd /tmp/hhverify-pkg && swift test
```

Pinning the requests to the commit is what makes the record reproducible.  A
later `main` would otherwise move under the command, so a rerun would test
different code while appearing to reproduce the result.

The result at commit `93cd598ac38cdb1a2599386bfe1a7937b6cf0709`, with Swift
6.4.2 on macOS 27.2:

```
Test Suite 'All tests' passed at 2026-12-11 11:58:17.167.
     Executed 59 tests, with 0 failures (0 unexpected) in 0.058 (0.070) seconds
```

The run is a scratch SwiftPM package on the Mac holding the real engine and
the real test file and nothing else, so it exercises the same code CI
compiles.  It needs no app bundle, and therefore raises no removable-volume
permission prompt, which a local `xcodebuild` from a lane would.

The suite is fifty-nine tests.  Each rule is proved by a mutation rather
than by an assertion alone.  The engine is broken in exactly one way at a time and the
one test that names that defect has to fail, with no fatal error and no
build failure anywhere in the run:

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
- Letting a record that went missing pass makes
  `testAMissingRecordStopsTheSetter` fail.
- Letting a read that could not be answered prune the record makes
  `testAReadThatFailedKeepsTheRecordOfTheChange` fail.
- Keeping the record of a process that is gone makes
  `testAProcessThatIsGoneIsNotKeptInTheJournal` fail.
- Adding a second record for a process that already has one makes
  `testApplyingTwiceKeepsOneRecordAndTheWayBack` fail.
- Measuring the value written from the live value instead of the baseline
  makes `testApplyingTwiceKeepsOneRecordAndTheWayBack` fail.
- Not retiring a step that was put back makes
  `testAStepThatWasPutBackIsNotPutBackAgain` fail.
- Letting one step that cannot be put back stop the other makes
  `testAStepThatCouldNotBePutBackDoesNotStopTheOtherStep` fail.
- Accepting any value that ever appears in a step's record, instead of only
  the last confirmed write, makes
  `testAManualChangeBackToAnEarlierWriteIsLeftAlone` fail.
- Never writing a retirement to the disk makes
  `testARetirementThatReachedTheDiskSurvivesAFailedFinalSave` fail.
- Swallowing a failed final save instead of reporting it makes
  `testAFailedFinalSaveIsReported` fail.
- Not ending the ownership of a step whose live value is a definite mismatch
  makes `testAMismatchEndsTheOwnershipOfThatStep` fail.
- Ending the ownership of every step when one of them has a definite mismatch
  makes `testAMismatchEndsTheOwnershipOfThatStep` fail.
- Keeping a retired step pending, so a later value that matches an earlier
  write of Focus's can be reclaimed, makes
  `testTheOwnershipIsNotReclaimedAfterAReopen` fail.
- Dropping the entry when a read could not be answered makes
  `testAnUnknownReadKeepsTheOwnershipRetriable` fail.
- Retiring a step whose put-back failed instead of keeping it makes
  `testAFailedRestoreOfAStillOwnedValueKeepsTheOwnershipRetriable` fail.
- Not taking back the intent to put a step back when the put-back did not
  land makes `testAFailedRestoreOfAStillOwnedValueKeepsTheOwnershipRetriable`
  fail.
- Not writing the intent to put a step back down makes
  `testTheIntentToPutABackIsOnTheDiskBeforeTheSetterRuns` fail.
- Swallowing a failed save of the intent makes
  `testAFailedIntentSaveStopsThePutBack` fail.
- Leaving the step marked as being put back when the save that carried the
  intent failed makes `testAFailedIntentSaveLeavesTheStepRetriable` fail.
- Using a journal from another boot to measure a change makes
  `testAJournalFromAnotherBootIsNotUsedToMeasureAChange` fail.
- Putting back a step whose put-back was in flight and whose value was
  changed by hand makes
  `testAPutBackInFlightIsNotOverwrittenAfterAManualChange` fail.
- Accepting any value that ever appears in a step's record makes
  `testASecondStopWithoutAReopenLeavesTheManualValueAlone` fail.
- Leaving a put-back that was in flight marked when a step is written again
  makes `testAFreshWriteEndsAPutBackThatWasInFlight` fail.

Two things about the mutation run are worth naming plainly.  The harness that
applies the mutations is a scratch script and is not in the repository, so the table
above is the record of a run rather than a command a reader can repeat.  It reads the
engine from a checkout, breaks it in exactly one way at a time, and runs the one
test that names that defect, so it is the same shape as the command above and it
needs the same scratch package.

## What Is Not Verified

The engine has no production writer, so nothing here has touched a real
priority value on a real process.

The iOS companion does not compile these files.  The `HogHunterIOS` target
lists its sources one by one, and none of them is under `Sources/Storage`,
so the engine is Mac-only until a later slice turns on the write path.

The limitation a later review named is closed here, and the way it is closed
is worth stating plainly, because it is a refusal rather than a repair.  The intent to put a step back is written down before the setter runs, so a
retirement save that fails, or an app that dies between the setter and the
retirement, leaves a record that says a put-back of that step was in
flight.  On the next start the engine cannot tell a setter that never ran from
one that ran and was never written down, so it does not guess:  the value is
left alone and the refusal is reported, because the backend cannot prove the
change was Focus's.  That is what `testAPutBackInFlightIsNotOverwrittenAfterAManualChange`
proves, and it is the fail-closed case the review asked for.

What that leaves open is the other side of it.  The engine refuses to put a
value back when it cannot prove the value is Focus's own work, so a crash in
the middle of a put-back can leave a process lower than it was found until
something else resolves it.  That is a cost of failing closed, and the next
slice has to decide how it is settled:  either the backend can tell the two
apart and the engine asks it, or the owner is told which value was left
alone and why.  This slice has no live writer, so no value is at risk from it
today.

The journal is still scanned once per candidate and once per step, so the
cost of an apply is the number of journal entries times the number of
candidates.  What it scans is one entry per process Focus has actually
touched, and not one entry per process on the machine.  This slice has no
production writer, so the scan is on no live path yet, and it is a cost to
settle when the live writer lands rather than now, when settling it would
mean guessing at a caller that does not exist yet.
