#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

# Accept either a pre-built ShaveApp.app path as $1, or build a fresh one using SHAVEAPP_SIGNING_IDENTITY.
if [ "${1:-}" != "" ]; then
    APP="$1"
    if [ ! -d "$APP" ]; then
        echo "Error: app bundle not found: $APP" >&2
        exit 1
    fi
else
    ID="${SHAVEAPP_SIGNING_IDENTITY:?Set SHAVEAPP_SIGNING_IDENTITY to a local or Developer ID signing identity}"
    OUT="$(SHAVEAPP_SIGNING_IDENTITY="$ID" bash build_shaveapp.sh)"
    echo "$OUT"
    BINARY_PATH="$(printf '%s\n' "$OUT" | awk '/Contents\/MacOS\/ShaveApp$/ {print $2}' | tail -n 1)"
    if [ -z "$BINARY_PATH" ]; then
        echo "Error: could not determine built ShaveApp.app path" >&2
        exit 1
    fi
    APP="$(dirname "$(dirname "$(dirname "$BINARY_PATH")")")"
fi

DIST_DIR="dist"
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/shaveapp-dmg.XXXXXXXX")"
RW_DMG="$(mktemp "${TMPDIR:-/tmp}/shaveapp-rw.XXXXXXXX.dmg")"
trap 'rm -rf "$STAGE_DIR" "$RW_DMG"' EXIT

mkdir -p "$DIST_DIR"
rm -rf "$DIST_DIR/ShaveApp.app"

# Stage drag-and-drop DMG contents
VOL_NAME="ShaveApp"
ditto "$APP" "$STAGE_DIR/ShaveApp.app"
ln -s /Applications "$STAGE_DIR/Applications"
if [ -f "docs/manual.html" ]; then
    cp "docs/manual.html" "$STAGE_DIR/ShaveAppマニュアル.html"
fi

BG_IMG="assets/dmg-background.png"
HAS_BG=0
if [ -f "$BG_IMG" ]; then
    mkdir -p "$STAGE_DIR/.background"
    cp "$BG_IMG" "$STAGE_DIR/.background/dmg-background.png"
    HAS_BG=1
fi

DMG_PATH="$DIST_DIR/ShaveApp.dmg"
rm -f "$DMG_PATH" "$RW_DMG"

if [ "${SHAVEAPP_SKIP_FINDER_LAYOUT:-0}" = "1" ] || [ "$HAS_BG" -eq 0 ]; then
    hdiutil create \
        -volname "$VOL_NAME" \
        -srcfolder "$STAGE_DIR" \
        -ov \
        -format UDZO \
        "$DMG_PATH"
else
    # Build writable DMG first so Finder can persist custom background & icon positions.
    hdiutil create \
        -volname "$VOL_NAME" \
        -srcfolder "$STAGE_DIR" \
        -ov \
        -format UDRW \
        -fs HFS+ \
        "$RW_DMG"

    MOUNT_DIR="/Volumes/$VOL_NAME"
    if [ -d "$MOUNT_DIR" ]; then
        hdiutil detach "$MOUNT_DIR" -quiet || true
    fi

    hdiutil attach "$RW_DMG" -readwrite -noverify -noautoopen -mountpoint "$MOUNT_DIR" >/dev/null

    if ! osascript <<EOF
tell application "Finder"
    tell disk "$VOL_NAME"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set bounds of container window to {200, 120, 860, 568}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 96
        set text size of viewOptions to 12
        set background picture of viewOptions to file ".background:dmg-background.png"
        set position of item "ShaveApp.app" of container window to {175, 173}
        set position of item "Applications" of container window to {485, 173}
        try
            set position of item "ShaveAppマニュアル.html" of container window to {330, 340}
        end try
        close
        open
        update without registering applications
        delay 1
        close
    end tell
end tell
EOF
    then
        echo "Warning: Finder layout step skipped (fallback to default layout)." >&2
    fi

    sync
    hdiutil detach "$MOUNT_DIR" -quiet || hdiutil detach "$MOUNT_DIR" -force -quiet
    hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -ov -o "$DMG_PATH"
fi

echo ""
echo "DONE:"
echo "  DMG: $DMG_PATH"
echo "  Double-click the DMG, then drag ShaveApp.app onto Applications inside that window."
