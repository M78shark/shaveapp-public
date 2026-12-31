#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

ID="${SHAVEAPP_SIGNING_IDENTITY:?Set SHAVEAPP_SIGNING_IDENTITY to 'Developer ID Application: Your Name (TEAMID)'}"
PROFILE="${SHAVEAPP_NOTARY_PROFILE:-shaveapp-notary}"

if [[ "$ID" != Developer\ ID\ Application:* ]]; then
    echo "Error: SHAVEAPP_SIGNING_IDENTITY must be a 'Developer ID Application: ...' identity for notarization." >&2
    exit 1
fi

echo "[1/5] Building & signing ShaveApp.app with Hardened Runtime + secure timestamp..."
SHAVEAPP_ENABLE_TIMESTAMP=1 SHAVEAPP_SIGNING_IDENTITY="$ID" bash package_dmg.sh

DMG_PATH="dist/ShaveApp.dmg"

echo "[2/5] Signing DMG..."
codesign --force --timestamp --sign "$ID" "$DMG_PATH"
codesign --verify --strict --verbose "$DMG_PATH"

echo "[3/5] Submitting DMG to Apple Notary Service (profile: $PROFILE)..."
xcrun notarytool submit "$DMG_PATH" --keychain-profile "$PROFILE" --wait

echo "[4/5] Stapling notarization ticket to DMG..."
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"

echo "[5/5] Verifying Gatekeeper assessment..."
spctl --assess --type open --context context:primary-signature --verbose "$DMG_PATH"

echo ""
echo "RELEASE_READY:"
echo "  DMG: $DMG_PATH"
shasum -a 256 "$DMG_PATH"
