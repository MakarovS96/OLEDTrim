#!/bin/bash
# Prepare the original build 31 renderer with the current timing probe.
# Usage: bash Tools/prepare-baseline.sh /absolute/path/to/new-directory
set -euo pipefail
cd "$(dirname "$0")/.."
base=cb17f6e64a2046ad2ebea0471674fc1e6f7a4c5c
[[ $# = 1 && "$1" = /* ]] || { echo "Supply a new absolute directory" >&2; exit 1; }
git cat-file -e "$base^{commit}"
mkdir "$1"
git archive "$base" Sources Tests Tools Info.plist | tar -xf - -C "$1"
( cd "$1" && patch -s -p1 ) < Tools/build31-timing.patch
cp Tests/ProbeTiming.swift "$1/Tests/"
cp Tools/CheckMissionControl.swift "$1/Tools/"

# Both trees use the current observer and the same test-only trace fields.
# Build the baseline from its export with access to the reference commit.
# Start one probe at a time on a display with screen capture permission.
printf 'Baseline prepared in %s\n' "$1"
printf 'Run (cd %q && GIT_DIR=%q bash Tools/build-comparison.sh)\n' "$1" "$(git rev-parse --absolute-git-dir)"
