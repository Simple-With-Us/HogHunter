# Cleaners Never Remove What Agents Use (HH-311)

## Owner Ruling, December 30, 2026

- Never delete anything Claude or Codex is actively using.  Anything any agent uses needs that agent's OK or Jay's first.
- Keep everything related to the tree farm and drone photos for now.
- Removing some inactive lanes early is better than disturbing work in progress.

## What Was Wrong

- `fleet-agent-cache` deleted single files older than seven days under the Playwright browser folder.  On December 30 the five installed browser folders on the server held 0 files.
- `fleet-scratch` deleted agent scratch files idle for three days, about 44,000 since December 5.  The log keeps counts, not names.
- The Mac cleaners could remove installed Playwright and Puppeteer browsers once idle.

## What Changed

- `fleet-scratch` reports and removes nothing.
- `fleet-agent-cache` cleans only pip caches.
- `scripts/hoghunter-clean` and the Disk Cleaner no longer offer installed test browsers.
- Server browsers were reinstalled with Playwright 1.64.1 and 1.66.0.

## Keep Markers Placed By Hand

Empty `.janitor-keep` files, added the same day, keep the tree farm and drone folders on the server and the Mac, the server's scratch roots, `/tmp` and the server browser folder.  On the Mac the lane retirer reads the marker in each lane's own folder, so every Personal-Site, TreeTracts and tree-farm-analysis lane has one.  Do not remove the tree farm markers without Jay.
