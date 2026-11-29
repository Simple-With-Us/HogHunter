# 2026-11-29 — Server Orphan Reaper and Regimen Partial-Run Backoff (HH-239)

Owner request, November 29:  clean the server, fleet-extra, the Mac and its external drive semi-aggressively, including memory and swap held by hung apps, and make Hog Hunter keep both machines maintained so agents stop being asked.

## What the cleanup found

- Server, 2:17 AM:  root 84% used (49 GB free), swap 25 of 32 GB used with 15 GB of RAM available.  46 orphaned processes owned by `jay` held about 5 GB:  42 idle tsx `chat-bridge.ts` test servers from one Clutch lane (parent gone, zero connections, up to 59 hours old), an inline `python3 -c` diff spinning one core for 95 hours, and 3 test hosts whose temp folder had been deleted.  No server job reaped orphaned processes; every existing janitor is disk-only.
- Server root:  a failed Usage-Monitor weekly R2 archive (missing R2 archive credentials) left an 8.9 GB snapshot in its work folder.  Removed by hand after checking the job lock was free and nothing held the files open.  The archive script should remove its work folder on failure; that is Usage-Monitor's change, not this one.
- Mac:  the in-app regimen's `lastRunAt` stayed at November 3 while `lastPartialRunAt` kept moving, because every scan came back partial and a partial run retried the whole-disk scan after a flat hour, whatever interval the owner set.

## What changed

1. `scripts/server-status/reaper.py`, `hoghunter-reaper.service` and `hoghunter-reaper.timer`:  an hourly reaper with three positively identified classes (`deleted-cwd`, `idle-lane`, `runaway`), two observations at least 45 minutes apart, the protections of `control.py` plus system services, containers, unit main processes, terminals, session keepers and keep markers, pidfd signalling with identity re-checks, and a root-only audit.  Details and the deploy commands are in `scripts/server-status/README.md`.
2. `CleanRegimenRunner`:  the partial-run backoff doubles with each partial run in a row (1, 2, 4 ... hours), is capped at the regimen's interval, and a completed run or a new schedule resets it.  A partial run recorded before this change still waits the old hour.

## Not changed

- The Z Code session holding 82 MCP servers is not an orphan:  every one is still connected to its live parent.  Outside the reaper by design.
- Local backups under `/backups`, BotFleet migration backups and its release-prep rollback copy keep their owners' retention.
