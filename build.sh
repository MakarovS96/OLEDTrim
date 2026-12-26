#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="${1:-$PWD/.build/OLEDTrim.app}"
[[ "$out" = */OLEDTrim.app ]] || { echo 'Use a path ending in /OLEDTrim.app'; exit 1; }
tmp=$(mktemp -d /private/tmp/OLEDTrim.XXXXXXXX)
stage=
trap 'rm -rf -- "$tmp"; if [[ -n "$stage" ]]; then rm -rf -- "$stage"; fi' EXIT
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
# Stage a clean package on the destination volume. Never merge into a live
# bundle. On a successful swap the old package is inside our temporary folder.
parent=$(dirname "$out")
mkdir -p "$parent"
parent=$(cd "$parent" && pwd -P)
if [[ "$(stat -f %d "$app")" == "$(stat -f %d "$parent")" ]]; then
    # Install the verified bundle directly. A synced staging folder can
    # acquire Finder metadata before codesign has a chance to verify it.
    swift Tools/Install.swift "$app" "$parent/OLEDTrim.app"
    exit 0
fi
stage=$(mktemp -d "$parent/.OLEDTrim.XXXXXXXX")
ditto "$app" "$stage/OLEDTrim.app"
# iCloud can add FinderInfo to the new package directory during the copy.
# Remove only that attribute on our staging copy before strict verification.
if /usr/bin/xattr -p com.apple.FinderInfo "$stage/OLEDTrim.app" >/dev/null 2>&1; then
    /usr/bin/xattr -d com.apple.FinderInfo "$stage/OLEDTrim.app"
fi
codesign --verify --strict "$stage/OLEDTrim.app"
swift Tools/Install.swift "$stage/OLEDTrim.app" "$parent/OLEDTrim.app"
