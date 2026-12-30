# Inactive Lane Retirement (HH-286)

## Owner Decision

Asked "retire server lanes on their own once they've been idle 7 days, have no uncommitted changes and have every commit on GitHub?", Jay answered on December 29, 2026:  "yes it should retire lanes that are no longer active on its own", with "aggressively clean disk space on server and mac both".

This is newer than the December 2 decision recorded on HH-249, which held and escalated a lane whose pull request was closed unmerged.  On the server, which reads no pull request state, such a lane now retires like any other once it meets the rule.  On the Mac, where the lane doctor reports the state, a lane whose HEAD is the head of a closed-unmerged pull request is still held (HH-298).  One with later commits pushed reads as having no pull request and can retire.

## Server:  `fleet-lane-retire`

A strategy in `scripts/server-maintenance/maintain.py`, run by the existing four-hourly `hoghunter-maintain` schedule whether or not a disk is under pressure.  The full rule is in `scripts/server-maintenance/README.md`.  It departs from HH-249, which named the `hh-agent` companion as executor:  the maintenance tool already had the lane registration checks, idle checks, lock and audit.

"On GitHub" is judged from local git facts, with no network call and no credential, because the job belongs to no seat:  every commit is on a `refs/remotes/origin/*` ref (it was pushed, as of the last push or fetch) and on a local branch.  The branch is never deleted, and a lane whose own HEAD log names a commit that no branch, remote ref or tag holds is kept, so retiring a lane loses no commit.  A squash-merged lane whose remote branch was pruned reads as unpushed and stays.

A lane whose only changes are unstaged deletions of tracked files under `build/` or `__pycache__/` (left by an earlier cleaner) has those files restored just before removal.

To bring a lane back, read its audit record in `/var/log/hoghunter-maintenance.jsonl` and run `git --git-dir <store> worktree add <path> <branch>`.

The retention default is 7 days.  A root-owned `/etc/hoghunter/lane-retire.json` with `{"min_idle_days": N}` (1 to 90) overrides it.

## Mac

The Vacuum gains two things (`scripts/vacuum/lanes.py`):

- A lane idle for `retire_inactive_days` (default 7) with no merged pull request can retire, after every existing live refusal.  A lane the doctor reports as closed-unmerged or unknown is kept.
- In a lane idle that long, Xcode DerivedData is removed whatever its folder is called, even when the lane has unsaved source edits (owner:  idle Xcode build output a week old or more).  This runs in the disk-pressure dependency step only.

## Rollout Order

1.  Merge.  The Mac runtime follows `main` by itself, and it must be on this change first:  an older Mac rejects any server result that names the new strategy.
2.  Deploy the server copy with `scripts/server-maintenance/deploy.py`.
3.  Run a `scan`, then one live `run`, and read the audit record.

## Measured Before Merge

- Server:  146 lanes, 20 would retire, about 107 MB.  The rest were active within 7 days, locked, or held unsaved or unpushed work.
- Mac:  no lane would retire today.  53 of 264 checkouts have an unknown pull request state (the doctor's list stops at 500), and many more hold unsaved work or a remote the doctor cannot read.  The Xcode step would clear 1.1 GB.

## First Live Run

December 29:  1 lane was removed and 18 were restored but kept.  Most integration repositories belong to root, and Git, running as the lane's owner, refused the removal from there.  The removal now names that repository as safe for the one command.  Nothing was lost:  the 18 lanes have their committed files back, and because that touched them they wait another 7 days.
