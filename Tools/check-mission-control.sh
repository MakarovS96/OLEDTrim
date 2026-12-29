#!/bin/bash
# Real-display check. Keep the installed OLEDTrim running on an external display at 2x,
# Y +0.14, X 0, Right half only off. Requires existing screen access.
# Default: at READY enter Mission Control, then return to the same desktop.
# --control: repeat the same two window closures without Mission Control.
# --observe: measure 32 edits, a 30 Hz burst and recovery in the composite.
# Set OLEDTRIM_EDITS=100 for a longer run with 210 ms between changes.
# This mode is automatic. Do not enter Mission Control during observation.
# --comparison: check the temporary OLEDTrim Tile Test app on the same display.
# --samples alone: show a static backdrop on one external display for 45 seconds
# for two consecutive --short probes. No capture or Mission Control checks.
# --moving-samples alone: move the second column at 30 Hz during the same check.
# --check-timing: test the motion clock without capturing the screen.
# --moving-window 30|60 [--phase fraction]: drive the panel from the selected display link at
# 30 or 60 moves per second. Check observed positions and clear edges
# after stopping and closing. Phase delays each move by a fraction of a
# display period, in [0, 1). Can be combined with --comparison.
# --static-strip: move the indicator on opening B only. Leave the backing window
# completely unchanged on each closure, as in the original frozen-frame report.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
tmp=$(mktemp -d /private/tmp/OLEDTrimMission.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
exe="$tmp/CheckMissionControl"
swiftc -target arm64-apple-macos14.4 -swift-version 5 -D LIVE_COMPARISON -O "$here/CheckMissionControl.swift" -o "$exe"
codesign --force -s - "$exe"
codesign --verify --strict "$exe"
"$exe" "$@"
