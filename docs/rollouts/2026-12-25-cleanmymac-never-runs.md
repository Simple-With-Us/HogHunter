# CleanMyMac Never Runs (HH-304, 2026-12-25)

Owner, December 25, 2026: "don't delete ios sim anymore".  HH-303 (`2026-12-25-hh-303-simulators-are-kept.md`) stopped Hog Hunter's own rules and steps from touching a simulator.  This stops the program that was running when the simulator went.

## What Happened

At 4:24:55 PM the iOS 27.3 simulator runtime was deleted from the owner's Mac while another agent was using it, and it had to be downloaded again.  `CoreSimulator.log` records the delete and does not name the program that asked for it.

Hog Hunter's full maintenance run went from 4:12:19 PM to 4:25:19 PM.  Its `cleanmymac_cli` step ran `cleanmymac clean junk --force` and then `cleanmymac optimize purgeable` from about 4:19:17 to 4:25:14.  The 14 runs of that step before it took 6 to 42 seconds each, and this one took 357.  No other step in the run touches a runtime, and no agent record found on the Mac holds a matching command.  So the cause is almost certainly CleanMyMac.  That rests on timing, not on a log that names it, and which of the two commands did it is not known.

## What Changed

- The `cleanmymac_cli` step and `hoghunter-clean --cleanmymac` say why and start nothing, whatever a saved setting says.  CleanMyMac is closed source, so nobody can show what it leaves alone.  Both of its commands are gone, because either could be the one.
- Settings and the iPhone show no switch for it.  The step and its setting keep their names, so a saved value still reads and an old run still has a title.
- A test reads the code of the engine and the Vacuum and fails if a CleanMyMac call, or a `simctl` delete or erase, is ever added.

AI-Fleet-Coordinator PR 3336 takes CleanMyMac and `simctl delete unavailable` out of the Mac's older cleanup scripts and out of the instructions agents read.
