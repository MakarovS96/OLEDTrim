#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="${1:-$PWD/.build/OLEDTrim.app}"
[[ "$out" = */OLEDTrim.app ]] || { echo 'Use a path ending in /OLEDTrim.app'; exit 1; }
tmp=$(mktemp -d /private/tmp/OLEDTrim.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
app="$tmp/OLEDTrim.app"
mkdir -p "$tmp/Trim.iconset" "$app/Contents/"{MacOS,Resources}
swiftc -target arm64-apple-macos14.4 -swift-version 5 -O -whole-module-optimization Sources/*.swift Tests/*.swift -o "$app/Contents/MacOS/OLEDTrim"
cp Sources/Trim.metal "$app/Contents/Resources/"
cp Info.plist "$app/Contents/"
swift Tools/Icon.swift "$tmp/Trim.iconset"
iconutil -c icns "$tmp/Trim.iconset" -o "$app/Contents/Resources/OLEDTrim.icns"
codesign --force -s - --identifier local.oledtrim.mac "$app"
codesign --verify --strict "$app"
"$app/Contents/MacOS/OLEDTrim" --self-test
mkdir -p "$(dirname "$out")"
ditto "$app" "$out"
codesign --verify "$out"
