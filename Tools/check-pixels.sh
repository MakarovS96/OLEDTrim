#!/bin/bash
# Usage: bash Tools/check-pixels.sh /path/to/OLEDTrim-0.4.2 [candidate-root]
# Both trees run the same synthetic inputs on this GPU. No screen access.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
reference=${1:?Pass a reference source tree as the first argument}
candidate=${2:-"$here/.."}
tmp=$(mktemp -d /private/tmp/OLEDTrimPixels.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
draw() {
    local root=$1 app="$tmp/$2.app" output="$tmp/$2"
    local inputs=("$root/Sources/Renderer.swift" "$root/Sources/Preview.swift" "$here/CheckPixels.swift")
    if grep -q 'var holdUS:' "$root/Sources/Renderer.swift"; then
        inputs+=(-D MICROSECOND_TIMERS)
    fi
    # Keep the reference on its normal path. The candidate can exercise a
    # comparison-only kernel without changing the shipping binary.
    if [[ "$2" == candidate && -n "${OLEDTRIM_TIMER_EXPERIMENT:-}" ]]; then
        inputs+=(-D LIVE_COMPARISON "$root/Tests/ProbeTiming.swift" "$root/Tests/TimerExperiment.swift")
    fi
    local mode=--render
    if [[ -f "$root/Sources/Tiles.swift" ]]; then
        inputs+=(-D TILED "$root/Sources/Tiles.swift")
        if [[ -f "$root/Sources/DamageMap.swift" ]]; then
            inputs+=("$root/Sources/DamageMap.swift")
        fi
        if grep -q 'let pool = TilePool()' "$root/Sources/Tiles.swift"; then
            inputs+=(-D RECYCLE_TILES)
        fi
        if [[ "$2" == candidate ]] && grep -q 'var adaptive:' "$root/Sources/Renderer.swift"; then
            inputs+=(-D ADAPTIVE)
            checkAdaptive=true
            if grep -Eq 'isolatedText(MS|US)' "$root/Sources/Renderer.swift"; then
                inputs+=(-D ISOLATED_TEXT)
            fi
        fi
        if [[ "$2" == candidate ]] && grep -q 'dirtyRects:' "$root/Sources/Tiles.swift"; then
            inputs+=(-D DAMAGE_HINTS)
            checkDamage=true
        fi
    fi
    # 0.4.0 used render passes. Later builds use the compute path for ordinary draws.
    if grep -q '\.shaderWrite' "$root/Sources/Renderer.swift"; then mode=--compute; fi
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
        "${inputs[@]}" \
        -o "$app/Contents/MacOS/CheckPixels"
    codesign --force -s - "$app"
    codesign --verify --strict "$app"
    "$app/Contents/MacOS/CheckPixels" "$mode" > "$output.bgra"
    "$app/Contents/MacOS/CheckPixels" "$mode" --sparse > "$output-sparse.bgra"
}
checkDamage=false
checkAdaptive=false
draw "$reference" reference
draw "$candidate" candidate
compare() {
    local referenceFile="$tmp/reference$1.bgra" candidateFile="$tmp/candidate$1.bgra"
    local count
    count=$(wc -c < "$referenceFile" | tr -d ' ')
    if [[ "$count" != "$2" ]]; then
        echo "FAIL $3 produced $count bytes, expected $2" >&2
        exit 1
    fi
    cmp "$referenceFile" "$candidateFile"
    echo "PASS: $count identical BGRA bytes across $3"
}
compare "" 71158920 "396 generated frames and six text previews"
compare "-sparse" "$((529 * 523 * 4 * 20))" "20 sparse frames with seams, motion and setting changes"
if [[ "$checkAdaptive" == true ]]; then
    "$tmp/candidate.app/Contents/MacOS/CheckPixels" --adaptive
fi
if [[ "$checkDamage" == true ]]; then
    "$tmp/candidate.app/Contents/MacOS/CheckPixels" --compute --sparse --damage > "$tmp/damage.bgra"
    cmp "$tmp/candidate-sparse.bgra" "$tmp/damage.bgra"
    echo "PASS: targeted and full scans produced identical pixels on all 20 sparse frames"
fi
