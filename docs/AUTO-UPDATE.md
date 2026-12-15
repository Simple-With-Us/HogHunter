# Auto-Update (Sparkle 2)

Owner ruling, Tue, Sep 29, 2026: every fleet Mac app updates itself seamlessly, through Sparkle 2, from signed releases that CI publishes on each merge to `main`.  CodeCaps is the pilot; this document is how Hog Hunter implements the pattern (CodeCaps' `docs/AUTO-UPDATE.md` is the canonical description).

## What Happens

1. A PR merges to `main` and changes the Mac app (`Sources/`, `Assets.xcassets`, `project.yml`, or the build scripts).
2. `.github/workflows/mac-release.yml` builds an Apple Silicon Release bundle with `xcodegen` + `xcodebuild`, signs it with the Developer ID Application certificate (hardened runtime, secure timestamp, nested code signed inside-out), notarizes and staples the app and the DMG, and writes an appcast whose one item is the new ZIP, signed with Hog Hunter's EdDSA key.
3. The workflow publishes a GitHub release tagged `v<VERSION>-build.<N>`, marked latest, carrying `HogHunter.zip`, `HogHunter.dmg`, their `.sha256` files, `appcast.xml`, and `release-plan.json`, then confirms the live feed names build N.
4. Every installed copy checks `https://github.com/Simple-With-Us/HogHunter/releases/latest/download/appcast.xml` once an hour, downloads the new ZIP in the background, verifies its EdDSA signature before unpacking it, and checks that it is signed by the same Developer ID team.
5. As soon as Hog Hunter is not the frontmost app (for a menu-bar app, nearly always), `AppUpdater` installs the update and relaunches.  If the owner is using Hog Hunter at that moment, the install waits until they switch away.

Settings ▸ About shows "Automatic Updates: On" and a **Check for Updates…** button.  The same command is in the app menu.

The iOS companion ships on the same trigger: `.github/workflows/ios-testflight.yml` archives and uploads to TestFlight on every merge to `main` that touches the iOS native tree (`ios/**`, `project.yml`, and the shared Mac files the iPhone targets compile), through the fleet ship script.  See `docs/rollouts/2026-10-17-ios-auto-ship.md`.

Marketing version stays `0.1.0`. Each independent build run, including a rebuild of the same source, uses its start time in `America/Chicago` as `YYYYMMDDHHMM` (Jay, November 15). The installer and nonpublishing Mac builder use that timestamp instead of `1000`. The serialized publisher reads complete App Store Connect and Sparkle floors, then records the current start timestamp and source in a schema-2 execution plan. Floors are guards, not counters: a published timestamp at or below any observed floor is refused until a later minute, never silently incremented. Legacy schema-1 manifests stay readable but no new counter plans are created. The installer refuses to downgrade a newer installed identity. Independent iOS builds verify published Mac source coverage, then get a fresh timestamp plan from current floors; downstream archive/upload stages carry that same execution plan unchanged. `--read-plan` is only a continuation/read of an existing release identity, not a way to timestamp an independent rebuild. No updater setting is disabled.

The Mac release publishes that source SHA, marketing version, build and complete floor evidence in `release-plan.json`.  The iPhone workflow reuses this exact plan and checks out its source; a matching Mac release that is still pending starts no iPhone archive or upload.  iOS-only relevant changes also trigger the Mac publisher.  A docs-only newer `main` can reuse an ancestor plan after verifying that no release-relevant path changed, so scheduled iPhone shipping remains possible.

Sparkle orders updates using `CFBundleVersion` through `<sparkle:version>`; the marketing version is display text.  Moving the marketing version from a historical `1.0.N` to `0.1.0` therefore preserves update ordering when the shared build rises above the installed build.  See [Sparkle's appcast item contract](https://sparkle-project.org/documentation/api-reference/Classes/SUAppcastItem.html).  Existing releases and tags are preserved; new tags include both marketing version and build.

## The Pieces

| Piece | Role |
|---|---|
| `project.yml` | Sparkle 2 (`https://github.com/sparkle-project/Sparkle`, from 2.10.0) as an xcodegen package dependency of the `HogHunter` Mac target only. |
| `Sources/App/AutoUpdate.swift` | `AutoUpdateAvailability` (should this build run Sparkle at all) and `AppUpdater` (owns `SPUStandardUpdaterController`, installs as soon as the app is idle). |
| `Sources/App/HogHunterApp.swift` | Starts the updater first thing at launch, adds **Check for Updates…** to the app menu. |
| `Sources/UI/SettingsView.swift` | Settings ▸ About shows "Automatic Updates: On/Off · reason" and the check button. |
| `Tests/HogHunterTests/AutoUpdateTests.swift` | The availability gate. |
| `scripts/mac-release-build.sh` | xcodegen + xcodebuild an Apple Silicon Release, embed and assert `Sparkle.framework`, write the Sparkle Info.plist keys, sign inside-out, run `codesign --verify --deep --strict`, notarize with an App Store Connect API key when `NOTARY_KEY_*` are set, and run `spctl --assess` on the stapled app and DMG. |
| `scripts/check-mac-update-archive.py` | Checks the final stapled ZIP as extracted on macOS, including the existing app identity/seal guard and every architecture of the app and its four Sparkle executables. The reviewed requirements pin identity, not the certificate fingerprint or architecture set. A deliberate identity change needs a reviewed policy and CI fixture update; no runtime override. This gate does not look at privacy grants or prove they carry over on a particular Mac. |
| `scripts/make_appcast.sh` | Runs Sparkle's `generate_appcast` over one archive and checks the result: one item, EdDSA-signed, pointing at the right URL. |
| `.github/workflows/mac-release.yml` | The release job.  Also builds and verifies (never publishes) on PRs that touch the bundle. |
| `.github/actions/infisical-secrets`, `scripts/infisical-fetch.mjs` | Reads the signing certificate from Fleet-OPS "Fleet Secrets" (prod, `/mac-certs`) and the Sparkle private key from the HogHunter Infisical project (prod), with same-named repository secrets as the fallback. |

## Local Update Timeline

The Mac's unified log (`com.simplewithus.hoghunter.macos`, category `UpdateTimeline`) records `update_handoff from=<build> to=<build>` when Sparkle calls the pre-install delegate, and `updater_launch build=<build>` when an update-enabled app process starts its updater. The latter is once per normal process, not an assertion that Sparkle launched it or that it was the first-ever launch of that build. Use the earliest retained matching launch after a handoff, without assuming the app installed successfully from the handoff alone. Both builds must contain these markers for a paired timeline. Unified log timestamps and process IDs help narrow an existing privacy log search. No paths, URLs, protected files, settings or uploads are involved. Missing markers can reflect log retention, an older build or a path without a live delegate; neither marker proves privacy access state.

## Failures and Retries

`xcrun stapler staple` fetches Apple's ticket over the network, and it is
flaky on CI runners: on 2026-10-19 the release for build 158 died with
`NSURLErrorDomain -1005 "The network connection was lost"` against
`api.apple-cloudkit.com` and then `The staple and validate action failed!
Error 68`, even though **both notarizations had already been Accepted**.  The
run for the next merge was cancelled behind it, so the published feed stopped
at build 154 while main carried on, and an installed copy that could
self-update had nothing new to take.

Stapling is idempotent: the ticket was already issued, so the fetch can simply
be tried again.  `scripts/mac-release-build.sh` therefore staples through
`staple_with_retry` (five attempts, 30 seconds apart) for both the app and the
disk image, the same helper ContactLogo uses for the same flake.

A release that is still missing after a merge is worth re-running by hand:

```bash
gh workflow run mac-release.yml --ref main
```

## Info.plist Keys

`scripts/mac-release-build.sh` writes these into every staged bundle (local `xcodebuild` builds carry none of them, so a dev build never greets the owner with Sparkle's launch alert):

| Key | Value | Why |
|---|---|---|
| `SUFeedURL` | `https://github.com/Simple-With-Us/HogHunter/releases/latest/download/appcast.xml` | Always the newest release's appcast. |
| `SUPublicEDKey` | `8nQ6+N6opPFZYkZUgMtyvfbqZH92Kpw3haG/6trehuE=` | Verifies each archive.  Public, committed in the build script. |
| `SUEnableAutomaticChecks` | true | No "check automatically?" prompt. |
| `SUAutomaticallyUpdate` | true | Download and install without asking. |
| `SUAllowsAutomaticUpdates` | true | Silent installs are permitted. |
| `SUScheduledCheckInterval` | 3600 | Hourly checks. |
| `SUVerifyUpdateBeforeExtraction` | true | EdDSA check before unpacking. |

## Secrets

Names only; no value is ever printed:

- `MAC_CERT_P12_BASE64`, `MAC_CERT_PASSWORD` — the Developer ID Application certificate for team `CC8UTF7ATG`, in Fleet-OPS ("Fleet Secrets") `prod` at path `/mac-certs`, read at workflow runtime with `INFISICAL_MAC_CERTS_READ_TOKEN`, restricted to the selected Fleet-OPS project, `prod`, `/mac-certs`, read-only; same-named GitHub repository secrets as fallback.
- `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8` — the App Store Connect API key; `notarytool` signs in with it.  The required fetch uses `INFISICAL_ASC_READ_TOKEN`, restricted to Fleet-OPS `prod` `/asc`, read-only, with no repository-secret fallback.
- `SPARKLE_ED_PRIVATE_KEY` — the EdDSA private key (base64 of the 32-byte seed) that signs each update archive; in the HogHunter Infisical project (`prod` `/`), read with `INFISICAL_HOGHUNTER_READ_TOKEN`, same-named repository secret as fallback.  Generated 2026-10-14 for Hog Hunter; the matching public key is committed above.

With any of them missing the job still builds the bundle and verifies its signature, then skips publishing with a notice that names what is missing.

## Rollback

Rollback uses a new reviewed source revision that reverts the behavior and publishes a new shared counter.  Existing releases and tags stay intact; making an older counter latest would not offer an update to newer installed copies.
