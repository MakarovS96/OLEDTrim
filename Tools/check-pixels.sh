#!/bin/bash
# Usage: bash Tools/check-pixels.sh /path/to/OLEDTrim-0.4.0 [candidate-root]
# Both trees run the same synthetic inputs on this GPU. No screen access.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
reference=${1:?Pass the 0.4.0 source root as the first argument}
candidate=${2:-"$here/.."}
tmp=$(mktemp -d /private/tmp/OLEDTrimPixels.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
draw() {
    local root=$1 app="$tmp/$2.app" output="$tmp/$2.bgra"
    shift 2
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp "$root/Sources/Trim.metal" "$app/Contents/Resources/"
    cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.oledtrim.tests.pixels</string>
<key>CFBundleExecutable</key><string>CheckPixels</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
    swiftc -target arm64-apple-macos14.4 -swift-version 5 -O -whole-module-optimization \
        "$root/Sources/Renderer.swift" "$root/Sources/Preview.swift" "$here/CheckPixels.swift" \
        -o "$app/Contents/MacOS/CheckPixels"
    codesign --force -s - "$app"
    codesign --verify --strict "$app"
    "$app/Contents/MacOS/CheckPixels" "$@" > "$output"
    test -s "$output"
}
draw "$reference" reference
draw "$candidate" candidate --compute
cmp "$tmp/reference.bgra" "$tmp/candidate.bgra"
echo "PASS: $(wc -c < "$tmp/reference.bgra" | tr -d ' ') identical BGRA bytes across 396 generated frames and six text previews"
