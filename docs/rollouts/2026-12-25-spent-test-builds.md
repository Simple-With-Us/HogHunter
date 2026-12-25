# Hog Hunter Deletes Its Own Test Builds After A Week (HH-302, 2026-12-25)

Owner decision, Fri, Dec 25, 2026, in the Claude session.  Asked "May Hog Hunter delete its own test builds by itself once they've sat unused for a week?", the owner answered "Yes", "And it should" and "It should do better at managing stuff automatically".

## Why

`scripts/xcodegen-post.sh` gives each Hog Hunter checkout its own Debug build folder in `~/Library/Caches/HogHunterDerivedData`, about 3.8 GB each, on the Mac's internal drive.  `xcode-artifacts` was written to delete an idle one, but every folder a build has used holds SwiftPM's clones of Sparkle and sentry-cocoa, and since HH-261 any repository inside keeps the tree.  So the rule deleted none.  On Dec 25 two folders unused since Dec 13 were deleted by hand after the owner agreed, which took the drive from 59.1 GB free to 66.5.

## What Changed

`_hoghunter_lane_refusal` in `scripts/hoghunter-clean` lets a checkout's folder go, its repositories included, when all of this holds, at the scan and again right before the delete:

- Nothing in it changed for 7 days, by a walk of every entry, and the folder itself was not moved into place in that time.
- It is one Xcode build and nothing else: the identity `xcode-scratch` uses, with only Xcode's own caches beside it.
- Nothing in it is a key, an archive, a project or a note, and there is no `TestResults` folder and no result bundle outside the build's own `Logs`, which only `-resultBundlePath` or a person makes.  Xcode saves one under any name it is given.  Checked on the owner's Mac with Xcode 27.3 (27C47) on Dec 25: `xcodebuild build -scheme Tiny -destination platform=macOS -derivedDataPath dd -resultBundlePath qa-run`, in a one-file Swift package, exits 0 and leaves `qa-run/Data` and `qa-run/Info.plist`, and a run that fails to start (exit 66) leaves the same two.  So a `Data` folder beside an `Info.plist` or a `Staging` folder counts as one too.
- Every repository in it sits in the build's own `SourcePackages/checkouts` or `SourcePackages/repositories`.
- Every clone is as SwiftPM downloaded it (`_package_clone_is_as_downloaded`, below).
- No build runs, and no process holds it open, runs from it or names it.  No keep marker is in it.

A folder without repositories, from a build that never resolved its packages, is held to the same terms.  Before this change it went after 90 minutes with none of these checks (review of PR 502).

A folder used within the week is kept as before.  There is no free-space line: nothing needs these files, and a rebuild makes them again.  A folder past its week that one of these checks keeps is a report row with the reason, so a check that is too strict shows itself.

## Why A Clone May Go Now

HH-261 stopped trusting a "clean clone" for a good reason.  SwiftPM clones each checkout from its mirror in the same cache, so "origin has it" proves nothing when origin is deleted too.  This check asks a different question: has anybody ever worked here?  SwiftPM makes a checkout with one clone and one checkout, and moves it to another version with a fetch and another checkout.  Git writes each of those to the HEAD log, and it writes a commit, a pull, a reset, a merge or a rebase there too.  So a log of nothing but `clone: from` and `checkout: moving from` means HEAD never stood on work made here, wherever that work was pushed afterwards.  On top of that the status must be clean with ignored and untracked files counted, no file may be flagged to hide its edits, there may be no submodule or worktree store, and every ref and log entry, stashes among them, must be reachable from a remote-tracking branch or a tag.

The check ran on the owner's Mac against all 64 SwiftPM checkouts found in 17 build folders there, Sparkle and sentry-cocoa among them, and passed every one.  Each log held exactly one clone line and one checkout line.

## What Is Not Protected

- Test results Xcode saves under `Logs/Test` go with the build.  Copy one out, or put a `.janitor-keep` file in the folder.
- A file somebody saved under `Build` or `Logs` that is none of the kinds above looks like build output, as in every DerivedData delete.
- A commit made without moving HEAD (git plumbing) and reached only by a tag made by hand, and one pushed into SwiftPM's mirror from another folder, look like upstream's.  A test pins the first.

## Tests

`test_hh302_*` in `scripts/test-hoghunter-clean.py`: a spent build goes at 300 GB free, one used 6 days ago stays, and 21 things a person or an agent may have left each keep it alone, aged with the rest and beside a control that goes.  Each check was taken out in turn, and a test failed each time.  The new tests fail on the engine before this change.  Three HH-261 tests now age their fixture 3 days instead of 30, where the older rule still decides.

No scheduled delete has been seen yet.  On the day this was written no checkout on the Mac had a build folder there, so the first one can go a week after the next build.
