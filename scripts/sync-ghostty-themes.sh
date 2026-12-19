#!/usr/bin/env bash
set -euo pipefail

# Refresh the Ghostty themes bundled from Resources/ghostty/themes.
#
# The app build copies ghostty/zig-out/share/ghostty when it exists, but only a
# local zig build creates that directory. Release worktrees restore a prebuilt
# GhosttyKit and never run zig, so they ship whatever Resources/ghostty holds.
# This script vendors the themes pinned by ghostty/build.zig.zon (iterm2_themes)
# and records the source in Resources/ghostty-themes.source, which the build
# checks against the pin.
#
# Run it from the repository root after a ghostty submodule bump changes the
# iterm2_themes URL:
#   ./scripts/sync-ghostty-themes.sh

ZON="ghostty/build.zig.zon"
DEST="Resources/ghostty/themes"
STAMP="Resources/ghostty-themes.source"

if [[ ! -f "$ZON" ]]; then
  echo "Error: $ZON not found. Run from the repository root with the ghostty submodule checked out." >&2
  exit 1
fi

URL="$(awk '/\.iterm2_themes = \.\{/{f=1} f && /\.url = /{gsub(/.*\.url = "|",?$/, ""); print; exit}' "$ZON")"
if [[ -z "$URL" ]]; then
  echo "Error: could not read the iterm2_themes URL from $ZON" >&2
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "==> Downloading $URL"
curl -fsSL -o "$TMP/themes.tgz" "$URL"
SHA="$(shasum -a 256 "$TMP/themes.tgz" | awk '{print $1}')"
mkdir -p "$TMP/x"
tar xzf "$TMP/themes.tgz" -C "$TMP/x"

# The archive holds one top-level directory with the theme files.
SRC="$(find "$TMP/x" -mindepth 1 -maxdepth 1 -type d | head -1)"
if [[ -z "$SRC" ]] || [[ -z "$(ls -A "$SRC")" ]]; then
  echo "Error: the archive has no theme directory" >&2
  exit 1
fi

# Build the new set beside $DEST and swap it in, so a failed copy leaves the
# committed themes untouched. The stamp is written only after the swap: it
# claims $DEST holds the whole archive, and the build trusts that claim.
PARENT="$(dirname "$DEST")"
mkdir -p "$PARENT"
STAGE="$(mktemp -d "$PARENT/.themes-new.XXXXXX")"
OLD="$PARENT/.themes-old.$$"
# Interrupted between the two moves below, $DEST is gone and the committed
# themes sit in $OLD: put them back before deleting anything.
cleanup() {
  if [[ ! -d "$DEST" && -d "$OLD" ]]; then
    if ! mv "$OLD" "$DEST"; then
      echo "Error: could not restore $DEST; the previous themes are in $OLD" >&2
      rm -rf "$TMP" "$STAGE"
      return
    fi
  fi
  rm -rf "$TMP" "$STAGE" "$OLD"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# Ghostty's own install step excludes .md files; match it.
rsync -a --exclude='*.md' "$SRC/" "$STAGE/"
chmod 755 "$STAGE"
if [[ -d "$DEST" ]]; then
  mv "$DEST" "$OLD"
fi
if ! mv "$STAGE" "$DEST"; then
  echo "Error: could not move the new themes into $DEST" >&2
  exit 1
fi
printf '%s\nsha256 %s\n' "$URL" "$SHA" > "$STAMP"

echo "==> $(find "$DEST" -type f | wc -l | tr -d ' ') themes in $DEST"
echo "==> Wrote $STAMP"
