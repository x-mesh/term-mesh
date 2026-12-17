#!/usr/bin/env bash
# publish-github-release.sh — create (or update) the GitHub release for a tag
# and upload the DMG built by `make dmg`.
#
# Usage:
#   ./scripts/publish-github-release.sh <version> [dmg-path]
#
# Notes:
#   - Requires `gh` authenticated against the x-mesh org.
#   - If <dmg-path> is omitted, defaults to ./term-mesh-macos-<version>.dmg
#     (the file produced by `make dmg`).
#   - Re-running for an existing release replaces the DMG asset and regenerates
#     the release notes from CHANGELOG.md.
#   - The notes are also attached as release-notes.md. The app's update dialog
#     downloads that asset, because the unauthenticated REST API it used shares
#     a 60-per-hour budget per IP and answers 403 once it is spent.
#
# Environment:
#   PRERELEASE=1          mark the release as a prerelease (preview channel).
#                         GitHub never reports a prerelease as releases/latest.
#   RELEASE_NOTES_FILE    use this file as the release body. Preview versions
#                         have no CHANGELOG.md section to extract.
set -euo pipefail

VERSION="${1:-}"
if [[ -z "$VERSION" ]]; then
  echo "Usage: $0 <version> [dmg-path]" >&2
  exit 1
fi

TAG="v${VERSION}"
DMG_PATH="${2:-./term-mesh-macos-${VERSION}.dmg}"
REPO="${REPO:-x-mesh/term-mesh}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

# A release must not publish an app linked against a cached GhosttyKit from a
# different submodule commit. Xcode also enforces this before compilation, but
# keep a final explicit release boundary so alternate packaging paths cannot
# bypass the invariant.
"$SCRIPT_DIR/check-ghostty-kit.sh"

if [[ ! -f "$DMG_PATH" ]]; then
  echo "ERROR: DMG not found at $DMG_PATH" >&2
  echo "Run 'make dmg' first (produces term-mesh-macos-<version>.dmg)." >&2
  exit 1
fi

# Make sure the tag exists on origin
if ! git ls-remote --tags origin "$TAG" | grep -q "$TAG"; then
  echo "ERROR: tag $TAG not found on origin. Push it first." >&2
  exit 1
fi

# Extract the changelog section for this version (best-effort)
NOTES_DIR=$(mktemp -d -t term-mesh-notes.XXXXXX)
trap 'rm -rf "$NOTES_DIR"' EXIT
NOTES_FILE="$NOTES_DIR/release-notes.md"

if [[ -n "${RELEASE_NOTES_FILE:-}" ]]; then
  cp "$RELEASE_NOTES_FILE" "$NOTES_FILE"
else
awk -v ver="$VERSION" '
  $0 ~ "^## \\[" ver "\\]" { keep=1; print; next }
  keep && /^## \[/ { exit }
  keep { print }
' CHANGELOG.md >"$NOTES_FILE" || true
fi

if [[ ! -s "$NOTES_FILE" ]]; then
  echo "Release ${VERSION}" >"$NOTES_FILE"
fi

RELEASE_FLAGS=()
if [[ "${PRERELEASE:-}" == "1" ]]; then
  RELEASE_FLAGS+=(--prerelease)
fi

# Create or update the release
if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
  echo "==> Updating release $TAG on $REPO"
  gh release edit "$TAG" --repo "$REPO" --notes-file "$NOTES_FILE" ${RELEASE_FLAGS[@]+"${RELEASE_FLAGS[@]}"}
  gh release upload "$TAG" --repo "$REPO" --clobber "$DMG_PATH" "$NOTES_FILE"
else
  echo "==> Creating release $TAG on $REPO"
  gh release create "$TAG" --repo "$REPO" \
    --title "term-mesh ${VERSION}" \
    --notes-file "$NOTES_FILE" \
    ${RELEASE_FLAGS[@]+"${RELEASE_FLAGS[@]}"} \
    "$DMG_PATH" "$NOTES_FILE"
fi

echo ""
echo "==> Release URL:"
gh release view "$TAG" --repo "$REPO" --json url --jq '.url'
