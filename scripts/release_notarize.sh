#!/usr/bin/env bash
set -euo pipefail

# Build, Developer-ID sign (inside-out, SHA-1 pinned), notarize, staple, verify,
# package a UDZO DMG (signed + notarized + stapled), emit a ZIP + SHA256SUMS,
# and optionally install Kabe.app.
# Secrets are NEVER stored in this repo; pass credentials via environment
# variables or a preconfigured `xcrun notarytool` keychain profile.
#
# Usage:
#   KABE_SIGN_SHA1="<40-char Developer ID SHA-1>" \
#   APPLE_NOTARY_PROFILE="kabe-notary" \
#   ./scripts/release_notarize.sh [--install] [--skip-notarize]
#
#   KABE_VERSION="0.1.0"  overrides CFBundleShortVersionString / MARKETING_VERSION
#   KABE_BUILD="1"        overrides CFBundleVersion / CURRENT_PROJECT_VERSION
#
# Without --skip-notarize the script is fail-closed: a missing Developer ID
# certificate or missing notarization credentials aborts the run.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED_DATA="${KABE_DERIVED_DATA:-/tmp/kabe-build-release}"
OUT_APP="${DERIVED_DATA}/Build/Products/Release/Kabe.app"
DIST_DIR="${KABE_DIST_DIR:-${REPO_ROOT}/dist}"
NOTARY_ZIP="${DERIVED_DATA}/Kabe-notarize.zip"
DMG_STAGING="${DERIVED_DATA}/dmg-staging"
DMG_RW="${DERIVED_DATA}/kabe-rw.dmg"
ENTITLEMENTS="${REPO_ROOT}/Resources/Kabe.entitlements"
INSTALL_APP=0
SKIP_NOTARIZE=0

for arg in "$@"; do
  case "$arg" in
    --install) INSTALL_APP=1 ;;
    --skip-notarize) SKIP_NOTARIZE=1 ;;
    *) echo "Unknown argument: $arg" >&2; exit 2 ;;
  esac
done

cd "$REPO_ROOT"
mkdir -p "$DIST_DIR"

# version.json is the single source of truth; project.yml and KabeVersion.swift
# are synced from it via scripts/version.sh (run `version.sh check` to verify).
json_field() {
  sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p" "${REPO_ROOT}/version.json" | head -1
}
KABE_VERSION="${KABE_VERSION:-$(json_field version)}"
KABE_BUILD="${KABE_BUILD:-$(json_field build)}"
if [[ -z "$KABE_VERSION" || -z "$KABE_BUILD" ]]; then
  echo "ERROR: could not read version/build from version.json (set KABE_VERSION/KABE_BUILD to override)." >&2
  exit 1
fi
echo "==> Release version ${KABE_VERSION} (${KABE_BUILD})"

cleanup() {
  if mount | grep -q "on /Volumes/Kabe "; then
    hdiutil detach /Volumes/Kabe -force >/dev/null 2>&1 || true
  fi
  rm -rf "$DMG_STAGING" "$DMG_RW" "$NOTARY_ZIP"
}
trap cleanup EXIT

if [[ -z "${KABE_SIGN_SHA1:-}" ]]; then
  KABE_SIGN_SHA1="$(security find-identity -v -p codesigning | awk '/Developer ID Application:/ { print $2; exit }' || true)"
fi

if [[ -z "${KABE_SIGN_SHA1:-}" ]]; then
  if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
    echo "ERROR: no Developer ID Application certificate found; refusing an unsigned/notarized release (use --skip-notarize for a local dry run)." >&2
    exit 1
  fi
  echo "No Developer ID Application certificate found; falling back to ad-hoc signing (-)."
  KABE_SIGN_SHA1="-"
fi

NOTARY_ARGS=()
resolve_notary_auth() {
  if [[ -n "${APPLE_NOTARY_PROFILE:-${KABE_NOTARY_PROFILE:-}}" ]]; then
    NOTARY_ARGS=(--keychain-profile "${APPLE_NOTARY_PROFILE:-${KABE_NOTARY_PROFILE}}")
  elif [[ -n "${APPLE_API_KEY:-${KABE_API_KEY_PATH:-}}" && -n "${APPLE_API_KEY_ID:-${KABE_API_KEY_ID:-}}" && -n "${APPLE_API_ISSUER:-${KABE_API_ISSUER:-}}" ]]; then
    NOTARY_ARGS=(--key "${APPLE_API_KEY:-${KABE_API_KEY_PATH}}" --key-id "${APPLE_API_KEY_ID:-${KABE_API_KEY_ID}}" --issuer "${APPLE_API_ISSUER:-${KABE_API_ISSUER}}")
  elif [[ -n "${KABE_APPLE_ID:-}" && -n "${KABE_TEAM_ID:-}" && -n "${KABE_APP_PASSWORD:-}" ]]; then
    NOTARY_ARGS=(--apple-id "$KABE_APPLE_ID" --team-id "$KABE_TEAM_ID" --password "$KABE_APP_PASSWORD")
  else
    return 1
  fi
}

if [[ "$SKIP_NOTARIZE" -eq 0 ]] && ! resolve_notary_auth; then
  echo "ERROR: set APPLE_NOTARY_PROFILE, APPLE_API_KEY+APPLE_API_KEY_ID+APPLE_API_ISSUER, or KABE_APPLE_ID+KABE_TEAM_ID+KABE_APP_PASSWORD (or pass --skip-notarize)." >&2
  exit 1
fi

notarize_and_staple() {
  local target="$1" submission="$2"
  echo "==> Submitting ${submission} to Apple Notary Service..."
  xcrun notarytool submit "$submission" --wait "${NOTARY_ARGS[@]}"
  [[ "$submission" != "$target" ]] && rm -f "$submission"
  echo "==> Stapling notarization ticket to ${target} (with retry)"
  local attempt
  for attempt in 1 2 3; do
    if xcrun stapler staple "$target"; then break; fi
    if [[ "$attempt" -eq 3 ]]; then
      echo "ERROR: stapler failed on ${target} after 3 attempts" >&2
      exit 1
    fi
    sleep 5
  done
  xcrun stapler validate "$target"
}

echo "==> Generating Xcode project via xcodegen"
xcodegen generate

echo "==> Building Release Kabe.app"
xcodebuild \
  -project Kabe.xcodeproj \
  -scheme Kabe \
  -configuration Release \
  -derivedDataPath "$DERIVED_DATA" \
  build \
  MARKETING_VERSION="$KABE_VERSION" \
  CURRENT_PROJECT_VERSION="$KABE_BUILD" \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO

# Fail-closed: the generated Info.plist files must already carry the exact
# version.json values (project.yml is synced by scripts/version.sh; if the
# literals drifted, refuse to sign rather than silently rewrite).
for PLIST in "${OUT_APP}/Contents/Info.plist" "${OUT_APP}/Contents/Resources/KabeScreenSaver.saver/Contents/Info.plist"; do
  [[ -f "$PLIST" ]] || { echo "ERROR: missing ${PLIST}" >&2; exit 1; }
  ACTUAL_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")"
  ACTUAL_BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PLIST")"
  if [[ "$ACTUAL_VERSION" != "$KABE_VERSION" || "$ACTUAL_BUILD" != "$KABE_BUILD" ]]; then
    echo "ERROR: ${PLIST} reports ${ACTUAL_VERSION} (${ACTUAL_BUILD}), expected ${KABE_VERSION} (${KABE_BUILD}) — run scripts/version.sh check" >&2
    exit 1
  fi
done
echo "==> Info.plist versions verified: ${KABE_VERSION} (${KABE_BUILD})"

echo "==> Signing Kabe.app inside-out with pinned identity: ${KABE_SIGN_SHA1}"
COMMON_SIGN_ARGS=(--force --options runtime --sign "$KABE_SIGN_SHA1")
if [[ "$KABE_SIGN_SHA1" != "-" ]]; then
  COMMON_SIGN_ARGS+=(--timestamp)
fi

# 1. Sign any nested Mach-O libraries/frameworks first (never rely on --deep for final .app)
if [[ -d "${OUT_APP}/Contents/Frameworks" ]]; then
  find "${OUT_APP}/Contents/Frameworks" -type f \( -name "*.dylib" -o -perm -111 \) -print0 | while IFS= read -r -d '' bin; do
    codesign "${COMMON_SIGN_ARGS[@]}" "$bin"
  done
fi

# 1b. Sign embedded KabeScreenSaver.saver inside-out before signing the outer app bundle
SAVER_BUNDLE="${OUT_APP}/Contents/Resources/KabeScreenSaver.saver"
SAVER_ENTITLEMENTS="${REPO_ROOT}/Resources/KabeScreenSaver.entitlements"
if [[ -d "$SAVER_BUNDLE" ]]; then
  echo "==> Signing embedded KabeScreenSaver.saver"
  if [[ -d "${SAVER_BUNDLE}/Contents/Frameworks" ]]; then
    find "${SAVER_BUNDLE}/Contents/Frameworks" -type f \( -name "*.dylib" -o -perm -111 \) -print0 | while IFS= read -r -d '' bin; do
      codesign "${COMMON_SIGN_ARGS[@]}" "$bin"
    done
  fi
  codesign "${COMMON_SIGN_ARGS[@]}" --entitlements "$SAVER_ENTITLEMENTS" "$SAVER_BUNDLE"
fi

# 2. Sign outer app bundle with Hardened Runtime entitlements
codesign "${COMMON_SIGN_ARGS[@]}" --entitlements "$ENTITLEMENTS" "$OUT_APP"

echo "==> Verifying code signature & Hardened Runtime invariants"
codesign --verify --deep --strict --verbose=2 "$OUT_APP"
SIGN_INFO="$(codesign -dv --verbose=2 "$OUT_APP" 2>&1)"
echo "$SIGN_INFO" | grep -E "Identifier=|TeamIdentifier=|Authority=|flags=" || true

ENT_DUMP="$(codesign -d --entitlements - "$OUT_APP" 2>&1 || true)"
if echo "$ENT_DUMP" | grep -q "com.apple.security.get-task-allow"; then
  echo "ERROR: get-task-allow must not be present in release entitlements (Apple notarization rejects it)." >&2
  exit 1
fi

if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
  rm -f "$NOTARY_ZIP"
  echo "==> Archiving Kabe.app for Apple notarization"
  ditto -c -k --sequesterRsrc --keepParent "$OUT_APP" "$NOTARY_ZIP"
  notarize_and_staple "$OUT_APP" "$NOTARY_ZIP"
  echo "==> Assessing Gatekeeper acceptance"
  spctl -a -vvv -t exec "$OUT_APP"
fi

DMG_PATH="${DIST_DIR}/Kabe-${KABE_VERSION}-arm64.dmg"
ZIP_PATH="${DIST_DIR}/Kabe-${KABE_VERSION}-arm64.zip"

echo "==> Building DMG around the signed app (pure hdiutil, no create-dmg)"
if [[ -d /Volumes/Kabe ]]; then
  hdiutil detach /Volumes/Kabe -force >/dev/null 2>&1 || true
fi
rm -rf "$DMG_STAGING" "$DMG_RW" "$DMG_PATH"
mkdir -p "$DMG_STAGING"
ditto "$OUT_APP" "$DMG_STAGING/Kabe.app"
ln -s /Applications "$DMG_STAGING/Applications"
sync

created=""
for attempt in 1 2 3 4 5; do
  if [[ -d /Volumes/Kabe ]]; then hdiutil detach /Volumes/Kabe -force >/dev/null 2>&1 || true; fi
  rm -f "$DMG_RW"
  if hdiutil create -volname Kabe -srcfolder "$DMG_STAGING" -ov -format UDRW "$DMG_RW"; then
    created=1; break
  fi
  echo "make-dmg: hdiutil create failed (attempt ${attempt}/5), retrying..." >&2
  sleep $((attempt * 2))
done
[[ -n "$created" ]]
rm -rf "$DMG_STAGING"

MOUNT_DIR="$(hdiutil attach -readwrite -noverify -noautoopen "$DMG_RW" | awk '/\/Volumes\// {print substr($0, index($0, "/Volumes/"))}')"
[[ -n "$MOUNT_DIR" && -d "$MOUNT_DIR" ]] || { echo "ERROR: hdiutil attach did not produce a mount point" >&2; exit 1; }
if ! osascript <<'EOF' 2>/dev/null
tell application "Finder"
  tell disk "Kabe"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 160, 860, 608}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 104
    set text size of viewOptions to 13
    set position of item "Kabe.app" of container window to {162, 204}
    set position of item "Applications" of container window to {468, 206}
    close
    open
    update without registering applications
    delay 1
    close
  end tell
end tell
EOF
then
  echo "make-dmg: Finder window layout skipped (headless session)" >&2
fi
rm -rf "$MOUNT_DIR/.fseventsd" 2>/dev/null || true
sync
detached=""
for _ in 1 2 3 4 5; do
  if hdiutil detach "$MOUNT_DIR" -force; then detached=1; break; fi
  sleep 2
done
[[ -n "$detached" ]]
converted=""
for attempt in 1 2 3 4 5; do
  rm -f "$DMG_PATH"
  if hdiutil convert "$DMG_RW" -format UDZO -imagekey zlib-level=9 -ov -o "$DMG_PATH"; then
    converted=1; break
  fi
  echo "make-dmg: hdiutil convert failed (attempt ${attempt}/5), retrying..." >&2
  sleep $((attempt * 2))
done
[[ -n "$converted" ]]
rm -f "$DMG_RW"

if [[ "$KABE_SIGN_SHA1" != "-" ]]; then
  echo "==> Signing DMG with pinned identity: ${KABE_SIGN_SHA1}"
  codesign --force --sign "$KABE_SIGN_SHA1" --timestamp "$DMG_PATH"
fi

if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
  notarize_and_staple "$DMG_PATH" "$DMG_PATH"
  echo "==> Assessing DMG Gatekeeper acceptance"
  spctl --assess --type open --context context:primary-signature -vv "$DMG_PATH"
fi

echo "==> Packaging ZIP archive and checksums"
rm -f "$ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$OUT_APP" "$ZIP_PATH"
(cd "$DIST_DIR" && shasum -a 256 "$(basename "$DMG_PATH")" "$(basename "$ZIP_PATH")" > SHA256SUMS.txt)
cat "${DIST_DIR}/SHA256SUMS.txt"

if [[ "$INSTALL_APP" -eq 1 ]]; then
  INSTALL_TARGET="${KABE_INSTALL_APP:-/Applications/Kabe.app}"
  echo "==> Installing to ${INSTALL_TARGET}"
  mkdir -p "$(dirname "$INSTALL_TARGET")"
  pkill -x Kabe 2>/dev/null || true
  rm -rf "$INSTALL_TARGET"
  if [[ "$INSTALL_TARGET" != "${HOME}/Applications/Kabe.app" ]]; then
    rm -rf "${HOME}/Applications/Kabe.app"
  fi
  ditto "$OUT_APP" "$INSTALL_TARGET"
  codesign --verify --deep --strict "$INSTALL_TARGET"
fi

rm -rf Kabe.xcodeproj .kabe-cache
echo "==> Done: ${OUT_APP}"
echo "==> Artifacts: ${DMG_PATH} ${ZIP_PATH} ${DIST_DIR}/SHA256SUMS.txt"
