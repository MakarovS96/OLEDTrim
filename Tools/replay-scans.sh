#!/bin/bash
# Produce independent logs and one paired CSV without touching screen recording.
set -euo pipefail
cd "$(dirname "$0")/.."
dir=$(mktemp -d /private/tmp/OLEDTrimReplay.XXXXXXXX)
echo "$dir"
app="$dir/Replay.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Sources/Trim.metal "$app/Contents/Resources/"
cp Info.plist "$app/Contents/"
plutil -replace CFBundleIdentifier -string local.oledtrim.replay "$app/Contents/Info.plist"
plutil -replace CFBundleExecutable -string Replay "$app/Contents/Info.plist"
swiftc -target arm64-apple-macos14.4 -swift-version 5 -D METAL_PROBE -O -whole-module-optimization \
    Sources/{Renderer,Tiles,DamageMap}.swift Tests/MetalProbe.swift Tools/ReplayScans.swift -o "$app/Contents/MacOS/Replay"
codesign --force -s - "$app"
unset OLEDTRIM_ALTERNATE_SHADER
idx=0
for mode in 0 1 1 0; do
    idx=$((idx+1))
    OLEDTRIM_STAGE_TRACE="$mode" "$app/Contents/MacOS/Replay" > "$dir/replay-$idx-$mode.log"
done
python3 Tools/trace-replay.py "$dir" > "$dir/replay.csv"
