#!/usr/bin/env bash
# Builds, signs, notarizes and packages the Hog Hunter Mac app for Sparkle 2
# self-update.  See docs/AUTO-UPDATE.md (the fleet pattern piloted by CodeCaps).
#
#   scripts/mac-release-build.sh --build-only   stage dist/HogHunter.app and stop
#   scripts/mac-release-build.sh --release      --build-only, then notarize and
#                                               staple the app, rebuild the zip
#                                               from the stapled bundle, build,
#                                               sign, notarize and staple
#                                               dist/HogHunter.dmg.
#                                               Both artifacts get a .sha256.
#
# Signing: $HOGHUNTER_CODESIGN_IDENTITY when set, otherwise the first
# "Developer ID Application:" identity in the codesigning keychain.  The
# workflow imports the team certificate into a throwaway keychain first.
# HOGHUNTER_ALLOW_ADHOC_VALIDATION=1 is allowed only with --build-only; it
# verifies bundle structure but an ad-hoc signature proves nothing about the
# Developer ID team.
#
# Versions: marketing stays 0.1.0; the official workflow supplies one shared
# Central-time start timestamp checked against complete ASC and Sparkle floors.
# A nonpublishing local build uses its current Central-time build start stamp.
#
# Auto-update: a staged bundle always carries the Sparkle feed and public key
# in its Info.plist (SUFeedURL, SUPublicEDKey, automatic checks/install, hourly
# interval).  Local `xcodebuild` builds carry none of that: AutoUpdateAvailability
# keeps Sparkle switched off there instead of raising a launch-time alert.
# Override the feed for a local rehearsal with HOGHUNTER_SPARKLE_FEED_URL, or
# turn updates off for a staged build with HOGHUNTER_SPARKLE_FEED_URL= (empty).
# The public key is not a secret; its private half lives in the HogHunter
# Infisical project (prod, SPARKLE_ED_PRIVATE_KEY) and signs each archive in CI.
set -euo pipefail

MODE="${1:---build-only}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN_BUILD_STAMP="$(bash "$ROOT_DIR/scripts/build-run-stamp.sh")"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME="Hog Hunter"
EXECUTABLE_NAME="HogHunter"
APP_BUNDLE="$DIST_DIR/HogHunter.app"
APP_CONTENTS="$APP_BUNDLE/Contents"
APP_FRAMEWORKS="$APP_CONTENTS/Frameworks"
INFO_PLIST="$APP_CONTENTS/Info.plist"
ZIP_FILE="$DIST_DIR/HogHunter.zip"
DMG_FILE="$DIST_DIR/HogHunter.dmg"
ENTITLEMENTS="$ROOT_DIR/HogHunter.entitlements"
WIDGET_ENTITLEMENTS="$ROOT_DIR/macos/Widgets/CloudWidgets.entitlements"

# --- Auto-update (Sparkle 2) -------------------------------------------------
SPARKLE_FEED_URL_DEFAULT="https://github.com/Simple-With-Us/HogHunter/releases/latest/download/appcast.xml"
SPARKLE_PUBLIC_ED_KEY="${HOGHUNTER_SPARKLE_PUBLIC_KEY:-8nQ6+N6opPFZYkZUgMtyvfbqZH92Kpw3haG/6trehuE=}"
SPARKLE_CHECK_INTERVAL="${HOGHUNTER_SPARKLE_CHECK_INTERVAL:-3600}"

# notarytool signs in with an App Store Connect API key when all three of
# NOTARY_KEY_PATH, NOTARY_KEY_ID and NOTARY_ISSUER_ID are set (that is how CI
# does it).
NOTARY_AUTH=()
if [[ -n "${NOTARY_KEY_PATH:-}" && -n "${NOTARY_KEY_ID:-}" && -n "${NOTARY_ISSUER_ID:-}" ]]; then
  NOTARY_AUTH=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
fi

usage() {
  cat >&2 <<'USAGE'
usage: scripts/mac-release-build.sh [--build-only | --release]

  --build-only   xcodegen + xcodebuild an Apple Silicon Release bundle into dist/,
                 sign it (Developer ID, hardened runtime, secure timestamp),
                 write the Sparkle Info.plist keys, and verify the signature.
                 With HOGHUNTER_ALLOW_ADHOC_VALIDATION=1 the bundle is signed
                 ad-hoc instead, which only proves its structure.
  --release      --build-only, then notarize the zip, staple the app, run
                 spctl --assess on it, rebuild the zip from the stapled
                 bundle, and build, sign, notarize and staple the dmg.
USAGE
}

# codesign blocks on a Keychain key-access panel when this shell has never been
# authorized to use the signing key, and a build must never hang behind a panel
# nobody is watching.  Thirty seconds, then it fails.  A killed process reports
# 128 plus its signal, and `alarm` raises SIGALRM (14).
WATCHDOG_STATUS=142
codesign_bounded() {
  /usr/bin/perl -e 'alarm 30; exec @ARGV' /usr/bin/codesign "$@"
}

# Selects the production team's certificate (the Team ID check-mac-identity.sh pins),
# so another team's Developer ID in the keychain is never picked up.
resolve_codesign_identity() {
  if [[ -n "${HOGHUNTER_CODESIGN_IDENTITY:-}" ]]; then
    printf '%s\n' "$HOGHUNTER_CODESIGN_IDENTITY"
    return 0
  fi
  /usr/bin/security find-identity -v -p codesigning 2>/dev/null \
    | /usr/bin/sed -n 's/^.*"\(Developer ID Application:[^"]*(CC8UTF7ATG)\)".*$/\1/p' \
    | /usr/bin/head -n 1
}

short_version() {
  /usr/bin/awk '/MARKETING_VERSION:/ { gsub(/"/, "", $2); print $2; exit }' "$ROOT_DIR/project.yml"
}

bundle_version() {
  local build="${HOGHUNTER_BUILD_NUMBER:-}"
  if [[ -z "$build" ]]; then
    build="$RUN_BUILD_STAMP"
  fi
  if [[ ! "$build" =~ ^[1-9][0-9]{11}$ ]]; then
    echo "error: release build must be YYYYMMDDHHMM Central time." >&2
    return 1
  fi
  if [[ "$MODE" == "--release" && -z "${HOGHUNTER_BUILD_NUMBER:-}" ]]; then
    echo "error: publishing requires the workflow's timestamp build plan." >&2
    return 1
  fi
  printf '%s\n' "$build"
}

# Info.plist entries for Sparkle.  Updates are checked hourly, then downloaded
# and installed without asking (AppUpdater installs the moment Hog Hunter is
# not frontmost).  An archive must pass its EdDSA check before it is even
# unpacked.  HOGHUNTER_SPARKLE_FEED_URL= (set but empty) turns updates off.
write_sparkle_plist_entries() {
  local feed
  if [[ -n "${HOGHUNTER_SPARKLE_FEED_URL+set}" ]]; then
    feed="$HOGHUNTER_SPARKLE_FEED_URL"
  else
    feed="$SPARKLE_FEED_URL_DEFAULT"
  fi
  [[ -n "$feed" ]] || { echo "Sparkle updates disabled for this build."; return 0; }
  /usr/libexec/PlistBuddy -c "Set :SUFeedURL $feed" "$INFO_PLIST" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :SUFeedURL string $feed" "$INFO_PLIST"
  /usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $SPARKLE_PUBLIC_ED_KEY" "$INFO_PLIST" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $SPARKLE_PUBLIC_ED_KEY" "$INFO_PLIST"
  for key in SUEnableAutomaticChecks SUAutomaticallyUpdate SUAllowsAutomaticUpdates SUVerifyUpdateBeforeExtraction; do
    /usr/libexec/PlistBuddy -c "Set :$key true" "$INFO_PLIST" 2>/dev/null \
      || /usr/libexec/PlistBuddy -c "Add :$key bool true" "$INFO_PLIST"
  done
  /usr/libexec/PlistBuddy -c "Set :SUScheduledCheckInterval $SPARKLE_CHECK_INTERVAL" "$INFO_PLIST" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :SUScheduledCheckInterval integer $SPARKLE_CHECK_INTERVAL" "$INFO_PLIST"
  echo "Sparkle feed: $feed"
}

write_versions() {
  local short build
  build="$(bundle_version)"
  short="0.1.0"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $short" "$INFO_PLIST"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build" "$INFO_PLIST"
  echo "version $short (build $build)"
}

# Xcode embeds SPM dynamic frameworks itself, but a release must never ship
# without Sparkle: the app would crash at launch looking for it.
assert_sparkle_embedded() {
  [[ -d "$APP_FRAMEWORKS/Sparkle.framework" ]] || {
    echo "error: Sparkle.framework was not embedded in $APP_BUNDLE." >&2
    exit 1
  }
  if ! /usr/bin/otool -l "$APP_CONTENTS/MacOS/$EXECUTABLE_NAME" \
      | /usr/bin/grep -q '@executable_path/../Frameworks'; then
    /usr/bin/install_name_tool -add_rpath "@executable_path/../Frameworks" \
      "$APP_CONTENTS/MacOS/$EXECUTABLE_NAME"
  fi
  echo "Sparkle.framework embedded"
}

# Nested code is signed before the bundle that contains it.  That is what
# replaces --deep, which re-signs everything inside with the outer bundle's
# options and which Apple has deprecated for exactly that reason.
nested_code_paths() {
  /usr/bin/find "$APP_CONTENTS" \
    \( -name '*.framework' -o -name '*.bundle' -o -name '*.appex' -o -name '*.dylib' \) \
    -prune -print 2>/dev/null | /usr/bin/sort -r
}

# Helpers that live inside a framework (Sparkle's Installer.xpc and
# Downloader.xpc, and the bare Autoupdate executable) are signed before the
# framework that holds them, which is the order Sparkle's own code-signing
# guide gives.  Entitlements are preserved because Downloader.xpc carries its
# own.
framework_helper_paths() {
  local framework name
  for framework in "$APP_FRAMEWORKS"/*.framework; do
    [[ -d "$framework" ]] || continue
    name="$(basename "$framework" .framework)"
    /usr/bin/find "$framework/Versions" -mindepth 3 -maxdepth 3 -path '*/XPCServices/*.xpc' -type d 2>/dev/null
    /usr/bin/find "$framework/Versions" -mindepth 2 -maxdepth 2 -name '*.app' -type d 2>/dev/null
    /usr/bin/find "$framework/Versions" -mindepth 2 -maxdepth 2 -type f -perm -u+x ! -name "$name" 2>/dev/null
  done
}

sign_with_identity() {
  local identity="$1" target status
  local sign_opts=(--options runtime --timestamp)
  while IFS= read -r target; do
    [[ -n "$target" ]] || continue
    codesign_bounded --force ${sign_opts[@]+"${sign_opts[@]}"} \
      --preserve-metadata=entitlements --sign "$identity" "$target" || return 1
  done < <(framework_helper_paths)
  while IFS= read -r target; do
    [[ -n "$target" ]] || continue
    if [[ "$target" == "$APP_CONTENTS/PlugIns/HogHunterMacWidgets.appex" ]]; then
      codesign_bounded --force ${sign_opts[@]+"${sign_opts[@]}"} \
        --entitlements "$WIDGET_ENTITLEMENTS" --sign "$identity" "$target" || return 1
      continue
    fi
    codesign_bounded --force ${sign_opts[@]+"${sign_opts[@]}"} --sign "$identity" "$target" && continue
    status=$?
    [[ "$status" != "$WATCHDOG_STATUS" ]] || return 1
    echo "note: not separately signable, sealed as a resource instead: $target"
  done < <(nested_code_paths)
  codesign_bounded --force ${sign_opts[@]+"${sign_opts[@]}"} \
    --entitlements "$ENTITLEMENTS" --sign "$identity" "$APP_BUNDLE" || return 1
}

verify_app_signature() {
  if ! /usr/bin/codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"; then
    echo "error: codesign --verify --deep --strict failed for $APP_BUNDLE" >&2
    exit 1
  fi
}

build_and_stage() {
  command -v xcodegen >/dev/null 2>&1 || { echo "error: xcodegen is required" >&2; exit 1; }
  (cd "$ROOT_DIR" && xcodegen generate)
  local derived="$ROOT_DIR/build-release"
  rm -rf "$APP_BUNDLE" "$derived"
  local sentry_args=()
  [[ -n "${SENTRY_DSN:-}" ]] && sentry_args=(SENTRY_DSN="$SENTRY_DSN")
  /usr/bin/xcodebuild -project "$ROOT_DIR/HogHunter.xcodeproj" \
    -scheme HogHunter -configuration Release \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$derived" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
    CODE_SIGN_STYLE=Manual CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
    ${sentry_args[@]+"${sentry_args[@]}"} \
    build
  local product="$derived/Build/Products/Release/HogHunter.app"
  [[ -d "$product" ]] || { echo "error: built app not found at $product" >&2; exit 1; }
  mkdir -p "$DIST_DIR"
  /usr/bin/ditto "$product" "$APP_BUNDLE"
  local archs
  archs="$(/usr/bin/lipo -archs "$APP_CONTENTS/MacOS/$EXECUTABLE_NAME")"
  echo "architectures: $archs"
  [[ "$archs" == arm64 ]] || { echo "error: expected arm64-only Mac release, got: $archs" >&2; exit 1; }
  assert_sparkle_embedded
  [[ -x "$APP_CONTENTS/PlugIns/HogHunterMacWidgets.appex/Contents/MacOS/HogHunterMacWidgets" ]] || {
    echo "error: Mac cloud widget extension was not embedded." >&2
    exit 1
  }
  write_versions
  write_sparkle_plist_entries
}

sign_app_bundle() {
  local identity
  identity="$(resolve_codesign_identity)"
  if [[ -n "$identity" ]]; then
    if sign_with_identity "$identity"; then
      echo "signed with $identity"
      verify_app_signature
      # A release that changes identity would cost every user every privacy
      # grant on update, so it is refused before notarization, not after.
      "$ROOT_DIR/scripts/check-mac-identity.sh" --identity-only "$APP_BUNDLE"
      return 0
    fi
    echo "error: signing with '$identity' failed or timed out." >&2
    exit 1
  fi
  if [[ "$MODE" == "--build-only" && "${HOGHUNTER_ALLOW_ADHOC_VALIDATION:-}" == "1" ]]; then
    if sign_with_identity "-"; then
      echo "signed ad-hoc for build-only structural validation"
      verify_app_signature
      echo "Team identity: UNVERIFIED (ad-hoc signature has no Developer Team ID)."
      return 0
    fi
    echo "error: ad-hoc structural validation signing failed." >&2
    exit 1
  fi
  echo "error: no Developer ID Application identity is available." >&2
  exit 1
}

sha_of() {
  /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}'
}

write_sha_file() {
  local file="$1" sha
  sha="$(sha_of "$file")"
  echo "$sha  $(basename "$file")" > "$file.sha256"
  echo "$sha"
}

# ditto is what Apple's own notarization documentation uses.  It keeps the
# bundle's symlinks and extended attributes, which a plain zip does not, and a
# mangled bundle is rejected before it is even examined.
write_zip() {
  rm -f "$ZIP_FILE"
  /usr/bin/ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_FILE"
  write_sha_file "$ZIP_FILE" >/dev/null
}

# Submits one file and refuses to continue unless Apple accepted it.  A
# rejection is printed in full, because the log is the only thing that says
# which of the hundred notarization rules was broken.
notarize_file() {
  local file="$1" response submission status
  echo "Submitting $(basename "$file") to Apple for notarization.  This takes a few minutes."
  if [[ "${#NOTARY_AUTH[@]}" -eq 0 ]]; then
    echo "error: no notarization credentials (NOTARY_KEY_PATH, NOTARY_KEY_ID, NOTARY_ISSUER_ID)." >&2
    exit 1
  fi
  if ! response="$(xcrun notarytool submit "$file" ${NOTARY_AUTH[@]+"${NOTARY_AUTH[@]}"} --wait --output-format json 2>/dev/null)"; then
    echo "notarization could not be submitted for $(basename "$file")." >&2
    echo "check NOTARY_KEY_PATH, NOTARY_KEY_ID and NOTARY_ISSUER_ID (an App Store Connect API key)." >&2
    exit 1
  fi
  submission="$(printf '%s' "$response" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin).get("id",""))')"
  status="$(printf '%s' "$response" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))')"
  echo "notarization id:     $submission"
  echo "notarization status: $status"
  if [[ "$status" != "Accepted" ]]; then
    echo "notarization was not accepted for $(basename "$file").  Apple's log follows." >&2
    xcrun notarytool log "$submission" ${NOTARY_AUTH[@]+"${NOTARY_AUTH[@]}"} >&2 || true
    exit 1
  fi
}

# A dmg is what a person who is handed a link expects to double-click, and the
# Applications symlink beside the app is the drag-to-install gesture everyone
# already knows.
build_dmg() {
  local staging="$DIST_DIR/dmg-staging" identity
  rm -rf "$staging"
  mkdir -p "$staging"
  cp -R "$APP_BUNDLE" "$staging/HogHunter.app"
  ln -s /Applications "$staging/Applications"
  rm -f "$DMG_FILE"
  /usr/bin/hdiutil create -volname "Hog Hunter" -srcfolder "$staging" -ov -format UDZO "$DMG_FILE"
  rm -rf "$staging"
  identity="$(resolve_codesign_identity)"
  [[ -n "$identity" ]] || { echo "error: no Developer ID Application identity to sign the disk image." >&2; exit 1; }
  codesign_bounded --force --timestamp --sign "$identity" "$DMG_FILE"
  echo "signed $DMG_FILE with $identity"
}

package_dist() {
  build_and_stage
  sign_app_bundle
  write_zip
  echo "Packaged: $ZIP_FILE"
  echo "SHA-256:  $(sha_of "$ZIP_FILE")"
}

# Stapling is Apple's ticket fetch over the network, and it is flaky on CI
# runners: NSURLErrorDomain -1005 ("The network connection was lost") against
# api.apple-cloudkit.com killed a release whose notarizations were both
# Accepted, and the run for the next merge was cancelled behind it, so the
# published feed stopped moving.  Stapling is idempotent, so a ticket that was
# already issued can simply be fetched again.  Five attempts, 30 seconds apart:
# the same helper ContactLogo uses for the same flake.
staple_with_retry() {
  local target="$1" attempt
  for attempt in 1 2 3 4 5; do
    if /usr/bin/xcrun stapler staple "$target"; then
      return 0
    fi
    if [[ "$attempt" -lt 5 ]]; then
      echo "warning: stapling $target failed (attempt $attempt/5); retrying in 30s." >&2
      sleep 30
    fi
  done
  echo "error: stapling $target failed after 5 attempts." >&2
  return 1
}

release_dist() {
  package_dist
  notarize_file "$ZIP_FILE"
  # Stapling writes Apple's ticket into the bundle, which is what lets a Mac
  # that is offline, or behind a firewall, still open it without a warning.
  staple_with_retry "$APP_BUNDLE"
  # What a downloaded copy will face: Gatekeeper must accept the stapled app.
  /usr/sbin/spctl --assess --type execute -vv "$APP_BUNDLE"
  # The zip that was submitted holds the unstapled bundle, so it is rebuilt
  # from the stapled one.  Whoever downloads the zip gets the ticket too.
  write_zip
  python3 "$ROOT_DIR/scripts/check-mac-update-archive.py" "$ZIP_FILE"
  build_dmg
  notarize_file "$DMG_FILE"
  staple_with_retry "$DMG_FILE"
  /usr/sbin/spctl --assess --type open --context context:primary-signature -vv "$DMG_FILE"
  local zip_sha dmg_sha
  zip_sha="$(write_sha_file "$ZIP_FILE")"
  dmg_sha="$(write_sha_file "$DMG_FILE")"
  echo
  echo "Release artifacts in $DIST_DIR"
  echo "  HogHunter.zip  $zip_sha"
  echo "  HogHunter.dmg  $dmg_sha"
  echo "  version $(short_version) (build $(bundle_version))"
}

case "$MODE" in
  --build-only|build-only)
    build_and_stage
    sign_app_bundle
    ;;
  --release|release)
    release_dist
    ;;
  --help|-h|help)
    usage
    ;;
  *)
    usage
    exit 2
    ;;
esac
