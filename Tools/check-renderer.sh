#!/bin/bash
# Run generated images through the same Metal code without launching OLEDTrim.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d /private/tmp/OLEDTrimChecks.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
app="$tmp/OLEDTrimChecks.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Sources/Trim.metal "$app/Contents/Resources/"
cp Info.plist "$app/Contents/"
plutil -replace CFBundleIdentifier -string local.oledtrim.tests.renderer "$app/Contents/Info.plist"
plutil -replace CFBundleExecutable -string OLEDTrimChecks "$app/Contents/Info.plist"
swiftc -target arm64-apple-macos14.4 -swift-version 5 -O -whole-module-optimization \
    Sources/{CalibrationPlan,Displays,Live,Preview,Renderer,Tiles}.swift \
    Tests/{Checks,Overlay}.swift -o "$app/Contents/MacOS/OLEDTrimChecks"
codesign --force -s - "$app"
"$app/Contents/MacOS/OLEDTrimChecks" "$@"
