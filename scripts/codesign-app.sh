#!/usr/bin/env bash
# macOS ties privacy grants (Screen Recording, Accessibility) to the app's
# designated requirement. An ad-hoc signature's requirement is the build's own
# hash, so every update silently voids the user's grants. Signing every build
# with the same certificate keeps the requirement, and the grants, stable.
#
# Usage: codesign-app.sh [--require-identity] <path-to-.app>
#   CODESIGN_IDENTITY  certificate name or SHA-1 (default: "term-mesh Signing");
#                      "-" explicitly requests an ad-hoc signature.
set -euo pipefail

require_identity=0
if [[ "${1:-}" == "--require-identity" ]]; then
  require_identity=1
  shift
fi

app="${1:-}"
if [[ ! -d "$app" ]]; then
  echo "Usage: $0 [--require-identity] <path-to-.app>" >&2
  exit 2
fi

identity="${CODESIGN_IDENTITY:-term-mesh Signing}"

# No `-v`: it hides self-signed certificates, which codesign accepts.
if [[ "$identity" != "-" ]] \
  && ! security find-identity -p codesigning | grep -F -- "$identity" >/dev/null; then
  if (( require_identity )); then
    echo "ERROR: signing certificate '$identity' is not in the keychain." >&2
    echo "       Import its .p12; a new certificate with the same name voids users' grants." >&2
    echo "       For a throwaway build, set CODESIGN_IDENTITY=- to sign ad-hoc." >&2
    exit 1
  fi
  echo "warning: signing certificate '$identity' not found; signing ad-hoc." >&2
  echo "         macOS privacy grants will not survive the next build." >&2
  identity="-"
fi

# The signature seals file names byte for byte, and the DMG's HFS+ volume
# stores accented names decomposed. Signed composed, the bundled themes with
# such names broke the seal of every app installed from a DMG.
python3 - "$app" <<'EOF'
import os, sys, unicodedata

for folder, dirs, files in os.walk(sys.argv[1], topdown=False):
    for name in dirs + files:
        decomposed = unicodedata.normalize("NFD", name)
        if decomposed != name:
            # APFS takes both forms for one name, so go through a third.
            staged = os.path.join(folder, f".renaming-{os.getpid()}")
            os.rename(os.path.join(folder, name), staged)
            os.rename(staged, os.path.join(folder, decomposed))
EOF

codesign --force --deep --sign "$identity" "$app"
codesign --verify --deep --strict "$app"

requirement="$(codesign -d -r- "$app" 2>/dev/null)"
if [[ "$identity" != "-" && "$requirement" == *cdhash* ]]; then
  echo "ERROR: $app still has a per-build requirement: $requirement" >&2
  exit 1
fi
echo "==> Signed with '$identity': $requirement"
