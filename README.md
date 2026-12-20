<p><img src="ios/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png" alt="HogHunter logo" width="96" height="96"></p>

# Hog Hunter

Hog Hunter names the processes and apps using CPU, memory, and disk on your Mac.  Compare current activity with captured history, review reclaimable storage before cleaning, and check a configured server or use the iPhone companion.

The Mac app is a direct download: grab the latest signed, notarized build (DMG or ZIP) from [GitHub Releases](https://github.com/Simple-With-Us/HogHunter/releases).  Installed copies keep themselves current - a release is published on every merge to `main`, and the app checks hourly and installs the update while it is idle (Sparkle 2; see `docs/AUTO-UPDATE.md`).  The iPhone companion has TestFlight builds.  Neither is on the App Store.

## Screenshots

[HogHunter product page](https://simplewithus.com/hoghunter/) for platform availability and more context.

<img src="https://raw.githubusercontent.com/Simple-With-Us/Simple-With-Us/80606665506490320bd66b50dd3ef053a13632b2/assets/screenshots/hoghunter/overview-ios.webp" width="250" alt="HogHunter iPhone Overview with sample Mac usage and server status">

Overview brings Mac activity and configured server alerts together.

<img src="https://raw.githubusercontent.com/Simple-With-Us/Simple-With-Us/80606665506490320bd66b50dd3ef053a13632b2/assets/screenshots/hoghunter/server-activity-ios.webp" width="250" alt="HogHunter iPhone Server Activity page with CPU, memory, and swap charts">

Inspect CPU, memory, and swap on a configured server.

<img src="https://raw.githubusercontent.com/Simple-With-Us/Simple-With-Us/80606665506490320bd66b50dd3ef053a13632b2/assets/screenshots/hoghunter/upkeep-ios.webp" width="250" alt="HogHunter iPhone Upkeep page with sample disk cleaner results">

Review reclaimable Mac clutter and cleanup options from iPhone.

## What it shows

- Menu bar: live machine CPU percent.
- **Windows Resources** - a Mac dashboard page and optional floating window for Windows CPU, RAM, disk, and NVIDIA GPU readings over Tailscale. See [Windows collector setup](windows-companion/README.md).
- Panel meters: CPU and memory.
- **Server** - a strip under the meters with the remote server's CPU, memory and disk, and a **Server** tab with the full report (CPU, RAM, swap, disks, the app databases and the largest folders).  The strip appears when a server host is configured, in Settings > Maintenance.
- **Now** — live snapshot.  100% CPU is one core fully busy (same idea as Activity Monitor).
- **Past Hour** / **Past 24 Hours** — averages from samples Hog Hunter took while it was open.
- **Apps** groups helpers (Chrome, Electron, …) under one row.  **Processes** lists pids.
- **Quit** / **Force Quit** on live rows.  History rows are look-only.
- **Alerts** - get notified when an app holds CPU above your threshold for a sustained number of minutes, with a cooldown so it does not keep repeating.  Alerts can also go to a webhook; Settings has a Send Test Webhook button.
- **Network** - live bandwidth and the 24-hour peak, plus what is using the network.

History only covers time the menu bar app has been running.  Turn on **Launch at Login** if you want a real day of data.

## Storage

- Top-25 installed apps by disk usage, split into bundle size and the hidden cost behind it — containers, caches, saved state, logs, cookies, HTTP storage, and Application Support.
- A per-app category breakdown so you can see where the bytes actually live.
- **All installed** / **Running now** filters, and **Total** / **Hidden** / **Bundle** sort orders.
- A disk cleaner for caches, logs, Trash, developer junk, orphaned app leftovers, stale AI agent transcripts and models, and large or old files.  A standard clean preserves recoverability through an APFS snapshot; a deep clean goes further.
- **Robotic Vacuum** — scheduled background cleaning (pressure check every 5 minutes, worktree janitor every 30 minutes, full vacuum every 4 hours) with run history, step toggles, and alerts when a schedule is missed or the background job is unloaded.
- **Maintain** - the Robotic Vacuum's control surface (Storage > Maintain): a registry of maintenance scripts it owns or only observes, local or remote, with a lane doctor and run history.  Optional maintenance of remote servers over SSH (Coolify) stays off until a host is configured.
- Per-directory walks are capped, and a capped row is flagged as approximate in the UI rather than reported as exact.

## iPhone

Hog Hunter on iPhone shows the same list the Mac is showing, over the Wi-Fi you are both on or over Tailscale, and it can act on that Mac: quit or force quit an app, tame a runaway one, scan the disk, choose what to clean and run the Standard or Extreme clean, change cleaner exclusions and the panel view (including the CPU scale), change the refresh interval, alerts and webhook, run Sample for 3 Seconds on a row, and show the Robotic Vacuum's status and recent runs and start a full run.  It also shows the Mac's network speed and 24-hour peak and a CPU sparkline.  Each of those is off until you turn it on in Settings > iPhone on the Mac, the phone asks you to confirm every action, and the Mac accepts them only from your local network or Tailscale.  Running the Robotic Vacuum has a switch of its own that the pairing alert never offers, because a full run can retire old merged git worktrees and run maintenance on remote servers.

Home-screen widgets on the iPhone show the Mac's state at a glance, and the small widget's Clean pill always asks for confirmation on the phone before anything runs.

On the Mac, open Settings and turn on **Share With iPhone**.  Type the pairing code into the phone, or let the phone ask and approve it on the Mac.  Each phone gets a token of its own and is listed under **Paired iPhones**, where **Revoke** cuts it off.  Leave the switch off on a network you do not trust.  Do not forward the port from your router: the link is not encrypted yet.  See `docs/rollouts/2026-10-09-phone-parity-batch-1.md`.

Build the phone app for the simulator with scheme `HogHunterIOS`.  TestFlight builds come from the release workflow; there is no App Store release, and no public install link is published here.

## Build and run

```bash
cd ~/Code/HogHunter
xcodegen generate
xcodebuild -scheme HogHunter -configuration Release -derivedDataPath build
```

To build, sign, and install in one step, use `scripts/install.sh`.  It signs with the Developer ID Application identity of team CC8UTF7ATG and refuses to install without it, because macOS keeps privacy grants against that identity and an ad hoc build would lose them.  It then quits any running copy and relaunches the new one.  It installs to `/Applications` by default when a copy already lives there, otherwise to `~/Applications`; pass `--dest PATH` to pick a destination explicitly (for example `--dest ~/Applications`).  Pass `--dry-run` to see what it would do without touching anything, or `--no-launch` to install without opening the app.

No LaunchAgent for CPU and memory sampling.  The menu bar app is the sampler; quitting it stops history.

**Robotic Vacuum** (scheduled disk cleaning) is separate from CPU and memory sampling.  It does not replace Launch at Login for the menu bar app.

## Tests and CI

`HogHunterTests` is an XCTest target covering `CpuMath` and `MemoryMath` conversion math, process `Grouping`, `HistoryStore` aggregation and schema migration, `AlertPolicy` sustain and cooldown decisions, `MetadataResolver` caching, and `HogFormat` string formatting.  Run it locally with:

```bash
xcodegen generate
xcodebuild -scheme HogHunter -destination 'platform=macOS' test
```

GitHub Actions (`.github/workflows/ci.yml`) runs the same test suite on every push to `main` and on every pull request, unsigned (`CODE_SIGNING_ALLOWED=NO`).

Python reclaim and Robotic Vacuum scheduler tests (Linux-safe):

```bash
python3 scripts/test-hoghunter-clean.py
python3 scripts/test-robotic-vacuum.py
```

## License

Apache License 2.0.  See [LICENSE](LICENSE) for details.

## Notes

Theme follows the system by default; Light and Dark are available in Settings.  Headings and buttons are Title Case.  Body copy is sentence case with a real U+00A0 plus a normal space between sentences.  The app icon is the Hog Hunter lockup.  The menu bar glyph stays the flame.
