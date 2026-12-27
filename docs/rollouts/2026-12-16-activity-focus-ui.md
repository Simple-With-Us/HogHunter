# Activity Focus: The Live Interface (HH-278, slice 2)

The second slice of HH-278:  the button the engine slice said was not
its job.  Slice 1 landed the rules and the record — the engine, its
journal, and no way for an owner to reach them.  This slice builds the
reach:  a Prioritize action on a Mac row, the session that runs it, the
settings that shape it, and the strip that shows it — all of it driving
the slice-1 engine through its injected seams, with the one journal
slice 1 wrote.

**This slice is held as a draft, unmerged, on purpose.**  A merge to
main publishes a signed Sparkle release and installed copies update
themselves, so merging would put a live priority writer on the owner's
Mac without a release decision.  The pull request stays draft and
unarmed until review and that decision say otherwise.  Nothing in this
slice was activated or tested against a real process:  every behavior
below is proved by the test suite with doubles, and the macOS build and
test run in CI.

## What The Owner Gets

- **Prioritize…** on a Mac row's menu, beside Tame.  It never raises
  the chosen app.  Eligible competing processes are lowered instead,
  through the engine:  the heaviest current processes are the scope,
  and anything protected — system, another user's, the foreground app,
  the chosen app and its helpers, a process already slowed by Tame —
  is excluded by name in the report.
- **One session at a time**, with the running session shown above the
  process list:  the target, the strength, each lowered process and
  what was done to it, and when it ends.  **Stop Prioritizing** ends
  it; the target's own row offers **End Priority** for the same stop.
- **Duration**:  No Limit (the default) or a limit in minutes.  A limit
  ends the session on its own and puts every change back.  Thirty
  minutes appears among the choices as a suggested starting point; no
  duration is anybody's pick but the owner's.
- **Reminders**:  on by default, at a suggested starting interval of
  thirty minutes the owner can change.  A reminder only asks — keep
  prioritizing, or stop — and never changes a process.  While one is
  showing, no second one is scheduled, and the next is counted from
  the answer, so a Mac that slept through several intervals wakes to
  one reminder, not a backlog.
- **Ending is always the engine's restore**:  stopping, expiry, the
  target exiting, and quitting the app all put back only this session's
  exact changes.  A value somebody else changed is left alone, and the
  refusal is in the report in plain words, next to a kept journal
  entry.  A crash is covered by the journal and the next launch's
  recovery; a session never resumes itself.

## The Settings

Settings → General → **Tame & Prioritize** holds four independent
settings.  Changing one never changes another, and a strength is read
when an action is taken — never watched — so a change cannot reapply
itself to a process that is already changed.

- **Tame Strength** — Gentle, Moderate, or Strong.  Strong is the Tame
  behavior Hog Hunter has always had (the background scheduling class
  plus the lowest ordinary scheduling value) and stays the default.
  Gentle and Moderate ask for the scheduling value only.
- **Prioritize Strength** — the engine's Mild (default) and Moderate.
- **Prioritize Duration** and **Prioritize Reminders**, as above.

Every strength is labeled the same way:  a plain-English lead saying
whose priority moves and which way, and under it the technical line
with the real parameters — for example, Strong Tame reads "Lowers this
app's CPU priority the most so other apps get CPU time first", over
"CPU scheduling adjustment: +20 (lower priority) · macOS background
scheduling".  No strength is ever described as a CPU percentage.

The same correction is applied to the one stale surface the search
found:  the iPhone's Tame confirmation for a Mac process said the
adjustment was +10.  The Mac code it confirms requests +20 with the
background scheduling class, and the copy now says so.  The server
path was checked before touching anything:  it sets the value to 19
and records the original for its restore, and no server surface
carries a numeric claim, so nothing there changed.

## The Backend Decision Slice 1 Left Open

Slice 1's rollout named the cost of failing closed:  a restore can
refuse and leave a process lowered.  The live backend
(`ActivityFocusLiveBackend`) settles its half of that the only way the
system allows.  The ordinary scheduling value can be read for another
process and restored exactly — the shipped Restore Priority path is
the proof — so that step is reversible for the owner's own processes.
The Darwin background class cannot be read for another process:
Apple's published XNU source for the legacy getter reads the caller's
own state, not the target's.  The backend therefore reports the class
as unreadable and answers the engine's reversibility question "not
reversible" for that step, with the reason.  The engine then writes
only the scheduling value for that process and names the skipped step
in the outcome.  Moderate through the live backend is the +10
scheduling yield; its background step is reported per process as not
made, never guessed at.  The cost slice 1 named is surfaced, not
hidden:  any restore the engine refuses stays in the journal and in
the session report until something resolves it.

## Correction — Dec 16, 2026 (Jet, seq 639)

The section above, "The Backend Decision Slice 1 Left Open", is
**retracted** in its central claim.  It said:  "The ordinary
scheduling value can be read for another process and restored
exactly — the shipped Restore Priority path is the proof — so that
step is reversible for the owner's own processes."  That is wrong.

Focus only ever raises a competitor's scheduling value (the baseline
plus 5 or 10), so the exact restore always asks the kernel for a
lower value than the process then holds.  In Apple's published XNU
source, donice — the function under setpriority — returns EACCES for
exactly that when the caller is not the superuser:  `if (n <
chgp->p_nice && suser(...))` (bsd/kern/kern_resource.c).  The owner
is not exempt.  A change made at 0 → +5 could not be put back at
+5 → 0 by this app, even for the owner's own process.  The shipped
Restore Priority path is not proof otherwise:  it makes the same
call and the kernel refuses it the same way — the repo's own
ProcessIdentityTests had already recorded that restoring needs root,
and this slice's backend claim contradicted it.

The backend now derives reversibility from the exact restore, not
from ownership (`ActivityFocusLiveBackend.exactRestore`):  a step is
reversible only when its restore is available to the shipping app.
The scheduling-value step requires a privileged process, so in the
app as shipped the live backend refuses every Focus change **before
any write**, at both strengths, with the reason in the outcome — and
the sentence above saying Moderate through the live backend applies
its +10 scheduling yield is retracted with it:  through the live
backend, Moderate applies nothing, because neither of its steps
passes the gate.  The background-class answer stands as written
(its baseline cannot be read, so it cannot be proved reversible).
The engine, the session, and the interface are unchanged and remain
proved by doubles; the doubles that apply changes now state the
privileged machine they model, and a new unprivileged-permission
double — apply would succeed, restore would be denied — proves the
refusal happens with zero writes.  Against the pre-fix backend that
test failed exactly as the defect predicts (the competitors were
left at +5 and +7); with the fix it passes.  The live writer was
already disabled by the held draft; it is now also incapable of
writing until a privileged path exists and is reviewed.

The same review found a second, smaller defect, fixed in the same
change:  Gentle Tame asks for a scheduling value of 10 and changes
no class, which is below the tamed read's strong signal (15 or the
background class) — so a Gentle-tamed process read as untamed, and
its row offered Tame again instead of Restore Priority.  Tame now
keeps a record of the processes it itself changed, and the read
consults it:  every Tame this app applied, at any strength, offers
its restore, and a process lowered by anything else does not read
as tamed.

## What Is Not In This Slice

- No live activation, anywhere.  The writer is wired but the pull
  request is a held draft; turning it on is a separate decision.
- The Maintain tab is untouched, as the issue requires.
- The engine's own outcome wording is slice 1's, surfaced as written.
- The phone cannot start a Prioritize; HH-278 is a Mac Activity
  feature, and the only phone change is the corrected Tame copy.

## Follow-On — Dec 16, 2026 (Jet, after verifying the seq 639 fix): Tame's own irreversibility

Jet verified the Focus side of the seq 639 blocker at a643eb65 and
named the remaining gap:  Tame writes priority directly, and what it
writes has the same irreversibility Focus had.  The audit (XNU
source read directly — bsd/kern/kern_resource.c):

- The scheduling value:  Tame raises it (lands, unprivileged), and
  the restore lowers it, which `donice` refuses to any
  non-superuser (EACCES).  **The value cannot be restored by this
  app, at any strength.**  Tame also recorded no baseline, so even
  a permitted restore aimed at 0 rather than the found value.
- The background class:  its setter (`do_background_proc`) checks
  ownership only, in both directions, so the write is restorable;
  but its getter reads the caller's own task, so the class a
  process held before Tame is unreadable, and the shipped restore
  cleared the class unconditionally — including for tames that
  never set it.
- A denied restore reported the raw system error ("Nothing was
  restored: <Name>: Operation not permitted.") even when the class
  step had in fact landed, and multi-step writes were
  uncompensated in both directions:  a class change left by a
  failed tame was not even recorded, and a class clear left by a
  refused restore was reported as total failure.

The treatment, per component, under the issue's own term —
"surface unsupported/skipped rather than quietly leaving a process
tamed":

- **Value:  explicit restore-unavailable handling.**  Refusing the
  write would retire a shipped feature whose slow-down is the
  product; what was missing was the honesty.  The Mac and iPhone
  confirmations and Settings now state before applying that Hog
  Hunter cannot raise a priority back and the slow-down lasts
  until the process quits.  TameRecord entries (v2) record the
  baseline read before the change, the value applied, whether this
  tame set the class, and whether the value can be put back.  A
  refused restore reports the plain-language reason, a partial
  restore reports as `.partial`, and the record is rewritten to
  the true remaining state after every attempt.
- **Class:  record-gated restore + compensation.**  Restore
  Priority clears the class only when the record says this app
  set it (a member with no record keeps the shipped attempt).  In
  tame, a value failure after the class landed triggers a class
  rollback, and whatever remains is recorded.
- The derivation is stated once, apart from the live reads:
  `ProcessControl.restoreAvailability(step:privileged:)` —
  value:  privileged only;  class:  available to the owner.

Two acceptance items from the same review:

- **The iPhone Tame confirmation no longer hard-codes the
  strength.**  It rendered "+20 · macOS background scheduling"
  while the Mac applied its saved strength (Gentle is +10, no
  class).  The first fix carried the saved strength in the
  snapshot as data and rendered the claim from it; Jet's seq 651
  review then named the deeper problem — the Mac rereads its
  setting when the command arrives, and the setting can change
  between the phone's snapshot and that moment, so a named
  strength is a promise the protocol cannot keep.  The shipped
  form is his option (a):  the confirmation states that the
  action uses the Mac's current Tame setting and names no
  strength at all.  Option (b) — the request carries the
  displayed setting and the host refuses a changed one — was
  not taken:  the tame request carries no setting today, so
  (b) is new protocol surface, which his ordering reserves.
  The snapshot carries no strength either; a stale payload from
  the superseded build decodes as an unread field.  Fixtures
  pin the claim-free text and that a stale Gentle or Strong
  payload cannot put a claim into it — under (a) the unknown
  case and the changed-setting case are the same case.  The
  phone's Restore Priority confirmation was aligned in the
  same pass:  it no longer states the priority will be
  restored; it says the restore may be refused and the result
  will say what happened.
- **Prioritize shows its unavailable state.**  Disabled-with-
  explanation, in the row menu (the item stays visible, disabled,
  with the reason beside it) and in the Focus bar (a standing
  unavailable card with the reason).  The state is derived —
  `ActivityFocusLiveBackend.startAvailability` is `exactRestore`
  read over the strength's own steps — and `HogStore.prioritize`
  refuses with the same explanation.  Unprivileged, both
  strengths are unavailable; privileged, Mild is available and
  Moderate is not (the class step has no exact restore at any
  privilege).

Named corners, on the record:  (1) `isTamed`'s background term
still reads the legacy getter, which answers with Hog Hunter's
own class rather than the target's; the value signal and the
record carry the read, and this change makes the restore consult
the record — the predicate is left as the seq 639 lane left it.
(2) If a value restore lands while its class clear fails, the
record keeps the class entry, but the tamed read's stale-record
drop can still retire that entry when the process reads at its
baseline; the corner needs a privileged value restore and a
failed class clear in the same attempt.  (3) Compensation in tame
puts back the steps the tame itself landed; a process that was
already in the background class before the tame is
indistinguishable from one the tame moved, because the class
cannot be read back.

The pull request remains a held draft, unarmed; nothing here was
run against a real process outside the repo's own CI test
pattern, and nothing was installed or run on Jay's Mac.
