#!/usr/bin/env bash
# Tests for scripts/verify-dmg-signature.sh, and for codesign-app.sh keeping a
# signature valid inside a DMG, with small real disk images of an ad-hoc signed
# app that holds one accented file name.
#
#   scripts/verify-dmg-signature.test.sh
set -euo pipefail

scripts="$(cd "$(dirname "$0")" && pwd)"
script="$scripts/verify-dmg-signature.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

app="$work/src/t.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$work/empty"
cp /usr/bin/true "$app/Contents/MacOS/t"
plutil -create xml1 "$app/Contents/Info.plist"
plutil -insert CFBundleExecutable -string t "$app/Contents/Info.plist"
plutil -insert CFBundleIdentifier -string com.termmesh.dmg-test "$app/Contents/Info.plist"
plutil -insert CFBundlePackageType -string APPL "$app/Contents/Info.plist"
touch "$app/Contents/Resources/$(printf 'Cr\303\251puscule')"
mkdir "$work/signed"
cp -R "$app" "$work/signed/"
codesign --force --sign - "$app" 2>/dev/null
CODESIGN_IDENTITY=- "$scripts/codesign-app.sh" "$work/signed/t.app" >/dev/null 2>&1

failures=0
expect() { # name expected_status expected_output dmg
  local status=0
  "$script" "$4" > "$work/output" 2>&1 || status=$?
  if [[ $status -ne $2 ]] || ! grep -q "$3" "$work/output"; then
    echo "FAIL $1: status $status (want $2)"
    sed 's/^/    /' "$work/output"
    failures=$((failures + 1))
  else
    echo "PASS $1"
  fi
}
image() { hdiutil create -quiet -fs "$1" -volname dmg-test -srcfolder "$2" -format UDZO "$3"; }

image HFS+ "$work/signed" "$work/signed.dmg" & signed=$!
image HFS+ "$work/src" "$work/composed.dmg" & composed=$!
image APFS "$work/empty" "$work/empty.dmg" & empty=$!
wait "$signed"; wait "$composed"; wait "$empty"

expect "accepts an app signed by codesign-app.sh" 0 "is intact" "$work/signed.dmg"
expect "refuses an app whose file the image renamed" 1 "fails signature verification" "$work/composed.dmg"
expect "refuses an image without an app" 1 "expected one app" "$work/empty.dmg"
expect "rejects a missing file" 2 "Usage" "$work/none.dmg"

if hdiutil info | grep -F "$work" >/dev/null; then
  echo "FAIL a test image is still mounted"
  failures=$((failures + 1))
fi
(( failures == 0 )) || { echo "$failures failed"; exit 1; }
echo "all passed"
