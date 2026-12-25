# Lane Dependency Cleanup Under Pressure (HH-295)

## What Happened

On December 25, 2026, between 1:25 AM and 7:35 AM, the fleet volume went from 86% to 96.5% used.  Seven scheduled runs of `hoghunter-maintain` removed about 40 MB between them.  Every one reported `fleet-lane-deps` as "no eligible candidates".  A lane-by-lane check that morning found 17.27 GB eligible under the rules already in force.

## Why

1. A scheduled run looked at one of seven groups a day, however full the volume was.  All seven runs fell on the same UTC day, so all seven looked at the same group.
2. A whole-fleet run could not have made up for it.  One 300,000-entry allowance was shared by every lane, and passing it threw away the lanes already checked.  One BotFleet lane alone holds 297,285 entries.
3. `esbuild` hard-links its binary to several names.  Removing one name moves the change time of the others, which the engine read as an edit, so it left the folder half removed.

## What Changed

`scripts/server-maintenance/README.md`, Lane Dependency Coverage, has the rules.  In short:

- Each lane has its own allowance, and a lane that cannot be finished is deferred and counted, never silently dropped.
- With the fleet volume under pressure a scheduled run covers every lane, and the starting group moves on each four-hour slot.
- At 85% used the age floor is 24 hours instead of 3 days (HH-249 decisions 2 and 5, the floor the Mac engine already uses).  Lanes with uncommitted edits keep 3 days.
- New at every floor:  a lane is left alone if a process sits anywhere inside it, or if it was committed to or edited in the last 24 hours.
- Every idle check is read again after a folder has been walked, just before its first file goes.
- Largest folder first, and no folder is started without time to finish it.

Which folder names count as regenerable has not changed, and neither have the Git ignore and tracked-file checks.  No lane, branch or commit is ever removed by this step.

## What It Does Not Do

Retiring merged lanes on the server on a schedule is still off (HH-286), and scratch data, releases and backups on the volume keep their existing rules.
