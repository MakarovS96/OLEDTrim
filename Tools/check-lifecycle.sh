#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app=.build/TestLifecycle.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Sources/Trim.metal "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.oledtrim.tests.lifecycle</string>
<key>CFBundleExecutable</key><string>TestLifecycle</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
swiftc -target arm64-apple-macos14.4 -swift-version 5 -whole-module-optimization \
    Sources/{DamageMap,Renderer,Preview,Displays,Tiles,Feed,VideoScheduling,Live,TileCanvas,DisplayCapture,Session}.swift Tools/CheckLifecycle.swift \
    -o "$app/Contents/MacOS/TestLifecycle"
"$app/Contents/MacOS/TestLifecycle"
