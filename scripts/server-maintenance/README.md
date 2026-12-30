# Server Maintenance

Source-managed, on-demand root tool and compatibility entry point for the existing cron schedules.  Default invocation is `scheduled`.  Either root or the separately mounted fleet volume triggers inventory at 80% used or at most 25 GiB available.  Usage divides allocated blocks by allocated plus user-available blocks, the same basis as `df`, rounded to two decimals.  Each reading reports `reserved_bytes` separately.  Swap usage never triggers disk deletion.

## Lane Dependency Coverage

Each lane is judged alone, under its own allowance of 1,000,000 entries and its share of the work budget.  A lane that is too large, or not reached in time, is deferred, and the lanes already checked keep their result.  The row reports `lanes: {checked, deferred}`, and any deferred lane makes it `partial`, so "no eligible candidates" always means every lane in scope was looked at.  Only a run that finished no lane at all reports `inventory_complete: false` and no counts.  Until HH-295 one 300,000-entry cap was shared by the whole inventory and passing it discarded every lane, and a scheduled run saw one of seven groups a day however full the volume was.

| Fleet volume | Scheduled scope | Age floor |
| --- | --- | --- |
| Not under pressure (the run is for the root disk) | One of seven groups each UTC day, reassigned every cycle | 3 days |
| Under pressure (at least 80% used, or at most 25 GiB free) | Every lane, starting one group later in each four-hour slot | 3 days |
| At least 85% used | Every lane, as above | 24 hours |

The 85% line and the 24-hour floor are HH-249 decisions 2 and 5, and match the Mac engine (`DEPS_MIN_HOURS` in `scripts/vacuum/lanes.py`).  A lane with uncommitted edits to tracked files keeps the 3-day floor.

At every floor the lane itself must also be idle for 24 hours:  no process has its working directory anywhere inside it, its last reflog entry and its `HEAD` file are at least that old, and no uncommitted file changed since.  The reflog is read by its last entry because Git's own expiry rewrites the file in every lane at once, and the index is not read because any `git status` rewrites it.  A fact that cannot be read means the lane is in use.  The lane is judged once before its first folder is walked, and again before each folder is removed.  A folder that a later check keeps is counted in the row's reason.

Removal takes the largest folder first.  Every idle check runs before a folder is walked and again between that walk and its first unlink, with the process list read last.  It starts no folder without the time to finish it, because a folder cut short has fresh timestamps and would wait out the age floor again:  at least 20 seconds of budget, and one second for every 8,000 entries counted in the walk.  A folder that does not fit is left whole, counted, and tried again by the next run.  Hard links inside one folder (esbuild links its binary several times) are removed together, unless the file changes in any way after the first name goes.

An explicit scan or run covers the whole fleet unless a manual operator selects exactly one linked lane.

```sh
sudo -n /usr/local/sbin/hoghunter-maintain scan --manual --strategy fleet-lane-deps --lane Repo/lane-name
```

The selector accepts two plain names and is unavailable to scheduled runs or other strategies.  Git checks run with the verified checkout owner’s UID, primary group and fleet access after validating both sides of the worktree registration.  Every candidate must be ignored and contain no tracked files, including on recheck.  The parent retains its system-wide open-file and cwd checks.  A Git refusal preserves the tree.  A directory that remains after some files were unlinked is reported as partial.

## Idle Lane Retirement

`fleet-lane-retire` (HH-286, approved by the owner on December 29, 2026) removes a whole linked worktree at `/mnt/fleet-extra/apps/lanes/<Repo>/<name>` once nobody uses it and nothing in it can be lost.  It is the one strategy that a scheduled run performs even when neither disk is under pressure; on a healthy host it is the only one that runs.  Any fact that cannot be read keeps the lane.  The row counts the lanes it kept under `held`, by the reason below, and never names one.

| Rule | `held` reason |
| --- | --- |
| Both sides of the worktree registration agree and belong to the lane owner | `invalid-registration` |
| No `.janitor-keep` on the lane, a parent or anything inside; not locked with `git worktree lock` | `keep-marker`, `locked` |
| No merge, rebase, cherry-pick, revert or bisect in progress, and no Git lock file | `operation-in-progress` |
| No refs that exist only in this worktree, no submodule, no repository inside it | `private-refs`, `submodule`, `nested-repository` |
| `HEAD`, its reflog and every entry in the tree, ignored ones and folders too, are at least seven days old by mtime and ctime | `recently-active` |
| Every commit named in the worktree's own HEAD log is on a branch, a remote ref or a tag, because removing the worktree deletes that log | `reflog-only-work` |
| No process has its working directory, an open file, a mapping, a mount or a command-line argument in it | `in-use` |
| At most 400,000 entries; only files, folders and links on this disk; every folder can be emptied by the owner | `too-large`, `unusual-entry`, `not-removable` |
| `git status` is empty, untracked files included, except for the deletions described below, and no index entry is assume-unchanged or skip-worktree | `uncommitted`, `hidden-index-entry` |
| Everything Git ignores is in a folder a tool rebuilds (the lane dependency names, tool caches, Cargo `target`) that holds no committed file, or is `*.pyc`, `*.tsbuildinfo` or `.DS_Store` | `ignored-files` |
| `origin` fetches from and pushes to github.com, and every commit of `HEAD` is on an `origin` branch as of the last push or fetch | `not-on-github`, `unpushed` |
| `HEAD` is reachable from a local branch, which is never deleted | `no-local-branch` |
| No systemd unit, cron file or installed script names it, and no other lane links into it (three levels of each lane, and the packages in each `node_modules` met there) | `referenced`, `references-unknown` |

The GitHub check reads the local remote-tracking refs.  It makes no network call and needs no credential.  A squash-merged lane whose remote branch was deleted and pruned therefore stays, as `unpushed`.

A cleaner once deleted committed files from `build` and `__pycache__` folders in many lanes.  A lane counts as clean when its only changes are unstaged deletions of such files (at most 1,000) and nothing is staged.  Every other rule, the idle age included, is judged before anything is written.  After the audit record, `git restore` puts back exactly those files as the lane's owner, and Git must then report a clean lane on the same commit with no process in it; otherwise the lane stays, with its committed files back.  The audit record's `restored_files` is the number of files to be put back.

Every rule runs in the inventory and again, from fresh facts, right before each removal, with the process list read last.  The removal is `git worktree remove` without `--force`, run as the lane's owner under the dispatch record.  Before it, the audit log gets a `lane-retire` record with the path, branch, head, Git store, bytes and idle days; without that record nothing is removed.  To restore a lane:

```sh
git --git-dir <git_common_dir> worktree add <path> <branch>
```

When `branch` is null the lane was on a detached head: use `worktree add --detach <path> <head>`.  If Git refuses with exit code 128 and the registration is still whole, the lane was left untouched and counts as kept.  A restore that ends with an error and leaves no index lock also only keeps the lane.  These are the two exceptions to the rule that only a zero exit clears a dispatch record.  Any other failure keeps the dispatch record and the lock for inspection, as for every mutation.

It uses at most 30 seconds of the work budget while other strategies are selected, half of it for the inventory, and the whole budget when it runs alone.  A removal needs 10 seconds plus one for every 8,000 entries.  Lanes left over are counted in `lanes.deferred` or in the row's reason and make the row `partial`; the order changes in every four-hour slot.

To change the floor, write `{"min_idle_days": N}` (1 to 90) to `/etc/hoghunter/lane-retire.json`.  The file and its folder must be owned by root and not writable by group or others.  A file that is present but not usable turns the strategy off, and its row reports `failed`.

## Invocation

```sh
sudo -n /usr/local/sbin/hoghunter-maintain scan
sudo -n /usr/local/sbin/hoghunter-maintain plan --strategy package-cache
sudo -n /usr/local/sbin/hoghunter-maintain run --strategy package-cache --confirm --dry-run
sudo -n /usr/local/sbin/hoghunter-maintain run --strategy package-cache --confirm
```

All invocations remain pressure-gated unless scan, plan or run explicitly includes `--manual`, except that a scheduled run always performs `fleet-lane-retire`.  `run` requires at least one named strategy and confirmation.  Duplicate or unknown strategies fail closed.   `scan`, `plan`, and `--dry-run` never acquire locks, create status files or write audits; their inventory commands are read only.  Docker's own read commands may maintain its internal client metadata.

| Strategy | Eligibility | Deletion |
| --- | --- | --- |
| `package-cache` | Single-link `.deb` files in `/var/cache/apt/archives`; mtime and ctime at least seven days old; not open | Unlink exact unchanged files while holding apt's archive lock |
| `rotated-logs` | `*.log.NUMBER.gz` in `/var/log/fleet-backup`; mtime and ctime at least 30 days old; not open; no audit/auth/security name | Unlink exact unchanged files |
| `docker-build-cache` | Default local builder only; regular, private, immutable, reclaimable records unused for seven days (accepts ISO-8601 and BuildKit relative `LastUsedAt` durations) | Exact record ID with all age/in-use/type guards repeated in `buildx prune`; at most 20 records |
| `git-tmp-pack` | `tmp_pack_*` files only inside `<repo>/.git/objects/pack` and `worktrees/*/objects/pack` under `/mnt/fleet-extra/Code` or `/root/Code` (recursive repo-directory walk up to depth 2, skipping dotfiles and repo working trees); mtime and ctime at least seven days old; not open | Unlink exact unchanged files through their parent directory descriptor |
| `node-package-cache` | Any single-link file under the fixed npm/pnpm cache roots (`/root`, `/home/jay`, and `/mnt/fleet-extra` including `/mnt/fleet-extra/agent-cache/npm/_cacache`, `/mnt/fleet-extra/agent-cache/cache/pnpm`, `/mnt/fleet-extra/pnpm-store`, `/mnt/fleet-extra/.pnpm-store`); mtime and ctime at least seven days old; not open | Unlink exact unchanged files through their parent directory descriptor |
| `fleet-scratch` | **Report only since HH-311:  nothing is removed.**  Lists single-link regular files untouched for at least three days under `/mnt/fleet-extra/apps/scratch`, `/mnt/fleet-extra/agent-cache/tmp`, and `/mnt/fleet-extra/scratch` (skipping `.git` checkouts/worktree markers, `node_modules`, `bin`/`bin-shim`/`node26bin`, `.janitor-keep`, and archive/backup/db/recovery artifacts such as `.tar.*`, `.tgz`, `.zip`, `.sql`, `.sqlite*`, `.bak`, `*recovery*`, `*backup*`, `*salvage*`); not open | None |
| `fleet-agent-cache` | Single-link regular files untouched for at least seven days under `/mnt/fleet-extra/agent-cache/{cache/pip,pip}`, `/home/jay/.cache/pip`, and `/root/.cache/pip` (pip only:  installed browsers, uv, node-gyp and Prisma folders are never touched) (per-root 400,000-entry walk budget); not open | Unlink exact unchanged files through their parent directory descriptor |
| `fleet-lane-deps` | Untracked regenerable dependency/build directories matching `scripts/vacuum/lanes.py` `REGENERABLE_NAMES` less `DerivedData` (`node_modules`, `.next`, `.turbo`, `dist`, `build`, `.gradle`, `Pods`, `__pycache__`, `.venv`, `.pytest_cache` — never removal-only `.mypy_cache`/`.ruff_cache`, with every candidate requiring `git check-ignore`, and Cargo `target` with sibling `Cargo.toml`) inside linked worktrees under `/mnt/fleet-extra/apps/lanes` (depth <= 2 outer dir scan, regular `.git` file, `git ls-files` clean failing closed on probe errors/truncation, whole tree untouched for the age floor above, lane idle for 24 hours, no nested `.git`, no keep marker, not open/cwd; bounded per lane at 1,000,000 entries, and a lane past its bound is deferred) | Unlink entries bottom-up through `O_DIRECTORY \| O_NOFOLLOW` parent fds, largest folder first; credit `removed_count` per removed folder (`st_nlink == 1` regular file bytes only) |
| `fleet-lane-retire` | Whole linked worktrees idle for seven days that pass every rule in Idle Lane Retirement above; runs on schedule without disk pressure | `git worktree remove` without `--force`, as the lane's owner, after an audit record; branches are never deleted |
| `stale-tmp` | Single-link regular files directly in `/tmp`; mtime and ctime at least seven days old (chosen default); not open; directories and nested files untouched | Unlink exact unchanged files |
| `agent-tmp-dirs` | Whole orphaned agent scratch **directories** directly in `/tmp` (HH-260): the directory and every entry inside (bounded walk, 2,000 entries) untouched for at least seven days; name not on the system denylist (`.X11-unix`, `.ICE-unix`, `.font-unix`, `.Test-unix`, `.XIM-unix`, `snap-private-tmp`, and the `systemd-private-` / `snap.` prefixes); no symlink or other non-regular entry inside; nothing inside open and the directory not any process's cwd; no keep marker. **Report-only in every mode** until the owner agrees the directory naming; `AGENT_TMP_DIRS_REPORT_ONLY` in `maintain.py` is that decision. The report counts the trees and their bytes under the filesystem that really holds them (the `/tmp` tmpfs), separately from the root filesystem | Per-tree revalidation at removal time (unchanged stat, fresh bounded walk, nothing open, nothing fresh), then files unlinked through their own parent directory descriptor and directories removed bottom-up; hard-linked files are unlinked but never credited bytes |
| `apt-crash` | Single-link `*.crash` files in `/var/crash`; mtime and ctime at least seven days old (chosen default); not open | Unlink exact unchanged files |
| `journal-archived` | Archived `*.journal~` files under `/var/log/journal` (at most two levels deep); mtime and ctime at least 30 days old (chosen default); not open; active `*.journal` files never eligible | Unlink exact unchanged files through their parent directory descriptor |
| `docker-images` | Explicit selection only; images older than seven days, dangling or tagged; a tagged image is eligible only when it is not among the newest two generations of its repository; no image referenced by any container (running or stopped); an image with more than one tag is never eligible; an image another image was built from (a dependent child exists) is never eligible; no `hoghunter.keep` or `janitor-keep` label | Revalidate eligibility; exact image ID removal without force; Docker refuses container references |

The five strategies marked with chosen defaults were ported for HH-241 from the reclaim classes measured on 2026-11-30 (npm/pnpm caches, stale git `tmp_pack` files, stale `/tmp`, apt crash files, archived journals).  The retired host script that previously did this work was not in the repo, so its exact thresholds could not be verified; the floors above are chosen defaults at least as strict as the pre-existing file strategies, and the guardrails are the tool's own: age floors, open-file skips, keep markers, no symlink traversal, never a volume prune, never `docker image prune -a`, and never the containers themselves.  Walks are bounded at 400,000 visited entries and never enter `node_modules`.

Image inspection uses one selected-field JSON object, so pipes inside labels cannot corrupt parsing.  Each removal revalidates its exact image identity, its container references, and — for a tagged image — the per-repository retention set, all read fresh, so a reference or a newer generation that appeared after the scan still prevents removal.  Tagged generations superseded by a newer generation of the same repository are reclaimable (HH-242: the 6.985 GB measured reclaimable on 2026-11-30 was tagged generations, not dangling images); the newest two generations of each repository are always retained — the current generation and the rollback target before it.  Scheduled defaults omit image removal because unused deployment images can still have rollback value.  No package-manager blanket clean, container removal, volume prune, filesystem traversal under data volumes, database manipulation, cache dropping, swap cycling or sysctl exists here.  Case-insensitive `.janitor-keep` on any relevant parent and symlink components refuse work.  The file inventory is shallow and capped at 1,000 directory entries; process inventory is capped at 10,000 entries and 50,000 file descriptors, within the global deadline.  An unreadable or incomplete active-file inventory refuses the file strategy.

## Result Contract

Stdout is exactly one JSON object, `schema_version: 1`, `tool: "hoghunter-server-maintenance"`.  Modes are `scan`, `plan`, `run`, `scheduled`.  Status is `planned`, `ran`, `skipped`, `partial`, `failed`, or `cancelled`.  A strategy reports `candidate_count`, `removed_count` (verified file unlinks), `attempted_count` (accepted Docker operations), `status`, and a bounded reason.   `ran` means eligible operations completed; it does not imply positive physical reclaim.   `partial` means interrupted/incomplete work or mixed successful and failed strategies.  Failed/cancelled/partial exits 1; other outcomes exit 0.

`thresholds` reports the pressure gate as numbers (`used_percent_at_or_above`, `free_bytes_at_or_below`), so a UI can say when a scheduled run would wake instead of restating the constants by hand.  A strategy that could size its candidates reports `reclaimable_bytes`: exact `st_size` sums for the file strategies, the one-inspect `Size` of each eligible image for `docker-images`, and the parsed buildx `Size` only when every candidate's value parsed (image sizes are each image's own uncompressed size, so shared layers across images make that sum an upper bound of the space a removal frees, not an exact one); an unknown size is always omitted, never guessed, and the result's top-level `reclaimable_bytes` sums only the strategies that stated one, with `reclaimable_complete` false when any strategy could not. 

`before` and `after` contain root `free_bytes`, `total_bytes`, and `used_percent`.  `observed_free_delta_bytes` is signed and can include concurrent host activity.  `removed_file_bytes` counts logical bytes successfully unlinked after active-file checks, and `removed_file_bytes_by_filesystem` breaks that total down by the verified `st_dev` that held each removed file; neither claims APFS/reflink/other physical allocation recovery.  `reclaimed_bytes` is conservatively zero because this implementation has no authoritative physical reclaim meter.  Never convert an unrelated root free-space gain into attributed reclaim.  Duration, strategy counts, cancellation, and lock acquisition/release evidence travel with every result.

The shared mkdir lock is `/run/fleet-housekeeper.lock`.  Its mode-0600 owner record carries PID, Linux process start ticks, directory inode, and a nonce.  Recovery requires a root-owned record with the exact known schema, no dispatch or unknown files, and a provably dead PID or a validated different process-start token under a separate flock guard; unreadable, malformed, symlinked or changed records stay held.  A known live owner or contended guard is a benign busy skip.  Unknown locks and pending dispatch evidence return a visible partial failure that requires inspection.  No age force-break exists.  Before each external mutation, the tool creates and fsyncs a mode-0600 `dispatch.json` inside the lock and fsyncs the directory before launching its CLI.  Only a confirmed zero exit clears that record.  SIGKILL/OOM of the parent, nonzero exit, timeout or an exception leaves dispatch evidence that blocks release and dead-owner recovery, even if the detached CLI or daemon outlives its parent.  Timeout/cancellation kills and reaps the owned subprocess group before releasing the lock.  A read-only inventory timeout releases the lock after successful owned-group termination and reap.  If group termination or reap cannot be confirmed, the owner record becomes deliberately ineligible for automatic recovery and the lock stays held.  A mutation timeout retains its pre-dispatch marker even after the CLI is killed and reaped, because Docker's daemon may continue a request after its CLI dies.  An operator must establish that work stopped before retiring that lock.

Each result carries `started_at` and, for a run that reached its end, `finished_at` (UTC ISO 8601), so the audit and its readers can place a run in time without trusting file mtimes.  The Mac's supplemental collector reads the audit's tail into the server snapshot as a bounded maintenance history (finished runs only: time, mode, status, measured signed free-space delta and item counts, newest ten).  Strategy ids appear only inside counts; no path, argument or owner from the audit record travels there.

Commands have 20-second deadlines and a 1 MiB stdout cap; each invocation has a 90-second work budget.  Filesystem operations cannot interrupt a stuck kernel syscall.  SIGINT/SIGTERM request cooperative cancellation.  Mutation writes root-only started/finished audit records to `/var/log/hoghunter-maintenance.jsonl`; an unavailable starting audit prevents deletion.  The scheduled cron's existing output capture also receives the final JSON.  No background service or new schedule is installed.

## Explicit Manual Control

The Mac server panel offers a read-only Scan and one confirmed Run Now with explicit choices.  Package cache, rotated backup logs and Docker build cache start selected; Docker images start off and need a separate acknowledgement that removal can eliminate local rollback images and require downloading or rebuilding.  The request freezes its host, mode and choices when confirmation opens.  Containers, volumes, active logs and unknown resources remain out of scope.

```sh
sudo -n /usr/local/sbin/hoghunter-maintain scan --manual --strategy package-cache
sudo -n /usr/local/sbin/hoghunter-maintain run --manual --strategy package-cache --strategy docker-build-cache --confirm
```

`--manual` is accepted only for scan, plan and run; scheduled mode rejects it before work starts.  It bypasses the pressure gate only: age, current-use, type, exact identity, keep markers, local-builder checks, audit and shared lock/uncertain-dispatch rules still apply.  The structured result adds manual=true for these requests, with unchanged default/legacy wire fields.  Read-only modes do not delete, acquire cleanup locks or write maintenance audits; scans can still return partial or unavailable evidence.

Include in Mac Maintenance controls only whether this Mac schedules its remote step through the existing settings and Infisical save path.  Manual Scan and Run Now do not require that option.  The server’s native schedule is independent and unchanged.  The panel reports candidate/file/request counts, logical removed-file bytes and observed signed available-space change separately; Docker requests and engine reclaimability are never labelled physical bytes freed.

## Deployment

Run only from a reviewed checkout.  The helper defaults to a plan, writes no files in that mode, and prints hashes and modes without displaying the previous script body.

```sh
sudo -n /usr/bin/python3 scripts/server-maintenance/deploy.py
sudo -n /usr/bin/python3 scripts/server-maintenance/deploy.py --apply --expect-legacy-sha256 EXPECTED_HASH
```

Apply requires root and the expected hash of the current compatibility path.  It backs up the original body and mode manifest under `/var/backups/hoghunter-maintenance`, installs an immutable hash-named version at `/usr/local/libexec/hoghunter-maintenance/v1-HASH/maintain.py`, then installs the mode-0700 root launcher and mode-0755 compatibility wrapper.  Paths containing symlinks are refused; writes use sibling temporary files, fsync, atomic replacement and post-install hash/mode/owner verification.  Rechecks protect the legacy cutover from a changed original.  A root-only deployment audit records the manifest.  The helper never invokes maintenance and never changes cron schedules.

The existing wrapper path stays `/etc/cron.daily/coolify-auto-maintenance` and only execs the new launcher in scheduled mode.  Non-root SSH callers require a narrowly authorized `sudo -n` path; Hog Hunter uses that fixed prefix.  Existing direct callers of the root-only executable may fail on permission and must be verified separately.  Rollback is an explicit operator action: preserve the backup; restoring the hazardous old body/executable mode would re-enable its old behavior and is not a routine rollback.

```sh
python3 scripts/server-maintenance/test_maintain.py
python3 -m py_compile scripts/server-maintenance/maintain.py scripts/server-maintenance/deploy.py scripts/vacuum/engine.py
sh -n scripts/server-maintenance/coolify-auto-maintenance
swiftc -frontend -parse Sources/Storage/ServerControl.swift Tests/HogHunterTests/ServerControlTests.swift
```

## Exact Buildx Identity Selectors

The tool uses Buildx, whose prune selector conversion maps an id value to a BuildKit regular expression.  Each already allowlisted alphanumeric cache identity is therefore anchored with ^ and $ before dispatch, so an overlapping prefix or suffix ID cannot match.  The age, in-use, immutable/private/type and local-builder checks are unchanged.  The legacy Docker builder API is not interchangeable: its v28 source permits id but excludes mutable/immutable selectors.  No real prune was required to verify this contract.

Primary references: [Docker Buildx prune selectors](https://docs.docker.com/reference/cli/docker/buildx/prune/), [Buildx selector conversion](https://github.com/docker/buildx/blob/v0.36.1/commands/prune.go), and [Moby v28 builder filter validation](https://github.com/moby/moby/blob/v28.0.0/builder/builder-next/builder.go).
