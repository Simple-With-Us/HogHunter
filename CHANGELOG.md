# Changelog

## Unreleased

Hog Hunter never deletes an iOS simulator (HH-304):

- CleanMyMac no longer runs, from the Maintenance schedule or from `hoghunter-clean --cleanmymac`, because an iOS simulator was deleted while it ran.  Its switch is gone from Settings, and so is the one for Remove Unavailable Simulator Runtimes, which never did anything.
- Older and duplicate simulator runtimes are listed for you to remove in Xcode.  An iOS 27 runtime is listed as old only with `--clean-ios27`, because it is the one in use.  Nothing in the cleaner deletes a simulator device, runtime or runtime image, however low the disk is.

The iPhone Overview shows the server, not only a one-line strip:

- When the phone may see the server and its reading has numbers, the Overview tab now has a Server section with CPU, memory and disk bars and the server's three busiest processes, beside the Mac's.  It is read-only; the Server tab keeps every control.  A stale reading says so.  A failed, not-yet-read or not-set-up server keeps the one-line strip.

The iPhone widget shows the server, not only the Mac:

- The snapshot already carried the server's last reading, but the small, medium and large widgets drew only the Mac half.  Each size now has a server block (CPU and RAM) beside the Mac's.  A stale, failed or not-yet-read server says so instead of showing old numbers, and a Mac with no server set up shows nothing extra.  The small widget gets one line, 'CPU x · RAM y'.

In Settings, each Advanced switch sits next to its own label (HH-220):

- The Read Settings switch in a service-token row now appears right after its label instead of at the far right of the row beside the Write Settings label, and the Write Settings switch sits by its own label too. Same toggles, same saved settings, no behavior change.

The iPhone can refresh the server and act on Flagged Issues (HH-218):

- The Server tab has a Refresh Server Reading button, and pull to refresh does the same: the Mac reads the server now instead of at its next minute.  The new route, `POST /v1/server/refresh`, is read only, so it sits behind Allow iPhone to See Server Status, takes a phone's own token on the local network or Tailscale, and allows one refresh per 15 seconds.
- Flagged Issues show the Mac's Clean, Quit and Retry buttons when the matching opt-in is on.  Clean opens the Disk Cleaner screen, Quit goes through the usual quit confirmation by row id, and Retry is the server refresh.  No new route changes anything.  Full context in `docs/rollouts/2026-11-05-iphone-server-refresh-and-issue-actions.md`.

The iPhone gets the Mac's navigation structure (HH-212):

- A new **Overview** tab, now the first screen, matches the Mac: the CPU and memory meters, the six busiest rows (a total CPU-then-memory ranking in shared code, covered by `CompanionOverviewRankingTests`) with a jump into Activity, and the server's strip with a jump into the Server tab.  Storage splits into the Mac's three panes (Apps, Cleaner, Drives), and Maintain is its own tab instead of a section inside Storage.  With six tabs the top picker carries the Mac's own icons, names kept as accessibility labels.  No snapshot field, route or opt-in changes; every pane shows the same data as before.

The iPhone closes the small gaps with the Mac (HH-215, batch 3):

- The Storage tab shows what a Standard clean could free and the space by kind of data.  The Maintain screen lists the custom scripts by name and state, turns the built-in steps on or off, and sets the disk threshold, worktree retention and PM2 log cap.  The Disk Cleaner screen sets the temp file minimum untouched hours.  Settings can open Hog Hunter at login.
- Two new routes, `POST /v1/maintain/settings` and `POST /v1/clean/settings`, sit behind the existing Run Maintenance and Run Disk Cleaner opt-ins.  Custom scripts cannot be turned on from the phone, turning on server maintenance needs its own confirmation, and every value is checked against the same ranges the Mac's controls use.  Full context in `docs/rollouts/2026-11-04-phone-parity-batch-3.md`.

The iPhone can act on the server, over Tailscale only (HH-215, stage 2):

- New routes let a paired phone quit, tame or sample server processes, stop or restart Coolify workloads, and scan or run server maintenance.  Each is behind a new opt-in, Allow iPhone to Control the Server, which also needs Allow iPhone to See Server Status.
- These routes refuse the local network, because the link is not encrypted, and the phone says to connect over the Tailscale address.  The phone sends an opaque row id and the Mac builds everything else from its own current reading, so a stale reading or a protected row does nothing.  Full context in `docs/rollouts/2026-11-04-iphone-server-status.md`.

The iPhone can see the server (HH-215, stage 1, read-only):

- A new Server tab shows the Mac and the server side by side, then the server's CPU, memory, swap, paging, disks, databases and directories with daily change, container storage, tools, top processes and Coolify workloads.  The phone tells no server set up, no reading yet, a stale reading and a failed read apart, and draws a missing number as a dash, never 0.
- Flagged Issues and All Systems Calm are on the phone, on the Activity and Server tabs.  All Systems Calm appears only when the server was looked at and its reading is current, or when there is no server.
- This is a new opt-in, Allow iPhone to See Server Status, off by default and set in Mac Settings > iPhone only.  The readings name server internals, so they go only to a phone's own token on the local network or Tailscale, and never to the shared pairing code.  Full context in `docs/rollouts/2026-11-04-iphone-server-status.md`.

Codex markers wait for the idle gate (issue 111 follow-up):

- The temp-scratch rule left the `.com.openai.codex.*` markers ungated while the scratch around them waited 3 hours, so it could delete a marker a running Codex still uses.  A marker is now a candidate only when nobody holds it and it was last touched over 3 hours ago, and the loop stops at the rule deadline like the loops above it.

The housekeeper owner record is one protocol across all four implementations (shared with AFC-554):

- The lock at `~/.claude-disk-janitor/.housekeeper.lock` is shared by four programs: Hog Hunter's Python vacuum, Hog Hunter's Swift lock, and AFC's `mac-auto-cleanup.sh` and `mac-resource-watch.py`.  All four write an owner file beside the lock directory and read it back to answer one question: is the holder still there?
- AFC PR #980 made AFC's two readers enforce one strict schema, and the record must carry the start time of the holder's process so that a pid the kernel has since handed to somebody else cannot pass for a live holder.  Hog Hunter's two writers still published the old shape, so a Hog Hunter holder's record was refused outright and AFC's readers fell back to the 120-minute age rule.  The cost was liveness only: no live holder was ever displaced.
- Both Hog Hunter sides now publish the same five keys as AFC: `pid`, `host`, `acquired_at`, `lock` and `start`.  The key set is exact, every value is checked for its type and its bounds, and a boolean pid is refused because `isinstance(True, int)` is true in Python and JSON `true` bridges to `NSNumber` in Swift.
- The start token is opaque and comes from one command in one locale: `LC_ALL=C ps -o lstart= -p <pid>`, run with PATH and LC_ALL alone.  The minimal environment is load-bearing: `ps` renders the start time in the caller's zone, so a TZ in the environment renders the same process with a different token, and a reader that passed its whole environment along would read a live holder as gone.
- The owner file must be strictly newer than the lock directory beside it, and a file that cannot be read as an owner record is left alone rather than deleted, because a holder that cannot read it cannot know whose it is.
- The Swift side reads the host with `gethostname` rather than `ProcessInfo.processInfo.hostName`, so it is byte-identical with the Python side's `socket.gethostname()` by construction.  Full context in `docs/rollouts/2026-10-28-housekeeper-owner-record-protocol.md`.

One failed PR lookup no longer throws away the whole doctor report (HH-168):

- The doctor's overall lookup status says whether every repository answered.  One that did not (here: a retired repository) made the Vacuum refuse the entire report, so no lane anywhere could be retired, including the ones in repositories that answered fine.  The overall status is a fact about the report now, not a gate; a candidate whose own repository failed is still refused, and the report's status travels with the plan so it is visible there.

The Vacuum can now retire a lane that sits behind a symlinked parent (HH-166):

- A lane behind a symlinked parent was refused outright, so on this Mac — where the fleet keeps its lanes on an external disk behind such a link — not one lane could be retired.  The path itself must still be a plain directory, and the lane must still belong to the repository the doctor recorded; where it lives on disk no longer decides.
- A process sitting in such a lane went unseen, because the working-directory check compared the path as spelled with the physical paths the system reports.
- The never-touch rule and the folder containment check are now read on the resolved path, so a symlinked parent cannot redirect a lane into a folder that is never touched, and a dependency folder behind such a link can still be cleared.
- A report that does not name the lane's repository leaves an ordinary lane retirable and refuses only a lane whose identity cannot be confirmed, so an older report cannot make retirement a no-op for everything.
- Clearing regenerable folders deletes inside a lane, so it now makes the same repository check that retirement makes: a lane that has moved to another repository is left alone by either.

None of these removes anything by itself: the Vacuum still decides what is eligible, and it keeps a day of grace on a fresh update rollback.

Mac self-update stopped moving (HH-172):

- The release for build 158 died at the stapling step with `NSURLErrorDomain -1005` against Apple's CloudKit ticket-delivery endpoint, even though both notarizations were already Accepted, and the run behind it was cancelled too.  The published feed sat at 1.0.154 while main carried on, so an installed copy that could self-update had nothing new to take.  `scripts/mac-release-build.sh` now staples through a retry (five attempts, 30 seconds apart) for the app and the disk image, the same helper ContactLogo uses for the same flake.
- A local `scripts/install.sh` build that is not cut from `main` keeps Sparkle off on purpose, so a lane build never gets replaced by the production release under the developer.  The owner's copy has to be a signed `main` build for it to update itself.

Server status on the main window (HH-163):

- The remote server's readings moved out of the Maintain tab and onto the main window.  A strip under the meters shows the host with its CPU, RAM and disk, each coloured by its own severity, and a new top-level **Server** tab holds the full card (CPU, RAM, swap, disks, the app databases, the largest folders).  The strip appears when a host is configured, and it is a button: one click opens the Server tab.
- The Maintain tab gets its content back.  The card that sat at the top of it took over the tab and pushed the maintenance steps and the run history out of sight, and the readings themselves were below the fold, so the server status was hard to find.  The Maintain tab now carries no server figures at all: the server is a peer machine, so its readings live in their own top-level tab.
- The panel is a little bigger: 620 by 680 became 680 by 720, which gives the strip its own line and the four tab segments room for their labels.
- The server readings are fetched while a host is configured, not only while the Maintain tab was on screen.  The store owns its polling, so no view has to hand out a share and a panel that is hidden without being torn down cannot leave a counter stuck.

Mac panel swaps figures with the sort (HH-144):

- Sorting the main window by Memory puts the RAM amount on top in the large style, with %CPU small beneath it; sorting by CPU keeps %CPU large with its severity color.  The Mac rows did not do this before: `HogRowView` always led with %CPU, and the HH-143 notes wrongly said the Mac already swapped.  The swap itself reached `main` with the panel overhaul (#158), which carries the same row change this issue called for; HH-144 corrects the HH-143 notes and records the check.

Owner batch (HH-143, full context in `docs/rollouts/2026-10-14-hh-143-owner-batch.md`):

- CleanMyMac CLI is an opt-in extra in regular maintenance.  `hoghunter-clean --cleanmymac` runs its non-interactive sweeps (`clean junk --force`, `optimize purgeable`) after the engine's own work, only when the CLI is installed, and a missing CLI never fails the run.  The Robotic Vacuum gains a `cleanmymac_cli` step (full runs, off by default) with a matching toggle in the Maintain tab's Cleaning Steps list.  The CLI is closed-source MacPaw software: invoked when present, never vendored.
- The iPhone process list now swaps its figures with the sort order: sorting by Memory puts the RAM amount on top in the large style instead of always leading with %CPU.  (The Mac panel did not swap yet; that shipped as HH-144.)
- The panel's Settings gear is larger (17 pt in a 28 px frame).
- Default refresh is 5 seconds everywhere it was not already: the Infisical project-switch reset, the INFISICAL.md inventory, and the phone's sample fixture.  A stored interval is never rewritten.
- iPhone pairing names the failure instead of always saying the Mac did not answer: refused connection, unreachable address, unresolvable name, and timeout each get their own sentence with the fix.  The snapshot window grows to 10 seconds for slow Tailscale relays, and Connect by Address says which tunnels pair (Tailscale, VPN, or anything landing on the Mac itself) and which do not (raw router forwards, HTTPS tunnels before app TLS).

Temp Files scan category (the October 6 cleaner review's missing /tmp coverage):

- A new "Temp Files" category scans `/tmp` for stale temporary files untouched for 24+ hours — the gap PureMac's ~8.6 GB finding exposed.  It is selectable as a scan option in both Standard and Extreme tiers, and ships unselected so every deletion needs explicit per-item review.
- The scan lists an entry only when it is provably dead: regular files/directories only (never symlinks, sockets, or devices), and it skips registered git worktrees (`git worktree list`, plus a `.git` check at the entry and nested checkouts one or more levels down), active conversion-batch staging (`vc-*` pipeline prefixes and batch marker files like `export_state.json`), and fleet-locked entries (adjacent `.lock` sentinels, `fleet.lock`).
- A directory's own mtime is not enough: nested file activity counts toward the 24-hour cutoff, so a cold directory still holding live writes is not listed.
- The unattended regimen maps Temp Files to its own `tmp-files` rule (schedulable, off by default) so toggling Trash's `temp-scratch` rule cannot include or exclude them.
- Worktree discovery caches `git worktree list` for five minutes, and drains the git pipe before waiting so a large listing cannot deadlock the scan thread.
- Deletion follows the existing safety path: APFS snapshot first, Trash-first removal, and the safety guard restricts deletes to paths strictly inside the resolved temp root.  Shipped with fixture tests covering each exclusion class.

Sentry Cocoa 9 (PR #136):

- sentry-cocoa is pinned to the 9.30.1 git revision.  The 9.x Swift 6.2 package manifest depends on KSCrash by commit, which SPM treats as unstable, so every version pin (`from`, `minorVersion`, `exactVersion`) fails to resolve on the macOS CI runner.

Sentry for the Mac menubar app and the iPhone companion (project `hoghunter`):

- sentry-cocoa is linked on both app targets.  `SentryTelemetry` starts from Info.plist `SentryDSN` (`$(SENTRY_DSN)`), with `sendDefaultPii = false`, tracing 0.2, continuous profiling 0.1, app-hang tracking, and 5xx capture.  Session Replay stays off.  An empty DSN is a no-op.
- The TestFlight archive uploads dSYMs when `SENTRY_AUTH_TOKEN` is set.  CI failures report to fleet-infra via `sentry-ci-report.yml`.
- Privacy manifests declare crash, performance, and other diagnostic data.  App Store answers live in `ios/AppStore/privacy-answers.md`.

Infisical reads the prod environment only (owner ruling 2026-10-10):

- The Mac app reads the `prod` environment of the Infisical project, where it read `dev` before.  The dev and staging environments are retired, and all 17 settings keys now live in `prod` with the same values.  The environment is a constant in `InfisicalSettings`, and a test pins it.
- The Cursor cloud start script and `.cursor/infisical.env` default to `prod` and refuse any other `INFISICAL_ENV`.
- An installed copy of the app keeps reading `dev` until a build with this change is installed.

Robotic Vacuum recent runs, cleaning runs only (board `f13bbbe7`, issue 115):

- The Recent Runs list on the Mac and on the phone shows cleaning runs only: janitor, full, manual and pressure, the newest 20.  The five minute disk and memory check is no longer in it, because 20 of them covered about 100 minutes and pushed every cleaning run off the list within hours.  One line above the list sums the checks up, for example "Last check 5:40pm · 23 checks today".
- A watch tick that found the disk or memory in trouble and cleaned is a cleaning run.  It is listed as Pressure, with its own result.
- A run where one step failed and the others still did their work shows a Partial mark, apart from Failed.  The mark follows the run's recorded outcome, since a partial run exits 0.  The Mac's list had no mark of any kind before.
- The engine now keeps 500 runs of history (it kept 200, about 14 hours) so the count can say "today".  Where the history does not reach back to midnight the line says "since" and a time instead.
- The snapshot's `vacuum` gains `watch`, and each run in `recentRuns` gains `outcome`.  Both are optional on the wire, carry no step text, and decode with defaults.  An older Mac keeps working with the new phone, which leaves its watch ticks out of the list itself.

iPhone companion, Robotic Vacuum recent runs (board `5acbcff4`, issue 110):

- The Robotic Vacuum screen on the phone has a Recent Runs list like the Mac's: what kind of run it was, what it freed, when it ended, how long it took, and a Failed mark when it exited with an error.  Watch ticks are listed, as on the Mac.  It shows up to 20 runs, newest first.
- The phone's last run (bytes freed, when it ended, what each step did) is now the newest run that is not a watch tick, and the screen says which kind it was.  Before, it was the very last run, which is almost always the five minute watch tick, so the step list showed only the disk and memory check.
- The Mac's Cleaning steps list had the same flaw, because `build_status` took every step result from the last history record only.  Each step now shows its most recent result from any run.  It takes effect when the Vacuum next publishes its status.
- The snapshot's `vacuum` gains `recentRuns` and `lastRunTrigger`.  A run in the list carries no step text, so the list is not behind Allow iPhone to Run Robotic Vacuum.  An older Mac sends neither field and the phone says that Mac does not share its recent runs; an older phone ignores both.

Robotic Vacuum full runs (board `4ea933f0`, issue 111):

- A reclaim sweep no longer runs for hours.  `hoghunter-clean` cuts its work into slots by weight, so 1,710 tiny files are 3 chunks instead of 570 chunks with a sleep after each, and it takes `--budget-sec` so the Vacuum gets a finished report instead of a kill at 900 seconds.  What it did not reach is found again by the next run.
- The Spotlight journals step reports "needs Full Disk Access" as a skip, and no longer restarts the Spotlight services before it fails.
- A run where one step failed and another did its work is `partial` (exit 0) instead of `failed`.  The failed step stays marked on the run, and the run-failed banner still names it.
- Reclaim, Grok sessions, Antigravity brain, test databases, PM2 logs and the Spotlight step now count the bytes they remove, so "bytes freed" is no longer 0 after a good run.
- The cleaner reads a pgrep or lsof that fails as "busy", not as "nothing running".

iPhone companion, phone parity batch 2, review follow-ups (issue 108):

- A phone clean that stops before it removes anything (the safety snapshot failed, the connection dropped) no longer spends the scan the person chose from, so they can retry without scanning again.  One that removes something still does.
- Two cleanup history rows can no longer share an id in the phone's list.
- A MagicDNS or `.local` name with a trailing dot is trusted as a local endpoint, and a leading dot is no longer trimmed away.
- The Mac-side defect that the phone leaves off its menu on purpose is now on the board: `DiskCleaner` thins every APFS local snapshot whichever row is ticked, before the safety snapshot (board `f6506a29`, issue 107).

iPhone companion, phone parity batch 2, PR B (board `32919186`, issue 101), disk cleaner:

- The phone can scan the Mac for the Standard or the Extreme tier, see the categories and items the Mac found (largest first, at most 100 per category, with the true counts and sizes), tick what to clean starting from the Mac's own default selection, confirm with the same words the Mac uses, and clean.  Behind Allow iPhone to Run Disk Cleaner, as before.
- The phone never names a path.  The Mac keeps the scan under an id and the report gives short references into it; a stale or unknown scan, a tier that does not match, an unknown reference, or Extreme without the acknowledgement cleans nothing.  The Mac re-applies the current exclusions and its own safety checks before it deletes, and a scan is good for one clean for 30 minutes.
- Extreme shows the notice the Mac shows (one shared string now) and needs it ticked on the phone; the Mac refuses an Extreme scan or clean that does not say so.
- A clean the phone starts is now written to the cleanup history, which it was not before, and the history rows say when a clean came from the iPhone.  The phone shows the last ten.  Appends from the Mac's cleaner and the phone's can no longer interleave.
- A bare `POST /v1/clean` from an older phone still runs the Standard clean with the Mac's default selection, and it ignores any body.  Choosing items has its own route, `POST /v1/clean/run`, so a Mac that predates it answers 404 and the phone says so, instead of running its default clean in place of the one the person confirmed.
- Thinning APFS local snapshots stays on the Mac: it thins every local snapshot whichever row is ticked and does so before the safety snapshot, so the phone's confirmation would not be true.  The phone neither lists nor accepts them.
- A scan that never finishes no longer shuts the cleaner for good (a new scan may replace it after 15 minutes), and turning the cleaner opt-in off drops the held scan.
- New routes `POST /v1/clean/scan`, `GET /v1/clean/report` and `POST /v1/clean/run`.  An owner who already allows the cleaner now also allows Extreme, item selection and reading the scan; nothing asks again.

iPhone companion, phone parity batch 2, PR A (board `32919186`, issue 99):

- CPU scale picker on the phone: Per Core or Per Machine, with the same explanation Settings shows on the Mac.  It uses the existing view route, so it needs Allow iPhone to Change Exclusions & View.
- The Network tab shows the Mac's download and upload speed now and its 24-hour peak, worded by the Mac so both screens agree.  The CPU card has the sparkline the menu bar draws, fed by the last 30 machine CPU readings.
- New Mac Settings screen on the phone: refresh interval, alerts on or off, CPU threshold, sustained minutes, the webhook, and Send Test Webhook.  It needs Allow iPhone to Change Exclusions & View.  The Mac checks every value and applies none of a request with a bad one.  The webhook address is write-only from the phone (the Mac never sends it back, only the last two labels of its host), must be `https`, travels in the request body, and is sent only over the local network or Tailscale.  A test message goes to the webhook the Mac holds, not more than once every 15 seconds.  Changes go through the same properties the Settings window uses, including the Infisical write-through.
- Sample for 3 Seconds from a row's long-press menu, behind Allow iPhone to Quit or Tame Apps & Processes.  The Mac re-checks the process against the live process table first, writes the report to `~/Library/Logs/HogHunter/` without opening a window, and the phone gets the file name, its size and the busiest call sites.
- Fixed a crash: a request line ending in a bare `?` (for example `POST /v1/view?`) from a paired phone ended the Mac app.  The query parsers no longer index a piece that is not there.
- The server now reads a request body by `Content-Length` (16 KB at most, 413 beyond) and gives a client 15 seconds to send a whole request.  Before, a body that arrived in a later TCP segment than its headers was dropped.
- An owner who already allows Quit or Tame now also allows Sample, and an owner who already allows Change Exclusions & View now also allows the settings above.  Nothing asks again; the descriptions in Settings > iPhone say what each covers.

iPhone companion, phone parity batch 2, PR C (board `32919186`, issue 102):

- Robotic Vacuum on the phone.  The Storage tab has a Robotic Vacuum row that opens a screen with the vacuum's health, its last and next full clean, whether its background job is loaded, a running indicator, the bytes the last run freed, and a read-only list of what each step did.  Run Now starts a full run on the Mac after a confirmation that says plainly what a run can do: retire old merged git worktrees, trim caches and build folders, and run maintenance on remote servers.
- New setting, Allow iPhone to Run Robotic Vacuum, off by default, in Settings > iPhone > Remote Control.  It is deliberately not in the pairing alert; the owner grants it in Settings, on purpose.  An owner who wants Run Now on the phone turns it on once.  Until then the button is greyed out with the reason, and the phone gets no step detail.
- New route `POST /v1/vacuum/run`, a phone's own token from the local network or Tailscale only.  Only `kind=full` is accepted (absent means full, anything else is 400).  The Mac answers at once with `started`, or 409 `busy` while a run is going, and the run carries on there; the phone watches the snapshot.
- The snapshot carries `vacuum` (health, schedule, last run, running) and `remoteVacuumAllowed`.  Per-step results, whose reasons can name lane folders and servers, travel only while the opt-in is on, because the snapshot is readable with the shared pairing code.  An older Mac sends neither field, and an older phone ignores them.
- The Mac now owns one Robotic Vacuum store shared by the Storage tab and the phone route, so neither can start a second run over the other.  Its launcher is injectable, the default launcher refuses to run under a test, and the script's output goes to the null device instead of two pipes nobody read.  For the phone, the vacuum's files are re-read at most every 30 seconds and only while one is polling.

iPhone companion, phone parity batch 1 (board `eb0efb86`, issue 63), hardening:

- Quit and Tame check the live process before they act.  The phone names the row it is looking at, the Mac resolves it from the rows it last published with every member's start time, and a pid that now belongs to another process is skipped as changed instead of signalled.  Quitting or taming an app now acts on all of its processes, each checked on its own.  A pid-only request from an older phone is accepted only if the last snapshot listed that pid.  The pid-only entry points are gone, including the ones behind the Mac panel's Tame and Restore buttons.  A group with one protected helper now reads as TAMED.
- New Allow iPhone to Change Exclusions & View setting, off by default, also offered in the pairing alert.  Until it is on, `/v1/exclusions` and `/v1/view` answer 403 and the phone greys out the lookback and grouping pickers and the exclusion controls, with the reason.  A Mac that was already allowing a phone to change these now needs this turned on once.
- Wrong codes and tokens are throttled per client address: five free misses, then a lockout that doubles up to 15 minutes, answered 429 with `Retry-After`.  A good request clears the slate, and a global cap covers rotating addresses.
- Each paired iPhone gets a token of its own (192 random bits).  The Mac stores only a hash, lists the phones under Settings > iPhone > Paired iPhones, and Revoke cuts off one phone or all of them.  The 8 character code now pairs a new phone, which trades it for its token at `/v1/enroll`, and Approve on Mac hands out a token too.  The shared code still reads the snapshot, so a phone on an older build keeps showing data, but it cannot quit, tame, clean or edit until it updates.  A phone with the new build swaps its saved code for a token on its own the next time it connects.  A new code no longer disconnects paired phones.
- Quit, tame, clean, exclusions, view and pairing are accepted only from the local network and Tailscale (loopback, link-local, private, unique-local, 100.64.0.0/10).  Reading the snapshot with a valid credential still works from anywhere, so a phone that pairs from outside keeps a read-only connection with the code and swaps it for its own token once it is on the local network or Tailscale.  The global lockout for rotating addresses applies only to outside addresses, so strangers guessing through a forwarded port cannot shut out the phone on the home Wi-Fi.  Settings no longer suggests forwarding the port; it says not to.

Not done, tracked as follow-ups: the link is still plain HTTP (TLS), the phone keeps its token in app defaults rather than the Keychain, and Restore Priority cannot work for an ordinary user because Tame uses a nice value that only root can lower (board `d4c36387`).

iPhone companion, phone parity batch 1 (board `eb0efb86`), broken controls:

- Quit and Tame show on a row only when the Mac owner has allowed them.  Before, the swipe and long-press actions appeared on every row and answered 403.  A long-press now says the controls are off.
- The Network tab shows the Mac's busiest connections.  It was always empty because nothing fed it.  The Mac scans with `lsof` at most every 20 seconds, and only while a phone is polling.  When the scan cannot run, the tab says why instead of claiming there are no connections.
- Every phone call to the Mac now ends.  Quit, tame, exclusions, and lookback or grouping changes give up after 8 seconds, and a connection stuck waiting for a route no longer hangs.  A change the Mac does not accept shows an alert instead of failing silently.  Error text reads as a sentence.
- Cleaner exclusions are edited as one locked read-modify-write against the stored value, by the Mac panel, the Settings window, and the phone alike.  The panel used to keep a copy from launch and save it back, which undid an exclusion added from the phone.  It also reloads before it scans and before it cleans.
- A phone-started clean no longer blocks the Mac's server queue for up to three minutes, so the phone's snapshot polls and the clean's progress keep flowing.  A second clean, from the phone or the Mac, is refused with a clear message.  The phone waits up to 16 minutes for the final reply and checks progress before calling a dropped connection a failure.
- A blocked or failed tame answers 400 with the reason.  It answered 200, so the phone said "Priority Updated".

Robotic Vacuum (Python and docs only; the Vacuum is not loaded on this Mac and nothing here installs it):

- Worktree retirement and idle-lane build-folder cleanup now act on the fleet lane doctor's report instead of the old heuristics.  A lane is removed only when the doctor lists it as a cleaner candidate (merged PR matched by head sha, idle 7 days or more) and the Vacuum's own live re-check agrees right before removal.  HEAD must match the report.  No ignored entry other than regenerable build output may be present, and no ignored folder may hold a nested git repository.  No skip-worktree or assume-unchanged flag may be set, and no process may be inside.  There must be no keep marker.  Commits missing from every remote are accepted only on the reported branch, where the merged or closed PR covers that HEAD, and never on a detached HEAD.  Removal is `git worktree remove` without force.
- Fails closed.  A missing, slow, malformed, stale, future-dated, other-home, or low-schema report removes nothing, and so does `lsof` not ok.  Lane removal also needs `gh` ok.  A `pgrep` error now reads as busy instead of idle, and a lane path is matched literally, regex characters and all.
- The build-folder step sees nested lanes under `~/apps/lanes`, deletes only named regenerable folders, and needs a lane idle 24 hours with a clean tracked tree.  It skips harness-managed worktrees and any folder holding a nested git repository.  The flat `apps_glob` setting is gone.
- New `--dry-run` for `scripts/robotic-vacuum.py` prints the plan as JSON and writes nothing.  Every real action is logged with its size and exact command in `lane-actions.jsonl`.
- New `lanes.doctor_command` setting and a `HOGHUNTER_LANE_DOCTOR_COMMAND` override.  Report age (15 minutes), schema (2), doctor timeout (5 minutes), and the 7-day and 24-hour floors are code constants that config cannot change in either direction.
- Older `full` steps follow the reclaim policy.  Xcode DerivedData folders are deleted only when untouched 90 minutes and never while a build runs.  iOS DeviceSupport is off by default and, when on, deletes only versions untouched 7 days.  `simctl delete unavailable` is no longer run, because it deletes simulator devices.  Homebrew uses `cleanup --prune=all` and waits for node-gyp, and the package-cache steps wait for a build.
- The retire step now reports SKIPPED, not RAN, when nothing is eligible, and fills in bytes freed.
- Retired seats in `fleet-apps.json` no longer force-keep their old flat lanes.
- The "not loaded in the background" alert now fires only for a Vacuum that was installed (its launch agent plist exists, `history.json` holds a real run, or `alerts.alert_when_not_installed` is true; default false).  `HOGHUNTER_NO_NOTIFY` silences every banner and `--dry-run` sets it.  The tests set it, fail on any unexpected `notify_macos` call, and run with a fixed git identity and an empty HOME, so they pass on a machine with no global git setup.

Docs:

- `docs/DEV-CLEANUP-PLAYBOOK.md` describes three cleanup modes (automatic, manual, extreme or developer), their safety checks, the ledger, and the order for the Swift developer tier.
- `docs/rollouts/2026-10-08-lane-doctor-vacuum.md` has the verification state, what is not live, rollback, and open questions.

## 1.0.6 — Tue, Oct 6, 2026

Mac side:

- Companion snapshot now ships the top eight storage-heavy apps (with the bundle vs hidden split and the hidden-heavy flag) so the phone can show "Mac Storage by App" without owning its own scanner.  The scan runs on a utility queue, caches for five minutes, and is kicked off by `HogStore` whenever Share With iPhone is enabled (plus a five-minute timer while it stays on).

iOS companion:

- The Storage tab reorders: Mac Disk Usage is now the first section, with the new "Mac Storage by App" section right below it.  The iPhone Storage section sits below both.  Previously the iPhone-Storage section sat on top and several users confused it with the Mac storage because the picker defaulted to Activity and the title read "iPhone".
- New "Mac Storage by App" section renders the snapshot's `CompanionAppStorageRow`s: name + total on top, bundle / hidden numbers beneath, an "approx" tag when a walk had to short-circuit, a red triangle + red row background when hidden bytes are at least five times the .app bundle and over 200 MB, and a "Scanned … ago on &lt;host&gt;" footer from `topAppsScannedAt`.  While the host's first scan is still in flight the section shows a "Scanning installed apps on &lt;host&gt;." hint instead of silently omitting itself.

CI:

- The `Capture app screenshots` step in `.github/workflows/ci.yml` is now wall-clock capped at 8 minutes, marked `continue-on-error: true`, and the matching upload step warns instead of errors on a missing artifact.  This stops the shared macOS-15 runner's two-attempt hang from cancelling the entire `test` status check and blocking PR merge (branch protection does not allow admin override of a `cancelled` required check).

Tests: 200 total, 0 failures (4 new — `CompanionAppStorageTests` pins the new Codable, the backward-compat decode, the always-non-nil topApps array, and the cached-after-invalidate behaviour).  iOS Simulator build green locally.

## 1.0.5 — Mon, Oct 5, 2026

Mac Activity panel:

- The TIME / SHOW / SORT controls now use a custom `SegmentedToggleGroup` instead of a stock segmented `Picker`.  Every segment gets the same 8 pt L/R internal padding so the spacing feels even and short labels (like "Now") are visibly narrower than long ones (like "Past 24 Hours"), instead of every segment being padded to the longest label.
- The sort-direction arrow has moved from sitting next to the SORT picker to being pinned to the far right of the controls row.  The three toggle groups now sit evenly across the row with the arrow as a clear right-anchored control.

iOS companion:

- The Activity / Storage / Network tab picker is now visible at the top of every dashboard render with a "Tap a tab to switch view." caption above it.  Previously the picker existed but defaulted to Activity, so users missed the Storage and Network views entirely on first launch.
- The Storage tab now includes an "iPhone Storage" section above the existing "Mac Disk Usage" section, showing the iPhone's own used / free / total storage with the same colour thresholds (red above 90 %, orange above 80 %).  Implementation reads `URL.resourceValues(forKeys:)` against the iOS sandbox root `/`; no extra entitlement needed.
- The offline / looking status page now explicitly nudges first-time users on cellular toward Tailscale, with the recommended port (`\(CompanionModel.defaultPort)`) and a worked example of what to type (`my-mac.tailnet.ts.net`).  The Connect by Tailscale or Address button was already there; the copy now makes the path obvious instead of hidden behind "Open Hog Hunter on your Mac".

Tests: 196 tests, 0 failures (no new tests — the change is layout polish plus a 30-line storage helper that's exercised through the iOS app at runtime).

## 1.0.4 — Wed, Sep 30, 2026

- Fleet-wide version alignment: aligned macOS and iOS companion marketing versions to `1.0.4` with UTC timestamp build numbers (`YYYYMMDDHHMM`), conforming to fleet-wide release numbering standards across all platforms and retiring legacy `1.4.0 (6)`.
- CI visual verification: added multi-format screenshot capture (iPhone 6.9"/6.7", 6.3"/6.1", 5.5"/4.7", iPad 13", iPad 11", and macOS window) as a blocking gate and CI artifact in GitHub Actions.
- MiniMax Remote decommissioning: expired all builds and revoked public TestFlight links in App Store Connect.

## 1.4.0 — Sat, Sep 26, 2026

iPhone:

- Hog Hunter iPhone companion.  It finds the Mac on the same Wi-Fi or connects remotely over Tailscale to monitor activity, storage, and network connections.  When enabled in Mac Settings, you can safely tame runaway CPU hogs, quit apps, and trigger a safe disk clean.
- On the Mac, Settings has Share With iPhone.  It is off until you turn it on.  The pairing code is shown there.  New Code replaces it.  The code is not advertised on the network.
- Remote control capabilities (quitting/taming apps and running the safe disk cleaner) require individual opt-in in Mac Settings or the pairing approval dialog.
- The phone asks for Local Network access so it can see the Mac.  Allow it on both devices if macOS or iOS asks.

Icon:

- The Finder, About, and notification icon is the Hog Hunter lockup.  macOS still applies its own rounded mask.  The menu bar glyph is still the flame plus the live CPU number.
- The iPhone app uses the same lockup.

## 1.3.0 — Tue, Sep 22, 2026

Storage pane:

- New top-level Storage window reachable from the gear menu and the Settings About row, showing the top 25 installed apps by disk usage with a hidden-cost-versus-bundle split.  Rows are flagged red when `hidden` is more than 5× the bundle size and above 200 MB — the case HogHunter's pane exists to surface (a 200 MB `Chrome.app` that actually owns 5 GB once you add its caches, containers, saved state, logs, cookies, HTTP storage, application scripts, group containers, WebKit/Chromium data, and Application Support).
- Per-app category breakdown when a row is expanded, so the user can see exactly where the bytes live: bundle / sandbox containers / group containers / Application Support / caches / WebKit / preferences plist / saved state / logs / cookies / HTTP storage / application scripts.
- Two filter modes (All installed / Running now) and three sort orders (Total / Hidden / Bundle).  Manual Refresh button and a 5-minute auto-rescan while the window is open.
- Per-directory walk capped at 50,000 entries and 3 seconds per target so a runaway `node_modules` or `DerivedData` does not stall the scan; capped rows are flagged "approximate" in the UI.
- 12 new tests pin the path-attribution rules and the per-directory walk.

Network pane:

- New top-level Network window reachable from the gear menu and Settings, showing the apps with the most open connections and most distinct remote hosts.  Snapshot is `lsof -nP -i -F nPTi`, parsed into per-pid buckets; manual Refresh button and a 10-second auto-rescan while the window is open.
- Three sort orders (Established / Remote hosts / Open sockets).  If lsof is missing the user sees "lsof binary missing"; if it errors with `operation not permitted`, the pane surfaces "Grant Full Disk Access to HogHunter" rather than failing silently.
- 9 new tests pin the lsof parser: empty input, single-pid established TCP, multiple-pid sort order, LISTEN sockets with no remote host, IPv6 endpoints split on the closing bracket (not the first colon), top-host cap at 5, fake `ProcessRunner` pass-through for permission-denied and binary-missing cases.

Other:

- `MetadataResolver.lookup(pid:)` and `MetadataResolver.runningBundleIds()` added so the new panes can pull bundle id + display name without a second NSWorkspace hit.
- `HogStore.runningBundleIdsSnapshot()` and `HogStore.lookup(pid:)` expose the resolver to the panes through the environment object.
- Bumped to `1.3.0` / build 5.

## 1.2.0 — Sun, Sep 20, 2026

Performance:

- The running-app resolver now refreshes every fifth tick (matching the history-record cadence) instead of every tick.  `NSWorkspace.shared.runningApplications` enumerates ~250 apps and reading four properties off each costs the main actor ~40 ms per call, so this drops the per-tick cost noticeably on the default 3 s interval.  Every twentieth tick is still a forced refresh so an app that is promoted from accessory to regular (or back) after launch picks up the change within a few seconds.
- Hog Hunter's own process is filtered at the sampler, so the panel no longer shows a row the user cannot act on.

Correctness:

- `HogFormat.cpu`, `.memory`, `.rate`, and `.percent` are now pinned to `en_US_POSIX`, so a French or German Mac prints `1.5 GB` and `99.6%` (matching Activity Monitor) instead of `1,5 GB` and `99,6 %`.
- `AlertPolicy` is reset whenever alerts are toggled off, so re-enabling starts from a clean slate.  A row that was in cooldown when alerts were turned off can no longer fire immediately, and a row that was four minutes into a five-minute sustained window can no longer finish where it left off.
- `Severity.forProcessCpu` now takes a `CpuScale` and a `coreCount`, so the colour of a row tracks the value the user is actually looking at.  A process showing `12.5%` on the `machineShare` scale (one core on an 8-core machine) is calm, even though the same value on the per-core scale would have been elevated.

User interface:

- The panel header now shows a small bell icon next to the name when alerts are on, with the threshold and sustained duration as the tooltip.
- The header title and staleness dot are now a single accessibility element, so VoiceOver announces the panel state once.
- The whole panel is wrapped in a single accessibility element labelled `Hog Hunter — top processes`, so VoiceOver does not read row-by-row with no panel context.
- `attributionCaption` returns `nil` on an idle machine where everything is zero and every process is readable, so the panel hides the line instead of printing `0% · 0% (0 processes not readable)`.

## Unreleased

- Finder, About, and notification chrome now use a square app icon adapted from the boar emblem.  The artwork is a full-bleed 1024 canvas with no pre-applied squircle crop; macOS applies the system mask at display time.

## 1.1.0 — Wed, Sep 10, 2026

Sampling and data layer:

- Fixed per-process CPU: `proc_taskinfo` and `proc_pid_rusage` ticks are mach absolute-time units and are now converted with `mach_timebase_info`, so a row matches Activity Monitor instead of reading 41.7x too small.
- Per-process memory is now `ri_phys_footprint`, Activity Monitor's Memory column, with resident size kept for detail only.  Machine memory used follows Activity Monitor's formula, and App Memory, Wired, Compressed and Cached Files are all read.
- Added swap used and swap in/out rates, memory pressure from `kern.memorystatus_vm_pressure_level` with an immediate `DispatchSource` reaction, and thermal state.
- Processes are keyed by `ProcessKey(pid, startTime)`, so a recycled pid starts a fresh baseline instead of inheriting the old process's counters.
- Grouping walks `ppid` to the nearest regular app, then falls back to bundle id and executable path.  Two unrelated `node` processes no longer merge.
- Quitting re-checks identity, ownership and a denylist of processes that keep the desktop alive at the moment of the click, and reports what it skipped.
- History moved to a v2 SQLite schema with WAL: values are summed per timestamp before being divided by the window's tick count, results are memoized, every `sqlite3` return code is checked, and rows older than 24 h are pruned.
- Sampling runs on a utility queue.  LaunchServices work happens only for rows about to be drawn, and a tick that fires while the previous one is still running is skipped.

User interface:

- Added a Settings window (General, Appearance, Alerts, Launch at Login, About), reachable from a new gear menu in the panel header.
- Added CPU alerts: an optional notification when one app stays above a per-core threshold for a chosen number of minutes, with a 30 minute cooldown per app.  Off by default.
- Added an Appearance setting.  Light stays the default; System and Dark are available.
- Meters are tinted by severity, and swap, memory pressure and thermal state now appear as small pills under the memory meter.
- Rows gained a context menu: Copy PID, Reveal in Finder, Sample for 3 Seconds (writes to `~/Library/Logs/HogHunter/` and opens the report), and Open Activity Monitor.
- A row's CPU is colored only when it is elevated or hot, and a row that cannot be quit says why on hover instead of showing a dead button.
- The header staleness dot is now always visible: green when sampling is current, amber when it is behind.
- The Quit confirmation names the app, says how many processes are included, and says plainly what Force Quit will do.
- The menu bar can show the busiest app instead of machine CPU, with its name truncated to fit and help text naming the scale.

Fixes from the 1.1 review:

- Alerts are now evaluated against every process or app above the threshold, not against the 25 rows the panel happens to be showing.  With Sort set to Memory, a CPU hog with a small footprint could previously never trigger a notification.
- The alert cooldown now expires by age instead of by visibility, so a row that drops off the list for a tick and comes back can no longer notify twice inside its 30 minute cooldown.
- Hog Hunter is now the notification centre's delegate, so a sustained-hog alert that fires while the panel or Settings is frontmost is shown instead of being silently dropped with its cooldown already spent.
- Notification authorization is settled at launch when alerts are already on, instead of being requested at the moment the first alert posts.
- The notification body names its scale: "Chrome has used 412% of one core for 5 minutes."
- Changing Window, Show or Sort no longer rebuilds rows inside SwiftUI's own view update, which drew "Publishing changes from within view updates is not allowed".
- The running-application table is now read once per pid instead of once per tick, cutting about 45 ms of main-thread work off every refresh, panel open or closed.
- History rows no longer re-run a file-system lookup for each row's display name on every refresh.
- The metadata cache is pruned every 60 ticks as documented, rather than every 1200.
- The history database is opened, migrated and first-pruned on the sampling queue instead of on the main actor during launch, so upgrading from the old schema no longer stalls the menu bar item for about half a second.
- A history failure now clears once queries work again, and no longer sits in the panel for the rest of the session.
- A failed history read is now reported instead of looking exactly like an empty window, and a `PRAGMA user_version` that cannot be read no longer counts as version 0, which would have dropped a healthy table.
- Errors are attributed to what caused them: the Launch at Login toggle shows only its own failure, a quit's summary is no longer red, and history failures have their own line.
- Two history ticks landing in the same second no longer double that second's CPU and memory, and the coverage note can no longer claim more sampled time than its own window holds.
- The menu bar item now reads the live number to VoiceOver instead of repeating the help text, and its help no longer names the per-core scale when the label has fallen back to machine CPU.
- Memory sizes just under a unit boundary print as "1.0 GB" and "1 MB" instead of "1024 MB" and "1024 KB".
- Memory-pressure transitions no longer add sampling passes on top of the timer; a pressure tick re-arms the timer instead, capping the rate at one pass per refresh interval.
- `stop()` now also cancels the memory-pressure source, `HogRow` equality compares every field except the icon, grouping no longer deep-copies a group's member list on every merge, and the `sample` child process no longer writes into a pipe nobody drains.
- Settings calls the login item "Launch at Login", the same name the panel and the coverage note use.
- Quitting a row that acted on nothing -- everything blocked, changed since sampling, or otherwise failed -- is now reported as an error instead of a neutral notice.
- The running-application table now periodically re-reads every app's activation policy instead of trusting the memo forever, so an app promoted from accessory to regular (or back) is picked up without restarting Hog Hunter.
- The menu bar's busiest-app label is now computed from the full snapshot instead of the panel's own display list: with Sort set to Memory, a high-CPU, low-memory process could previously fall outside the panel's top 25 and be missed entirely.
- A process whose owning app was still launching no longer keeps that half-published name (often just its pid) for the rest of the session; the cached entry is replaced once the app finishes publishing itself.
- A process this user is not permitted to read CPU or memory for, but that still exists, is now counted toward the unreadable-process count instead of silently vanishing from it.
- A history tick that fails partway through recording now rolls back instead of committing a partial row, so a tick with no matching samples (or samples with no tick) can no longer sit permanently in the database.

Infrastructure additions (build, test, and release plumbing; no app behavior changed):

- Added a `HogHunterTests` XCTest target (`Tests/HogHunterTests/`) and a `HogHunter` scheme that builds and runs it, covering `CpuMath` and `MemoryMath` conversion math, `Grouping`, `HistoryStore` aggregation, coverage, same-second ticks, error reporting and the v1-to-v2 migration, `AlertPolicy` sustain, cooldown and flapping behaviour, `MetadataResolver` caching, `HogFormat` formatting, and the alert candidate selection lifted into a pure, testable function.
- Added `HogHunter.entitlements` (empty) and turned on `ENABLE_HARDENED_RUNTIME` for Release builds, with `CODE_SIGN_INJECT_BASE_ENTITLEMENTS: NO` so Release binaries carry no `get-task-allow` entitlement.
- Added `.github/workflows/ci.yml`: runs `xcodegen generate` and `xcodebuild test` on macOS for every push to `main` and every pull request.
- Added `scripts/install.sh`: builds Release, signs with the "Developer ID Application" identity when available (adhoc fallback otherwise), verifies the signature, quits and replaces the running install in `~/Applications`, and relaunches.  Supports `--adhoc`, `--no-launch`, and `--dry-run`.
- Updated `build.sh`, `README.md`, and `AGENTS.md` to point at `scripts/install.sh` and the new test target and CI.
