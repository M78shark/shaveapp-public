#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
ID="${SHAVEAPP_SIGNING_IDENTITY:?Set SHAVEAPP_SIGNING_IDENTITY to a local code signing identity}"
TS_FLAG=(--timestamp=none)
if [ "${SHAVEAPP_ENABLE_TIMESTAMP:-0}" = "1" ]; then
    TS_FLAG=(--timestamp)
fi
plutil -lint Info.plist ShaveApp.entitlements
mkdir -p build
APP="$(mktemp -d build/candidate.XXXXXXXX)/ShaveApp.app"
C="$APP/Contents"
mkdir -p "$C/MacOS" "$C/Resources"
cp Info.plist "$C/"
cp AppIcon.icns "$C/Resources/"
plutil -lint "$C/Info.plist"
xcrun swiftc -target arm64-apple-macosx26.0 -swift-version 6 -strict-concurrency=complete -Osize -Xlinker -no_adhoc_codesign -Xlinker -S -Xlinker -x shabeapp_g5_shaveapp.swift -o "$C/MacOS/ShaveApp"
codesign --options runtime "${TS_FLAG[@]}" --entitlements ShaveApp.entitlements --sign "$ID" "$APP"
codesign --verify --strict --verbose "$APP"
codesign -dr - "$APP"
shasum -a 256 "$C/MacOS/ShaveApp"
