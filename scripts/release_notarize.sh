#!/usr/bin/env bash
set -euo pipefail

# Build, Developer-ID sign (inside-out, SHA-1 pinned), notarize, staple, verify, and install Kabe.app.
# Secrets are NEVER stored in this repo; pass credentials via environment variables
# or a preconfigured `xcrun notarytool` keychain profile.
#
# Usage:
#   KABE_SIGN_SHA1="<40-char Developer ID SHA-1>" \
#   APPLE_NOTARY_PROFILE="kabe-notary" \
#   ./scripts/release_notarize.sh [--install] [--skip-notarize]

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED_DATA="/tmp/kabe-build-release"
OUT_APP="${DERIVED_DATA}/Build/Products/Release/Kabe.app"
NOTARY_ZIP="/tmp/Kabe-notarize.zip"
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

if [[ -z "${KABE_SIGN_SHA1:-}" ]]; then
  KABE_SIGN_SHA1="$(security find-identity -v -p codesigning | awk '/Developer ID Application:/ { print $2; exit }' || true)"
fi

if [[ -z "${KABE_SIGN_SHA1:-}" ]]; then
  echo "No Developer ID Application certificate found; falling back to ad-hoc signing (-)."
  KABE_SIGN_SHA1="-"
  SKIP_NOTARIZE=1
fi

echo "==> Generating Xcode project via xcodegen"
xcodegen generate

echo "==> Building Release Kabe.app"
xcodebuild \
  -project Kabe.xcodeproj \
  -scheme Kabe \
  -configuration Release \
  -derivedDataPath "$DERIVED_DATA" \
  build \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO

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

  NOTARY_CMD=(xcrun notarytool submit "$NOTARY_ZIP" --wait)
  if [[ -n "${APPLE_NOTARY_PROFILE:-${KABE_NOTARY_PROFILE:-}}" ]]; then
    NOTARY_CMD+=(--keychain-profile "${APPLE_NOTARY_PROFILE:-${KABE_NOTARY_PROFILE}}")
  elif [[ -n "${APPLE_API_KEY:-${KABE_API_KEY_PATH:-}}" && -n "${APPLE_API_KEY_ID:-${KABE_API_KEY_ID:-}}" && -n "${APPLE_API_ISSUER:-${KABE_API_ISSUER:-}}" ]]; then
    NOTARY_CMD+=(
      --key "${APPLE_API_KEY:-${KABE_API_KEY_PATH}}"
      --key-id "${APPLE_API_KEY_ID:-${KABE_API_KEY_ID}}"
      --issuer "${APPLE_API_ISSUER:-${KABE_API_ISSUER}}"
    )
  elif [[ -n "${KABE_APPLE_ID:-}" && -n "${KABE_TEAM_ID:-}" && -n "${KABE_APP_PASSWORD:-}" ]]; then
    NOTARY_CMD+=(--apple-id "$KABE_APPLE_ID" --team-id "$KABE_TEAM_ID" --password "$KABE_APP_PASSWORD")
  else
    echo "ERROR: Set APPLE_NOTARY_PROFILE or APPLE_API_KEY/APPLE_API_KEY_ID/APPLE_API_ISSUER (or pass --skip-notarize)." >&2
    rm -f "$NOTARY_ZIP"
    exit 1
  fi

  echo "==> Submitting to Apple Notary Service..."
  "${NOTARY_CMD[@]}"
  rm -f "$NOTARY_ZIP"

  echo "==> Stapling notarization ticket (with retry)"
  for attempt in 1 2 3; do
    if xcrun stapler staple "$OUT_APP"; then
      break
    fi
    if [[ "$attempt" -eq 3 ]]; then
      echo "ERROR: stapler failed after 3 attempts" >&2
      exit 1
    fi
    sleep 5
  done
  xcrun stapler validate "$OUT_APP"

  echo "==> Assessing Gatekeeper acceptance"
  spctl -a -vvv -t exec "$OUT_APP"
fi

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
