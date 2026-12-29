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
swiftc -target arm64-apple-macos14.4 -swift-version 5 -D LIVE_COMPARISON -O -whole-module-optimization \
    Sources/{DamageMap,CalibrationPlan,Displays,Feed,VideoScheduling,Live,TileCanvas,Preview,Renderer,Tiles}.swift \
    Tests/{Checks,Overlay,ProbeTiming,TimerExperiment}.swift -o "$app/Contents/MacOS/OLEDTrimChecks"
codesign --force -s - "$app"
if [[ "$#" == 1 && "$1" == --timer-experiments ]]; then
    for mode in control fused workers early shadow skip skipEarly adaptive; do
        echo "Testing $mode"
        OLEDTRIM_TIMER_EXPERIMENT="$mode" "$app/Contents/MacOS/OLEDTrimChecks" --self-test
    done
else
    "$app/Contents/MacOS/OLEDTrimChecks" "$@"
fi
