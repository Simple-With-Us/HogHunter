# The App-Storage Walk Runs Only While a Phone Reads (HH-305)

**Owner directive, Dec 25, 2026 (Z Code chat):** find out why Hog Hunter uses up to a whole core on the Mac and make it far more efficient.  A resource monitor cannot hog what it is meant to guard.

## What Was Measured

Read on the Mac on Dec 25, 2026, with `top` and `sample`, changing nothing:

- In 77 minutes since launch the app used 5 minutes 2 seconds of CPU, about 6.5% of a core on average.
- Every 10 minutes one job held 45 to 60% of a core for 70 to 100 seconds and swung memory between 21 and 120 MB.  About four fifths of the CPU since launch was that job.
- Three stack captures between 4:45 and 4:46 PM all sat on `hoghunter.companion.topapps` in `CompanionSnapshotBuilder.refreshTopApps`, then `StorageScanner.installedApps`: the walk that feeds the phone's Mac Storage by App list.  Most of its time is spent opening folders, so it is disk heavy too.
- It ran because `HogStore.startCompanionTopAppsTimer` asked for a refresh every 5 minutes whenever Share With iPhone was on, and one more walk started when sharing came on.  Share was on and no phone was paired, so nothing had ever read the list.  The lock was timed from the end of a walk, which is why five-minute ticks landed every ten minutes.
- With the panel closed the rest is one spike of 120 to 200 ms every 15 seconds, SwiftUI re-measuring the hidden quick-view panel when the menu bar sparkline changes, and close to zero between spikes.  A burst of Accessibility reads of the app's menus showed in one capture and was gone in the next.

## What Changed

- `CompanionSnapshotBuilder.noteSnapshotServed` records when a phone last fetched the snapshot.  `CompanionServer.onSnapshotServed`, already the trigger for the network, Maintain and drive reads, calls it and then asks for a refresh.
- `refreshTopApps` starts a walk only when `topAppsDecision` answers `walk`: the list is older than ten minutes or was never made, no walk is running, and a phone fetched a snapshot within the last two minutes.
- The ten minutes run from the start of a walk, so a slow Mac never gets a second walk on the heels of the first.  A phone that went to the background stops the refreshes two minutes after its last fetch.
- The walk at launch is gone.  `topAppsWalker` is the seam the tests replace.
- The last-fetch time sits behind `CompanionLocked`, because the server queue writes it and the main actor reads it.  The running-app table belongs to the main actor, so `refreshTopApps` takes it as an autoclosure and reads it on the caller's thread, only once a walk is about to start, and `topAppsWantsWalk` lets the fetch path skip even that.  The first review found both.

## Not Changed

The walk itself, so the numbers the phone shows are the same.  Share With iPhone.  The Mac's Storage window, which scans only while it is open.  The snapshot's fields: `topApps` and `topAppsScannedAt` read exactly as before, and an older phone needs no change.

## What A Phone Sees

The first fetch after a stale or empty list returns what the cache had, which is nothing right after launch, and the walk starts at once.  The list lands within one background refresh interval after the walk finishes.  A phone that keeps reading gets a new walk at most every ten minutes, as before.

## Left For A Decision

A walk still costs 45 to 60% of a core for a minute or more each time a phone comes back after ten minutes.  A paced or cheaper walk would fix that, and it was not done here so the part that matters with no phone paired could ship alone.

## Verification

`CompanionAppStorageTests` pins the decision table and the whole sequence with an injected walker: no walk for the launch call or the timer, one after a fetch, none while the list is young, a second one ten minutes after the first started, and none for the timer alone after the phone stopped.  The Swift tests run in CI.  The same `top` and CPU-time reading on the Mac is to be repeated after Sparkle ships the build.
