#!/bin/bash
# Real-display check. Keep the installed OLEDTrim running on an external display at 2x,
# Y +0.14, X 0, Right half only off. Requires existing screen access.
# Default: at READY enter Mission Control, then return to the same desktop.
# --control: repeat the same two window closures without Mission Control.
# --static-strip: move the indicator on opening B only. Leave the backing window
# completely unchanged on each closure, as in the original frozen-frame report.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
tmp=$(mktemp -d /private/tmp/OLEDTrimMission.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
exe="$tmp/CheckMissionControl"
swiftc -target arm64-apple-macos14.4 -swift-version 5 -O "$here/CheckMissionControl.swift" -o "$exe"
codesign --force -s - "$exe"
codesign --verify --strict "$exe"
"$exe" "$@"
