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

## What Is Not In This Slice

- No live activation, anywhere.  The writer is wired but the pull
  request is a held draft; turning it on is a separate decision.
- The Maintain tab is untouched, as the issue requires.
- The engine's own outcome wording is slice 1's, surfaced as written.
- The phone cannot start a Prioritize; HH-278 is a Mac Activity
  feature, and the only phone change is the corrected Tame copy.
