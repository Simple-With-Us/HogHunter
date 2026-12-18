# Hog Hunter Lost-Work Monitoring

## Server Commit Audit

HH-284 adds a separate read-only comparison for the private `fleet-server-lanes` inventory.  It consumes the existing server status timer’s local report without launching a second inventory.  Only registered, same-path worktrees of the matching Simple-With-Us integration checkout are compared.  Both the directory age and last commit age must reach 24 hours.  These are age signals only.  The report cannot establish inactivity, authorize a deletion or prove that a build deployed.

Run as the inventory owner with a private mode-0700 state directory.

```sh
python3 -I -B scripts/hoghunter-lost-work.py --server-lanes --state-dir "$HOME/.local/state/hoghunter/commit-audit"
```

The default comparison uses the local mirror’s `origin/main` without fetching.  Add `--verify-github` on an authenticated seat for a paginated, read-only branch inventory through the managed relay.  The live comparison requires GitHub’s main SHA to equal the mirror SHA.  Neither mode publishes code, merges branches, or runs the cleaner.

Private `mirror-commits.json` and `github-commits.json` snapshots hold separate evidence.  Check `observed_at`, `state`, `expected` and `qualified` before using them.  A stale, truncated or invalid inventory, failed probe or incomplete branch walk cannot certify a clean lane.  A fully unchecked run leaves the previous snapshot dated as it was.  The CLI prints counts only and exits 2 on partial or unchecked coverage.

For partial comparisons, `unverified_by_stage` counts gaps in the source inventory, repository lookup or individual worktree check.  The private snapshot’s separate `unverified` list names affected lanes only when both labels have a safe format.  A missing comparison never appears as a clean worktree.  The command line and scheduled log omit both lane lists.

| Evidence | Meaning |
| --- | --- |
| `on_main` | Main’s history contains the exact commit. |
| `tree_on_main` | The entire tree matches one of the last 2,048 main commits.  This catches equivalent squash merges. |
| `paths_on_main` | Every path changed relative to the merge base matches the current main tree. |
| `no_net_change` | The lane has commits but its tree matches the merge base. |
| `off_main` | At least one changed path differs from main.  Inspect the PR and subsequent edits before deciding whether work is missing. |

The private report records the younger of the directory and commit ages as `age_seconds`.  `two_weeks_or_older` counts qualified lanes where both ages reach 14 days.  Neither age measures process activity.

After a history rewrite, a lane parked on the former main line can appear thousands of commits ahead.  `previous_main_heads` counts off-main heads found directly on the first-parent chain of a former tracking tip whose entire tree also appears on current main.  Each matching row names the `previous_main_tip` and `matching_main_commit`.  The audit checks up to 1,024 local tracking reflog entries and at most three matching older tips, with 4,096 first-parent commits per tip.  Missing evidence leaves the comparison unchanged.  The match explains inherited history only.  It cannot establish that an individual change survived, suppress dirty work, or authorize retirement.

`dirty_files` is independent of commit evidence.  In live mode `outside_live_branches` counts commits unreachable from the observed GitHub branch heads, or is null when required objects are unavailable.  Even a positive count can reflect a deleted branch, a squash or a later revision.  Check for an existing PR, confirm its exact head and base, review the remaining differences and preserve unrelated edits.  Never push a stale checkout wholesale.

To attach the local audit to the existing Linux user timer, stage the reviewed script and its sibling `vacuum` package together under `~/.local/lib/hoghunter/audit`.  Install `scripts/server-maintenance/hoghunter-commit-audit.conf` in the user unit’s `fleet-server-status.service.d` directory and reload the user manager.  Verify the next scheduled snapshot against its producer timestamp.  The drop-in runs without credentials or network requests and caps execution independently.  Removing only that drop-in and reloading the manager stops future comparisons.

## Branches Without Checkouts

The Linux status timer also inventories local branches in the fleet integration repositories, even after a worktree is gone.  The second post-step is independent of lane coverage.  Install `vacuum/branch_audit.py` with the launcher and its existing dependencies.  The first pass establishes a private baseline in `branches.json`.  Scheduled output contains counts only.

Before redoing a task, look up its issue ID in the latest local snapshot.  This on-demand output includes private branch names.  A missing name cannot rule out work on a differently named branch, another host or GitHub.

```sh
state="$HOME/.local/state/hoghunter/commit-audit"
python3 -I -B scripts/hoghunter-lost-work.py --local-branches --state-dir "$state"
python3 -I -B scripts/hoghunter-lost-work.py --find-task AFC-1010 --state-dir "$state"
```

Check `state`, `unavailable` and `observed_at`.  The lookup rejects snapshots older than one hour.  `same_tree_as` groups identical file trees in a repository.  `needs_review` means the branch needs a PR and content comparison.  It does not establish that work is missing.  Compare existing PRs, newer edits, branch history and dirty worktrees before recovering anything.  The mirror and live GitHub comparisons have different coverage.

### Recoverable Squash Retirement

Only `--local-branches --archive-squashes` can move a branch.  The timer uses neither credentials nor a network lookup.  A seat retiring a lane supplies the merged PR record through Fleet Tools (AFC-1027).  Keep `merges/` private.  Missing evidence leaves the branch in place.  The report requires two matching observations 10–60 minutes apart.  The commit, merge and branch reflog must be at least fourteen days old.  Each pass can archive at most one branch per repository.

Eligibility requires the same source name, task, main base, PR number and complete tree on the local tip, published PR head and first-parent squash.  Different commit IDs are expected when publication recreates the commit.  Attached branches, tracked remote names, displaced reflog commits, alternate object stores, unstable observations and unverifiable states stay in place.  The process uses the lane creation lock, pins the original commit before retiring the exact local ref and rechecks under Git’s transaction locks.  It never removes worktrees, GitHub branches or archive refs.

The job checks every object introduced since the shared base, including file versions absent from the final squash.  It checks again under Git’s transaction locks.  Partial clones must pass the same check without fetching.  Missing objects, shallow history or an incomplete check keep the branch in place.

List the permanent recovery refs in the matching repository.  Restore under an unused name to avoid replacing newer work.  The recovery ref keeps the entire original history reachable through Git garbage collection.  It shares the repository’s object store and does not replace a separate backup.

```sh
git for-each-ref --format='%(objectname) %(refname)' refs/hoghunter/squash/
git branch --no-track recovered-task refs/hoghunter/squash/<full-original-sha>/<original-branch>
```

To pause retirement, remove only `--archive-squashes` from the installed branch step and reload the user manager.  Both inventories will continue.

## Lane Doctor Dirty Episodes

The first slice reports tracked and untracked Git status entries in allowlisted fleet lanes with no checkout process observed and a Lane Doctor commit/HEAD-age signal of at least 24 hours. It does not need a PR to prove local dirt. It does not interpret an upstream ahead count as work off main, decide that an archived session owns a checkout, or send to the author of a PR. Commit/off-main, explicit archive receipts bound to an exact session generation and checkout, verified maker delivery, and remote phone delivery remain separate work.

**Off by default.** No scheduler, app setting, cleanup action, network sender or credentials are installed by this change. On macOS, the existing Maintain scheduler can consume its existing same-home Lane Doctor v2 cache. It does not start another doctor run. Maintain writes new cache files as owner-only (0600), independent of umask. Older or externally written group/world-readable caches return unchecked; wait for an ordinary private refresh. Do not move or broaden access to the old report. A cached observation must be no more than 15 minutes (the Lane Doctor fresh-report limit, not the relaxed cleanup cache limit) old, complete for the lane, including same host/home, no read errors and explicit producer activity/cwd fields, and newer than the last consumed report. Missing, stale or ambiguous data does not clear a finding. Status reports expected and qualified lane counts and distinguishes checked, partial and unchecked. Partial or unchecked is never an all-clear. Findings are open episodes, not a history of past work. No observed checkout process is not proof that a lane is inactive or that no editor is open. Banners are not available in this change. Before any banner rollout, bound gaps between observations, test stale and missing samples, verify the installed producer, and report reserved attempts separately from confirmed delivery.

The original `--report` mode has no sender, calls neither SSH nor Git, and never runs a cleanup entry point.  It needs a separately verified local Lane Doctor v2 producer in the same account and home, with an owner-only regular report generated using the consumer's default three-day cleaner policy floor.  A different floor returns unchecked.  Do not substitute `hh-agent lanes` output or a report fetched from another host.  The server commit audit never touches the allowlist, manual holds or dirty episode ledger.

## Review and qualification

- Use a purpose-owned mode-0700 state directory. On Mac it is the `lost-work` subdirectory in the configured Maintain data directory. The local owner supplies an `allowlist.json` object keyed by canonical checkout paths, with entries with `repo`, `lane`, `device` and `inode` fields; pin the locally verified checkout directory device/inode and refuse replaced or symlinked roots. Qualify these against local checkout ownership before enabling. Use plain safe repo/lane labels, not paths, branch names, tokens or private titles. Keep the actual list and values off the repository and shared logs.
- Enable monitoring only with a reviewed private Maintain config block `lost_work_monitor` where `enabled` is true. This setting enables status only; it cannot send a banner. For a finding already surfaced manually, seed the exact local label in `manual_holds`: it stays suppressed until a qualified clean read. Only consume a report generated strictly after the owner saved the current allowlist. The device/inode check verifies the directory at consumption time; the report does not attest inode identity at observation time. A same-path replacement between those moments is not proven. Keep mappings constant during qualification; an unexpected changed mapping or corrupt episode store causes the check to hold. Back up the allowlist and ledger together and preserve the exact allowlist modification time on restore. An identical rewrite or restore with a different modification time changes the revision: even a later fresh report does not clear that hold. Preserve dedupe through a reviewed ledger migration; do not reset the state to clear it. Include this same-content/new-mtime case in commissioning tests.
- A local Linux operator may run `python3 scripts/hoghunter-lost-work.py --report <canonical-private-report-file> --state-dir <canonical-private-state-directory>` under the report owner. The result is aggregate-only. No production timer is supplied. Do not treat a successful fixture or binary-presence check as proof the report exists in production.
- Verify disabled and stale behavior, status and privacy, restart dedupe, and recovery from a verified clean read in disposable state before enabling the status monitor. Do not send a test alert to a real destination. Disabling the optional monitor stops it without modifying cleanup or deleting state. No change to the workbook path or signing/release gate is part of this feature.
