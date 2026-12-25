# Hog Hunter Never Deletes An iOS Simulator (HH-304, 2026-12-25)

Owner decision, December 25, 2026: "don't delete ios sim anymore".

## What Happened

At 4:24:55 PM the iOS 27.3 simulator runtime was deleted from the owner's Mac while another agent was using it, and it had to be downloaded again.  `CoreSimulator.log` records the delete and does not name the program that asked for it.

Hog Hunter's full maintenance run went from 4:12:19 PM to 4:25:19 PM.  Its `cleanmymac_cli` step ran `cleanmymac clean junk --force` and then `cleanmymac optimize purgeable` from about 4:19:17 to 4:25:14.  The 14 runs of that step before it took 6 to 42 seconds each, and this one took 357.  No other step in the run touches a runtime, and no agent record found on the Mac holds a matching command.  So the cause is almost certainly CleanMyMac.  That rests on timing, not on a log that names it, and which of the two commands did it is not known.

## What Changed

- **CleanMyMac never runs.**  The `cleanmymac_cli` step and `hoghunter-clean --cleanmymac` say why and start nothing, whatever a saved setting says.  It is closed source, so nobody can show what it leaves alone.  Both of its commands are gone, because either could be the one.
- **The two simulator rules only list.**  `simulator-runtimes` deleted older runtimes under 40 GB free, and `duplicate-sim-runtimes` asked `simctl` to delete a second image at 25 GB free or less.  Both are report only now, and the code that asked for a delete is gone.
- **The delete itself refuses one.**  `is_simulator` sits inside `is_forbidden`, which `apply_delete` asks for every delete.  It refuses a device, a runtime, a runtime image, Xcode's copies for parallel tests, and any folder that holds them, whichever rule names it.  `CoreSimulator/Caches` still goes, because Xcode rebuilds it.
- **Settings and the iPhone lose two switches.**  CleanMyMac CLI Sweep and Remove Unavailable Simulator Runtimes were switches for steps that do nothing.

A person can still remove simulator devices in the app's Disk Cleaner, where the rows are never ticked for them, or remove a runtime in Xcode.

The same change in AI-Fleet-Coordinator takes `simctl delete unavailable` and CleanMyMac out of the Mac's older cleanup scripts and out of the instructions agents read.

## What It Costs

Disk space.  A runtime is about 8 GB, and an old or duplicate one now stays until a person removes it.
