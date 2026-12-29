#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d /private/tmp/OLEDTrimVideo.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
swiftc -swift-version 5 "$root/Sources/VideoScheduling.swift" "$root/Tools/ReplayVideo.swift" -o "$work/replay"
"$work/replay" "$@"
