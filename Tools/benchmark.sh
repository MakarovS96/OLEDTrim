#!/bin/bash
# Run with bash Tools/benchmark.sh [path-to-source-tree]. The only required
# inputs from that version are Sources/Renderer.swift and Sources/Trim.metal.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
source_root=${1:-"$here/.."}
tmp=$(mktemp -d /private/tmp/OLEDTrimBenchmark.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
app="$tmp/Benchmark.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$source_root/Sources/Trim.metal" "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.oledtrim.tests.benchmark</string>
<key>CFBundleExecutable</key><string>Benchmark</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
pipeline=LEGACY_RENDER
if grep -q 'kernel void writeTrim' "$source_root/Sources/Trim.metal"; then pipeline=COMPUTE; fi
echo "Output path: $pipeline"
timers=LEGACY_TIMERS
if grep -q 'var holdUS:' "$source_root/Sources/Renderer.swift"; then timers=MICROSECOND_TIMERS; fi
swiftc -target arm64-apple-macos14.4 -swift-version 5 -O -whole-module-optimization -D "$pipeline" \
    -D "$timers" "$source_root/Sources/Renderer.swift" "$here/Benchmark.swift" -o "$app/Contents/MacOS/Benchmark"
codesign --force -s - "$app"
codesign --verify --strict "$app"
for run in 1 2 3 4 5; do
    echo "Run $run"
    /usr/bin/time -l "$app/Contents/MacOS/Benchmark"
done
