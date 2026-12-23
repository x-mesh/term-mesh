#!/usr/bin/env bash
# Checks the signature of the app inside a finished DMG. Signing covers file
# names byte for byte, and a disk image can change them: HFS+ stores accented
# names decomposed, which broke the seal on the bundled themes in every DMG
# even though the app passed before it was packaged.
#
# Usage: verify-dmg-signature.sh <file.dmg>
set -euo pipefail

dmg="${1:-}"
if [[ ! -f "$dmg" ]]; then
  echo "Usage: $0 <file.dmg>" >&2
  exit 2
fi

mount="$(mktemp -d)"
cleanup() {
  hdiutil detach "$mount" -force >/dev/null 2>&1 || true
  rmdir "$mount" 2>/dev/null || true
}
trap cleanup EXIT

hdiutil attach -quiet -nobrowse -readonly -mountpoint "$mount" "$dmg"

shopt -s nullglob
apps=("$mount"/*.app)
if (( ${#apps[@]} != 1 )); then
  echo "ERROR: expected one app in $dmg, found ${#apps[@]}" >&2
  exit 1
fi

if ! codesign --verify --deep --strict --verbose=2 "${apps[0]}"; then
  echo "ERROR: the app in $dmg fails signature verification" >&2
  exit 1
fi
echo "==> Signature of the app in $dmg is intact"
