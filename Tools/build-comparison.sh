#!/bin/bash
# Build the two Swift capture implementations into one temporary, separate app.
set -euo pipefail
cd "$(dirname "$0")/.."
base=cea79bbe05043a3f3a3c8ec7a7d591a46367fb67
git cat-file -e "$base^{commit}" || { echo 'Fetch v0.4.2 to build the comparison.' >&2; exit 1; }
stage=$(mktemp -d /private/tmp/OLEDTrimTiles.XXXXXXXX)
app="$stage/OLEDTrim Tile Test.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"

# Keep the 0.4.2 stream and queue. Share the renderer, texture cache and stop
# reasons so the baseline uses the original full-frame draw in this process.
{
    echo '#if LIVE_COMPARISON'
    git show "$base:Sources/Live.swift" |
        sed '/^struct UnconfirmedStop:/,/^final class Feed:/ { /^final class Feed:/!d; }' |
        perl -pe 's/\b(Live|Feed|PresentationRetry|Glass|OverlayVisibility)\b/Reference$1/g'
    echo 'extension ReferenceLive: CaptureJob {}'
    echo '#endif'
} > "$stage/Reference.swift"

swiftc -target arm64-apple-macos14.4 -swift-version 5 -D LIVE_COMPARISON -D METAL_PROBE -O -whole-module-optimization \
    Sources/{DamageMap,DisplayCapture,Displays,Feed,VideoScheduling,Live,TileCanvas,Renderer,SingleInstance,Tiles}.swift \
    Tests/{LiveProbe,ProbeTiming,TimerExperiment,MetalProbe,Overlay}.swift "$stage/Reference.swift" -o "$app/Contents/MacOS/OLEDTrim"
cp Info.plist "$app/Contents/"
plutil -replace CFBundleIdentifier -string local.oledtrim.tilesprobe "$app/Contents/Info.plist"
plutil -replace CFBundleName -string 'OLEDTrim Tile Test' "$app/Contents/Info.plist"
plutil -insert CFBundleDisplayName -string 'OLEDTrim Tile Test' "$app/Contents/Info.plist"
plutil -remove CFBundleIconFile "$app/Contents/Info.plist"
cp Sources/Trim.metal "$app/Contents/Resources/"
codesign --force -s - --identifier local.oledtrim.tilesprobe "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
