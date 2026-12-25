# The Older Cleaner Rules Keep Any Repository (HH-261, 2026-12-05)

Owner decision, Sat, Dec 5, 2026, in the Claude session: "Address all still open issues fully and do as you advise".  The advice it approved is HH-261's: the older cleaner rules stop accepting a "clean SwiftPM clone" inside a tree they delete, and any git repository or SwiftPM mirror inside the tree keeps it, decided without running git.  It is the rule PR 441 (HH-258) gave the nested caches in `/private/tmp`.

**Changed since (HH-302, 2026-12-25).**  xcode-artifacts' per-checkout delete now takes a checkout's test builds after a week unused, SwiftPM's untouched clones included: `2026-12-25-spent-test-builds.md`.  Every other rule here stands.

## What Changed

- `scripts/hoghunter-clean` has one rule for a repository inside a tree it might delete: `repository_finding`, and `repository_refusal` for a caller that needs only the reason.  It is HH-258's walk (`_nested_repository_refusal` before), with the same answers: a `.git` anywhere inside, a git directory anywhere inside (a `HEAD` of any type with `objects`, `refs` or a `commondir` file beside it), or anything in a SwiftPM `repositories/` store, at the top or under any `SourcePackages`, keeps the tree.  Names match in any case, and anything `find` matches as `.git` under its own case folding counts as one, whatever Python's lowercasing makes of the name.  No git command runs.  A walk that does not finish, or a folder in it that cannot be read, keeps the tree too.  `repository_hits` gives every hit the walk finds, in the same order, with where each one is; `repository_finding` is its first.
- These rules ask it before they delete a tree:
  - `xcode-scratch` for a direct child of `/private/tmp` or `~/.clutch/derived-data` (`_xcode_scratch_refusal`);
  - the integration build caches, `~/Code/<Repo>/build` (`_integration_cache_refusal`);
  - the app's test cache in `~/Library/Caches/HogHunterDerivedData`, in both rules that read it: xcode-scratch's sweep (`_test_cache_scratch_finding`, and `_test_cache_base_delete_refusal` before a whole base goes) and xcode-artifacts' per-checkout delete (`_hoghunter_lane_refusal`);
  - the HH-258 nested caches (`_nested_cache_refusal`), as before;
  - `stale-build-output`, which only reports (`stale_build_refusal`).
- Rules not listed here do not ask it, among them two that delete trees SwiftPM's clones and mirrors sit in, and this change leaves them as they were: `xcode-artifacts`' loop over Xcode's own `~/Library/Developer/Xcode/DerivedData`, and `dev-caches`' SwiftPM cache, `~/Library/Caches/org.swift.swiftpm`.  Those are caches Xcode and SwiftPM own and rebuild themselves, and the rules delete them as deleting Derived Data in Xcode and `swift package purge-cache` do.  Gating them would end most of the DerivedData reclaim, which the owner did not decide.
- `regenerable_clones_only` is gone, and with it `_DOT_BUILD_CLONE_RE`, `_CloneRefusal` and its reasons ("has local changes", "has commits no remote holds" and the rest).  A row now says "holds a git repository at <path>", "holds a mirror in <path>/" or "could not walk it for repositories".
- The brief named three callers of `regenerable_clones_only`.  HH-257 (#440, merged Dec 4, after HH-261 was filed) had moved the proof into `_clone_refusal` and called it from the test-cache sweep, the whole-base gate and xcode-artifacts' per-checkout delete as well.  Those changed too, or the test cache would still have deleted on the old proof.
- AGENTS.md, `docs/DEV-CLEANUP-PLAYBOOK.md`, the `xcode-scratch` rule in `config/reclaim-policy.json` and the Known Limits of `2026-12-03-lsof-wedge-and-nested-build-caches.md` say so.  The policy's nested-kind line, which still said each clone in `checkouts/` had to be clean and held by a remote, now says the stores hold nothing.  AGENTS.md no longer says `xcode-artifacts` sweeps each idle Hog Hunter checkout's test cache: every base a build has used holds SwiftPM clones of Sparkle and sentry-cocoa, so it keeps them all now.  The 2026-11-05 and 2026-11-23 records are left as the history they are.

## Why

SwiftPM makes each checkout with `git clone --shared --no-checkout` from its mirror in `repositories/<name>-<8 hex>` inside the same cache.  So origin is deleted with the clone, and "every ref is reachable from a remote-tracking ref" proves nothing.  Three adversarial reviews during HH-258 broke every narrower proof: a commit pushed to the in-cache mirror; `git gc` emptying the clone's own store; push URLs, insteadOf rules and legacy `.git/remotes` files; remote-tracking refs left behind after a remote changed; loopback spellings and transport helpers; commits only the reflog reaches; submodule stores left in `.git/modules`.  HH-261 and `2026-12-03-lsof-wedge-and-nested-build-caches.md` have the details.

## The Test Cache's Intermediates

HH-257 added a smaller delete to the test-cache sweep.  When the only thing keeping a DerivedData root was a clone directly in its `SourcePackages/checkouts` with commits no remote-tracking ref reaches, the root stayed a report row and its `Build/Intermediates.noindex` was offered alone.  A rebuild writes the intermediates again.

This change keeps that delete and does not widen it.  `repository_finding` keeps the root whenever it finds anything.  The intermediates may still go only when two gates pass, and both are asked again right before the delete:

- `_hits_allow_intermediates`, without git: the walk finished, and every repository it found lies inside the root's own `SourcePackages/checkouts` or `SourcePackages/repositories`, names matched exactly.  A repository anywhere else keeps the intermediates: inside `Build/Intermediates.noindex` itself, under `Build/Products`, or in a `SourcePackages` deeper in the root.
- `_clones_allow_intermediates`, the clone proof the older rules used: it passed, so the whole root went before, or it failed only on a direct checkout's history, so the intermediates went before.  A dirty clone, a hidden edit, an untracked or ignored file, a linked worktree at SwiftPM's path, or more clones than it reads keeps the intermediates.

Neither gate lets a tree with a repository in it go.  They only narrow this one delete.  A root with a clean clone a remote holds in full, or with a mirror and no checkout, was deleted whole before.  Now the root stays and its intermediates go.  The candidate's reason says the root is "kept for the SwiftPM repositories in its SourcePackages", which is true of a clone and of a mirror alone.

The first version of this change asked only the clone proof, which sees only `.git`.  Two reviews found that a git directory with no `.git` name (a `HEAD` with a `commondir` file, with only `objects` or only `refs`, or a `head` in lower case), inside the intermediates or elsewhere in the root, kept the root through `repository_finding` and still let the intermediates go, taking one inside them.  The intermediates' own walk refuses a `.git`, a keep marker and a bare repository with both `objects` and `refs`, but not those shapes.  The git-free gate closes it.  The clone proof stays because without it the intermediates would go beside a dirty clone, a delete wider than before, which AGENTS.md says needs an owner decision.

## What It Costs

On the owner's Mac on 2026-12-03, every SwiftPM checkout seen, Sparkle and sentry-cocoa, in `/private/tmp`, `~/Library/Caches/HogHunterDerivedData` and `~/.clutch/derived-data`, already failed the old proof.  Release tags no fetched branch reaches made `rev-list HEAD --all --not --remotes` print 362 and 220 commits.  So those trees were already kept, and no reclaim seen in those three places on 2026-12-03 is lost.  For a test-cache root whose only repositories are such checkouts and their mirrors in its own `SourcePackages`, both intermediates gates give the answer the engine on `main` gives since HH-257 (merged on Dec 4, after that measurement), so its intermediates still go.

Not measured for this record: the integration build caches in `~/Code/*/build`, and how many trees anywhere hold only a mirror.  A DerivedData root that the older rules deleted before is now a report row (in the test cache its intermediates can still go).  An integration build cache is not: `xcode-artifacts` gives a kept one no row.  The ask-first inventory lists `~/Code/<Repo>/build` once nothing in it changed for 7 days, with `stale-build-output`'s checks as its reason: "changed in the last 14 days" until 14 idle days, and the repository after that, when git ignores the folder.  Read in a fake home on the server: no row at 2 idle days, "changed in the last 14 days" at 8, "holds a git repository at SourcePackages/checkouts/dep/.git" at 30.

## Verification

Run on the server from the lane, Python 3.14:

- `scripts/test-hoghunter-clean.py`: 354 of 354 pass.
- `scripts/test-vacuum-lanes.py`: 221 pass.  `scripts/test-bounded-process.py`: 12 pass.
- `scripts/test-robotic-vacuum.py`: 570 run, 1 skipped (macOS only), and the rest pass.  With the session's temp folder under `/mnt/fleet-extra`, `test_symlinked_fleet_extra_mount_is_measured_by_its_resolved_path` in `scripts/server-maintenance/test_maintain.py` fails, because the test's own temp path then contains `fleet-extra`.  That file is unchanged here, and with `TMPDIR=/tmp` it passes.

New tests: for each older rule, one with a clean SwiftPM clone of its upstream in `checkouts/` and one with a bare mirror alone in `repositories/<name>-<8 hex>`, plus two for the test cache's gates:

- `test_hh261_integration_cache_keeps_a_clean_swiftpm_clone` and `..._keeps_a_swiftpm_mirror`
- `test_hh261_direct_child_xcode_scratch_keeps_a_clean_swiftpm_clone` and `..._keeps_a_swiftpm_mirror`
- `test_hh261_test_cache_keeps_a_clean_swiftpm_clone_and_takes_only_intermediates` and `..._keeps_a_swiftpm_mirror_and_takes_only_intermediates` (both rules that read the test cache, and the intermediates still go, with the new reason)
- `test_hh261_stale_build_output_keeps_a_clean_swiftpm_clone` and `..._keeps_a_swiftpm_mirror`
- `test_hh261_test_cache_base_keeps_a_clean_swiftpm_clone_beside_the_root` (the whole-base gate)
- `test_hh261_a_test_cache_walk_that_cannot_finish_takes_no_intermediates`

The lane engine passes all ten, and the engine from `origin/main` (`85fd543`) fails all ten.  The last one fails there only because its mock fails the new walk, which `main` never runs.  Each mutant below is a copy of the lane engine with one change, run against the ten (run again on the final engine).  The lane's own file was never edited for them:

| Mutant | Fails |
|---|---|
| The engine from `origin/main` | all ten |
| No repository gate in `_integration_cache_refusal` | both integration cache tests |
| No repository gate in `_xcode_scratch_refusal` | both direct-child tests |
| No repository gate in `_test_cache_scratch_finding` | both test-cache tests and the walk test |
| No repository gate in `_hoghunter_lane_refusal` | both test-cache tests (xcode-artifacts took the base) |
| No repository gate in `_test_cache_base_delete_refusal` | the whole-base test |
| No repository gate in `stale_build_refusal` | both stale-build tests |
| `_clones_allow_intermediates` true only on a history failure, as `main` flagged it | both test-cache tests (no intermediates beside a clean clone or a mirror) |
| The repository walk finds only `.git` | the four mirror tests (and the walk test, whose mock no longer matches) |

The older tests that expected a clean clone to pass now expect the tree kept with the exact reason, and F3 and F4 became one test that every clone state, the clean one included, keeps the tree with no git command run on the clone.  The F11 clock test became two: a repository walk that runs out of time keeps the tree, and the intermediates' clone check stops when the clock runs out.

The review of the first version added these, for the intermediates' gates:

- `test_hh261_repository_hits_names_every_repository_in_order`: every hit, in order, with where it is, and a folder that cannot be read ends the list.
- `test_hh261_intermediates_stay_beside_a_repository_outside_swiftpm_stores`: a `HEAD` with `commondir`, with only `objects`, with only `refs`, and a lower-case `head`, inside the intermediates and under `Build/Products/Debug`, with a clean clone beside them and without one.  Each scene checks first that its control offers the intermediates.
- `test_hh261_intermediates_stay_beside_swiftpm_stores_deeper_in_the_root`: a clone or a mirror store in a `SourcePackages` under `Build/Products`.  The mirror store sorts after the clone, so a gate that read only the first hit fails here.
- `test_hh261_intermediates_stay_when_a_later_folder_cannot_be_read`: the first hit is in SwiftPM's checkouts and a mirror later in the walk cannot be read.
- `test_hh261_the_git_free_gate_reads_where_each_hit_is`: the gate's table of places, by exact name.
- `test_hh261_the_intermediates_recheck_finds_a_repository_written_after_the_scan`.
- `test_hh261_intermediates_stay_beside_a_clone_the_old_proof_refuses`: a local edit, skip-worktree, assume-unchanged, an untracked file hidden by `status.showUntrackedFiles=no`, an ignored file, and more clones than the limit, each beside a control.
- `test_hh261_the_old_clone_proof_reads_history_and_the_git_entry_itself`: a stash, a local branch, a local tag and an unpushed commit in a clone deeper than the root's own `SourcePackages/checkouts`, a direct checkout's history allowed as on `main`, and a `.git` file at SwiftPM's path whose git directory elsewhere is clean.  End to end, the git-free gate or the content walk refuses these first, so this test asks `_clones_allow_intermediates` directly.

Each of these mutants, one change to the lane engine, fails at least one of them:

| Mutant | Fails |
|---|---|
| No skip-worktree or assume-unchanged check | the old-proof scenes (skip-worktree) |
| `git status --porcelain` without `--ignored --untracked-files=all` | the old-proof scenes (the hidden untracked file) |
| `rev-list` from HEAD only, without `--all` | the history test (stash) |
| A history failure allowed at any depth | the history test (stash) |
| No limit on the number of clones | the old-proof scenes (two clones at a limit of one) |
| No check that `.git` is a folder | the history test (the `.git` file) |
| No git-free gate | four of the new tests and the walk test above |
| The git-free gate reads only the first hit | the deeper-store and unreadable-folder tests |
| SwiftPM's stores counted at any depth | the deeper-store and gate-table tests |
| The gate ignores an incomplete walk | the unreadable-folder and gate-table tests |
| `Build/Intermediates.noindex` and `Build/Products` counted as stores | four of the new tests |
| The walk stops at the first `.git` | three of the new tests |
| A folder that cannot be read skipped | the ordering and unreadable-folder tests |
| Store names matched in any case | the gate-table test |
| The old reason text | both test-cache tests and the recheck test |

A scene-by-scene comparison with the engine from `origin/main` found no scene where the lane offers the intermediates and `main` deleted neither them nor the root or base.  It read 17 test-cache scenes: a clone directly in the root's checkouts that is clean, unpushed, stashed, without a remote, edited, with a skip-worktree edit, with an untracked file hidden by config or with an ignored file; a mirror alone; each of the four git-directory shapes beside a clean clone, inside the intermediates or under `Build/Products`, and a `HEAD` with `commondir` alone; and a clean or unpushed clone and a mirror store deeper in the root.

On the owner's Mac on Dec 5, in a throwaway copy with HOME pointed at a throwaway folder, `test-hoghunter-clean.py` passed 356 of 356 at `95debebe` under both Homebrew Python 3.15 and the system Python 3.9, so the walks ran against BSD find on APFS.  The other suites failed under 3.9 only where unchanged `main` fails (`test-bounded-process.py` needs Python 3.13, and two server-maintenance tests need 3.10), and two real-process timing tests that failed once in a full run at reduced priority passed 3 of 3 alone; both are HH-269.

## Review on PR 449

Kody's review of the first head raised four findings.  Three are fixed, and each has a test that fails on that head:

- **`repository_finding` hid a later unreadable folder.**  It returned the first hit, so a checkout holding SwiftPM's clone and a folder the walk could not read came back as a finished walk, and `xcode-artifacts` gave it no row, against the last Known Limit below.  It now returns the walk's incomplete finding when there is one; `repository_hits` yields that finding last.  Tests: `test_hh261_repository_hits_names_every_repository_in_order` and `test_hh261_xcode_artifacts_reports_a_checkout_whose_walk_ends_unread_after_a_clone`.
- **The test cache's check walked the root twice.**  `_clones_allow_intermediates` ran its own `find -iname .git -prune` after `repository_hits` had run the same one, and the recheck before a delete repeats the check.  It now takes the `.git` paths the repository walk found (`gits`, the hits of kind "git"), and walks on its own only when called without them, as its direct tests do.  The two lists were not the same for every name until the pre-merge review's fix below.  Test: `test_hh261_the_test_cache_finding_walks_the_root_once`, which counts the walks and holds the answer to the proof's own walk, a dirty clone included.
- **The row could name the wrong repository.**  `_test_cache_scratch_finding` named the first hit, often the SwiftPM clone every built root has, while a later hit was what kept the intermediates.  It now names the first hit that keeps them (`_hit_keeps_intermediates`: outside the root's own stores, or a walk that did not finish), and the first hit when none does.  Kody's suggested code read only where a hit is, which would still name the clone when the walk stopped at an unreadable folder inside `SourcePackages/repositories`; the shared helper covers that case too.  Tests: the deeper-store and unreadable-folder tests now pin the reason.
- **A base kept for a repository found by a finished walk gets no `xcode-artifacts` row.**  Declined, with the limit written below.  On `main` a base kept for a dirty clone got no row either.  `xcode-scratch` reads the same bases, lists each kept one as an ask-first row naming what kept it and takes its intermediates, so a second row would list the same folder twice.

## Pre-Merge Review

An adversarial review of the Kody round, with a skeptic checking each finding, confirmed one defect in this PR and reproduced it end to end on Linux.

- **A name `find` matched as `.git` could drop out of the walk.**  In a UTF-8 locale GNU find's `-iname .git` also matches ".gİt" (U+0130, capital I with dot above) and prunes it, so nothing inside is listed.  `repository_hits` read each match with Python's `lower()`, which makes that name ".gi̇t", took it for a `HEAD`, found nothing beside it and dropped it.  A git repository split into a git dir and a common dir inside `Build/Intermediates.noindex` was then invisible to the walk.  Before the Kody round the clone proof's own walk listed the name and refused it, which kept the intermediates.  Once the proof took the walk's list, the intermediates delete removed the repository with a commit found nowhere else.  Python's C locale coercion gives `find` a UTF-8 locale even in launchd's bare environment.  The walk's gap was there from the first head: with no SwiftPM clone beside it, that whole base was already offered as a delete.  On the owner's Mac the same probe, run under Homebrew Python 3.15 with BSD find, reproduced it: under `LC_ALL=en_US.UTF-8` BSD find folds the name too, and the reviewed head deleted the intermediates and the repository; under `LC_ALL=C` it does not fold, and the walk found the git dir inside.
- **Fix.**  `repository_hits` reads `find`'s matches by elimination: anything that is not `HEAD` or a `repositories` folder is a `.git`, so every name `find` matched and pruned is a repository whatever Python's lowercasing says.  Each hit carries its kind (`git`, `gitdir`, `mirror`), and the clone proof gets the hits of kind `git`, so it sees every name `find` matched.  The review's probe, run again against the fixed engine, keeps the intermediates and the repository under a UTF-8 locale, a bare environment and `LC_ALL=C` on the server, and under `en_US.UTF-8` and `LC_ALL=C` on the Mac; against the reviewed head it deletes both in either UTF-8 locale.  Test: `test_hh261_a_name_find_matches_as_git_is_a_repository_whatever_python_reads`, which plays `find`'s UTF-8 folding on any host and then asks this host's own `find`.

The same review found no defect in the incomplete-hit preference or the reason choice: neither changes a delete decision.

## Known Limits

- Any repository keeps the tree, a clone that really holds nothing unique included.  A DerivedData root or `.build` with SwiftPM dependencies is a report row from now on, and a person decides.  An integration build cache with them is no row of `xcode-artifacts` at all; the ask-first inventory lists it after 7 idle days, and names the repository only after 14.
- `xcode-artifacts`' loop over `~/Library/Developer/Xcode/DerivedData` and `dev-caches`' `~/Library/Caches/org.swift.swiftpm` do not ask for repositories, so a SwiftPM clone or mirror in either still goes with it.  They delete caches Xcode and SwiftPM own and rebuild, as deleting Derived Data in Xcode and `swift package purge-cache` do.  Gating them would end most of the DerivedData reclaim, and the owner has not decided that.
- The intermediates delete in the test cache still runs git on the clones (`_clones_allow_intermediates`), and that proof keeps the holes the reviews found.  It can delete only `Build/Intermediates.noindex`, only when the git-free gate found every repository in the root's own SwiftPM stores, and only where the rules before deleted at least as much.  Beside that gate its history check never decides on its own, since a clone anywhere but the root's own `SourcePackages/checkouts` already keeps the intermediates.
- `stale-build-output` only reports, so for it the change is what a row says.
- xcode-artifacts reports a test-cache checkout as a row when its repository walk could not finish.  That now includes a folder inside it that could not be read, not only a find that exited non-zero.
- A test-cache checkout base kept for a repository, by a walk that finished, gets no `xcode-artifacts` row, as a base kept for a dirty clone got none on `main`.  At 60 GB free or less, `xcode-scratch` reads the same bases, lists each kept one as an ask-first row naming what kept it, and takes its intermediates.  Above that line a cleaning run does not scan for `xcode-scratch`, so such a base is neither deleted nor listed in that run.  The early warning (`top_report_only`) exists only under 40 GB free, where `xcode-scratch` always scans.
