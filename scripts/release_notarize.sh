#!/usr/bin/env bash
set -euo pipefail

# Build, Developer-ID sign, notarize, staple, verify, and install Kabe.app.
# Secrets are NEVER stored in this repo; pass credentials via environment variables
# or a preconfigured `xcrun notarytool` keychain profile.
#
# Usage:
#   KABE_SIGN_IDENTITY="Developer ID Application: ..." \
#   KABE_NOTARY_PROFILE="your-keychain-profile" \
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

if [[ -z "${KABE_SIGN_IDENTITY:-}" ]]; then
  KABE_SIGN_IDENTITY="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -n 1 || true)"
fi

if [[ -z "${KABE_SIGN_IDENTITY:-}" ]]; then
  echo "No Developer ID Application certificate found; falling back to ad-hoc signing (-)."
  KABE_SIGN_IDENTITY="-"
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

echo "==> Signing Kabe.app with: ${KABE_SIGN_IDENTITY}"
SIGN_ARGS=(
  --force
  --deep
  --options runtime
  --entitlements "$ENTITLEMENTS"
  --sign "$KABE_SIGN_IDENTITY"
)
if [[ "$KABE_SIGN_IDENTITY" != "-" ]]; then
  SIGN_ARGS+=(--timestamp)
fi
codesign "${SIGN_ARGS[@]}" "$OUT_APP"

echo "==> Verifying code signature"
codesign --verify --deep --strict --verbose=2 "$OUT_APP"

if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
  rm -f "$NOTARY_ZIP"
  echo "==> Archiving Kabe.app for Apple notarization"
  ditto -c -k --keepParent "$OUT_APP" "$NOTARY_ZIP"

  NOTARY_CMD=(xcrun notarytool submit "$NOTARY_ZIP" --wait)
  if [[ -n "${KABE_NOTARY_PROFILE:-}" ]]; then
    NOTARY_CMD+=(--keychain-profile "$KABE_NOTARY_PROFILE")
  elif [[ -n "${KABE_API_KEY_PATH:-}" && -n "${KABE_API_KEY_ID:-}" && -n "${KABE_API_ISSUER:-}" ]]; then
    NOTARY_CMD+=(--key "$KABE_API_KEY_PATH" --key-id "$KABE_API_KEY_ID" --issuer "$KABE_API_ISSUER")
  elif [[ -n "${KABE_APPLE_ID:-}" && -n "${KABE_TEAM_ID:-}" && -n "${KABE_APP_PASSWORD:-}" ]]; then
    NOTARY_CMD+=(--apple-id "$KABE_APPLE_ID" --team-id "$KABE_TEAM_ID" --password "$KABE_APP_PASSWORD")
  else
    echo "ERROR: Set KABE_NOTARY_PROFILE or KABE_API_KEY_PATH/ID/ISSUER or KABE_APPLE_ID/TEAM_ID/APP_PASSWORD (or pass --skip-notarize)." >&2
    rm -f "$NOTARY_ZIP"
    exit 1
  fi

  echo "==> Submitting to Apple Notary Service..."
  "${NOTARY_CMD[@]}"
  rm -f "$NOTARY_ZIP"

  echo "==> Stapling notarization ticket"
  xcrun stapler staple "$OUT_APP"
  xcrun stapler validate "$OUT_APP"

  echo "==> Assessing Gatekeeper acceptance"
  spctl --assess --type execute -vv "$OUT_APP"
fi

if [[ "$INSTALL_APP" -eq 1 ]]; then
  echo "==> Installing to ~/Applications/Kabe.app"
  mkdir -p "${HOME}/Applications"
  pkill -x Kabe 2>/dev/null || true
  rm -rf "${HOME}/Applications/Kabe.app"
  ditto "$OUT_APP" "${HOME}/Applications/Kabe.app"
  codesign --verify --deep --strict "${HOME}/Applications/Kabe.app"
fi

rm -rf Kabe.xcodeproj .kabe-cache
echo "==> Done: ${OUT_APP}"
