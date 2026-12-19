#!/bin/bash
# All destinations are disposable. Never test against a user's installation.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d /private/tmp/OLEDTrimPackage.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
app="$tmp/test bundle/OLEDTrim.app"
bash build.sh "$app"
printf 'old resource\n' > "$app/Contents/Resources/obsolete.txt"
codesign --force -s - --identifier local.oledtrim.mac "$app"
codesign --verify --strict "$app"

# A failed swap (missing source) must leave every old file in place.
if swift Tools/Install.swift "$tmp/missing/OLEDTrim.app" "$app" 2>/dev/null; then
    echo 'FAIL missing source accepted' >&2
    exit 1
fi
test -f "$app/Contents/Resources/obsolete.txt"
codesign --verify --strict "$app"
echo 'PASS failed swap kept original application intact'

bash build.sh "$app"
test ! -e "$app/Contents/Resources/obsolete.txt"
codesign --verify --strict "$app"
echo 'PASS clean update removed obsolete resource, new signature valid'

# An unrelated folder or a symlink must never be moved into staging for cleanup.
mkdir -p "$tmp/unrelated/OLEDTrim.app" "$tmp/link" "$tmp/dangling"
ln -s "$app" "$tmp/link/OLEDTrim.app"
ln -s "$tmp/missing" "$tmp/dangling/OLEDTrim.app"
for name in unrelated link dangling; do
    if swift Tools/Install.swift "$app" "$tmp/$name/OLEDTrim.app" 2>/dev/null; then
        echo "FAIL installer accepted $name target" >&2
        exit 1
    fi
done
test -d "$tmp/unrelated/OLEDTrim.app"
test -L "$tmp/link/OLEDTrim.app"
test -L "$tmp/dangling/OLEDTrim.app"
codesign --verify --strict "$app"
echo 'PASS installer rejected unrelated folder, symlink and dangling symlink'
