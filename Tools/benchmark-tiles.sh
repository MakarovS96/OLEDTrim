#!/bin/bash
# Run with bash Tools/benchmark-tiles.sh. Uses only synthetic textures.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d /private/tmp/OLEDTrimTilesBench.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
app="$tmp/BenchmarkTiles.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Sources/Trim.metal "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.oledtrim.tests.benchmarktiles</string>
<key>CFBundleExecutable</key><string>BenchmarkTiles</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
swiftc -target arm64-apple-macos14.4 -swift-version 5 -D LIVE_COMPARISON -O -whole-module-optimization \
    Sources/{DamageMap,Renderer,Tiles}.swift Tests/{ProbeTiming,TimerExperiment}.swift Tools/BenchmarkTiles.swift -o "$app/Contents/MacOS/BenchmarkTiles"
codesign --force -s - "$app"
codesign --verify --strict "$app"
"$app/Contents/MacOS/BenchmarkTiles"
