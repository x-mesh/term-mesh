#!/usr/bin/env bash
set -euo pipefail

# Fetch the prebuilt libghostty-vt static library that the daemon links.
#
# The library is built once per ghostty SHA by
# .github/workflows/libghostty-vt-prebuild.yml and published as release assets.
# This script downloads the asset for one target, verifies it against the
# published SHA-256 file, and unpacks it into a per-SHA cache.
#
# Usage:
#   ./scripts/fetch-libghostty-vt.sh [--target <zig-triple>] [--build-if-missing]
#
# Prints the directory holding `lib/libghostty-vt.a` and `include/` on stdout
# (one line, nothing else); everything else goes to stderr. Pass that
# directory's `lib` to the daemon build as GHOSTTY_VT_LIB_DIR.
#
# Targets: aarch64-macos, x86_64-linux-gnu.2.17, aarch64-linux-gnu.2.17.
# Without --target the host's own target is used.
#
# Environment:
#   TERMMESH_LIBGHOSTTY_VT_CACHE_DIR      cache root
#                                         (default ~/.cache/term-mesh/libghostty-vt)
#   TERMMESH_LIBGHOSTTY_VT_PREBUILT_REPO  owner/name hosting the release
#                                         (default x-mesh/term-mesh)
#
# By default a missing asset is an error: a silently substituted local build
# would let a release link something other than what was published and
# verified. --build-if-missing is the explicit opt-in for a developer machine,
# where a brand-new ghostty SHA has no prebuild until CI sees the commit. It
# builds from the ghostty submodule with zig 0.17.x (`ZIG`, else `zig` on PATH)
# and marks the cache entry with a BUILT_LOCALLY file. Only an HTTP 404 counts
# as a missing asset. A checksum mismatch or any other download failure is
# always an error, with or without the flag.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
PIN_FILE="$PROJECT_DIR/daemon/ghostty-vt/GHOSTTY_SHA"

log() { printf '[libghostty-vt] %s\n' "$1" >&2; }
die() { printf '[libghostty-vt] ERROR: %s\n' "$1" >&2; exit 1; }

build_hint() {
    cat >&2 <<EOF
[libghostty-vt] To build it yourself (zig 0.17.x, ghostty submodule checked out):
[libghostty-vt]   (cd ghostty && zig build -Demit-lib-vt=true -Doptimize=ReleaseFast -Dtarget=$TARGET --prefix /path/to/out)
[libghostty-vt] then build the daemon with GHOSTTY_VT_LIB_DIR=/path/to/out/lib.
EOF
}

TARGET=""
BUILD_IF_MISSING=0
while [ $# -gt 0 ]; do
    case "$1" in
        --target)
            [ $# -ge 2 ] || die "--target needs a value"
            TARGET="$2"
            shift 2
            ;;
        --build-if-missing)
            BUILD_IF_MISSING=1
            shift
            ;;
        -h|--help)
            sed -n '4,34p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            die "unknown argument: $1"
            ;;
    esac
done

if [ -z "$TARGET" ]; then
    case "$(uname -s)/$(uname -m)" in
        Darwin/arm64)                 TARGET="aarch64-macos" ;;
        Linux/x86_64)                 TARGET="x86_64-linux-gnu.2.17" ;;
        Linux/aarch64|Linux/arm64)    TARGET="aarch64-linux-gnu.2.17" ;;
        *) die "no prebuilt libghostty-vt for this host ($(uname -s)/$(uname -m)); pass --target or build it yourself" ;;
    esac
fi

case "$TARGET" in
    aarch64-macos|x86_64-linux-gnu.2.17|aarch64-linux-gnu.2.17) ;;
    *) die "unsupported target '$TARGET' (expected aarch64-macos, x86_64-linux-gnu.2.17, or aarch64-linux-gnu.2.17)" ;;
esac

[ -f "$PIN_FILE" ] || die "missing pin file: $PIN_FILE"
SHA="$(tr -d '[:space:]' < "$PIN_FILE")"
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || die "$PIN_FILE does not hold a 40-character commit SHA"

# The pin file is what a submodule-less checkout (release-linux.yml) reads.
# When the parent repo is available, it must agree with the gitlink, or the
# daemon would link a library built from a different ghostty than the app.
if PINNED="$(git -C "$PROJECT_DIR" rev-parse HEAD:ghostty 2>/dev/null)"; then
    if [ "$PINNED" != "$SHA" ]; then
        die "daemon/ghostty-vt/GHOSTTY_SHA ($SHA) does not match the ghostty submodule pin ($PINNED). Update the pin file in the same commit that moves the submodule."
    fi
fi

CACHE_ROOT="${TERMMESH_LIBGHOSTTY_VT_CACHE_DIR:-$HOME/.cache/term-mesh/libghostty-vt}"
DEST="$CACHE_ROOT/$SHA/$TARGET"

if [ -f "$DEST/lib/libghostty-vt.a" ] && [ -f "$DEST/include/ghostty/vt.h" ]; then
    log "cache hit: $DEST"
    printf '%s\n' "$DEST"
    exit 0
fi

REPO="${TERMMESH_LIBGHOSTTY_VT_PREBUILT_REPO:-x-mesh/term-mesh}"
TAG="libghostty-vt-prebuilt-$SHA"
ASSET="libghostty-vt-$SHA-$TARGET.tar.gz"
SUMS="libghostty-vt-$SHA.sha256"
BASE_URL="https://github.com/$REPO/releases/download/$TAG"

if command -v sha256sum >/dev/null 2>&1; then
    sha256_of() { sha256sum "$1" | awk '{print $1}'; }
elif command -v shasum >/dev/null 2>&1; then
    sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }
else
    die "need sha256sum or shasum to verify the download"
fi

mkdir -p "$CACHE_ROOT/$SHA"
TMP="$(mktemp -d "$CACHE_ROOT/$SHA/.dl.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

install_dest() {
    # $1: directory holding lib/ and include/
    if [ -f "$DEST/lib/libghostty-vt.a" ] && [ -f "$DEST/include/ghostty/vt.h" ]; then
        # Another fetch populated the destination while this one worked. Both
        # resolved the same ghostty SHA, so the existing copy is equivalent.
        log "already installed by a concurrent fetch: $DEST"
    else
        # `mv` onto an existing directory would nest the new one inside it, so
        # an incomplete leftover has to go first.
        rm -rf "$DEST"
        mv "$1" "$DEST"
    fi
}

build_locally() {
    local zig="${ZIG:-zig}" ghostty="$PROJECT_DIR/ghostty" head
    command -v "$zig" >/dev/null 2>&1 || die "--build-if-missing needs zig 0.17.x (set ZIG or put zig on PATH)"
    "$zig" version 2>/dev/null | grep -q '^0\.17\.' \
        || die "--build-if-missing needs zig 0.17.x, found $("$zig" version 2>&1)"
    head="$(git -C "$ghostty" rev-parse HEAD 2>/dev/null)" \
        || die "--build-if-missing needs the ghostty submodule checked out (run ./scripts/sync-submodules.sh)"
    [ "$head" = "$SHA" ] \
        || die "ghostty submodule is at $head, not the pinned $SHA (run ./scripts/sync-submodules.sh)"
    log "no prebuild for ghostty $SHA; building libghostty-vt locally for $TARGET (about a minute)"
    (cd "$ghostty" && "$zig" build -Demit-lib-vt=true -Doptimize=ReleaseFast \
        "-Dtarget=$TARGET" --prefix "$TMP/build") >&2
    [ -f "$TMP/build/lib/libghostty-vt.a" ] || die "local build did not produce lib/libghostty-vt.a"
    mkdir -p "$TMP/local/lib"
    cp "$TMP/build/lib/libghostty-vt.a" "$TMP/local/lib/"
    cp -R "$TMP/build/include" "$TMP/local/include"
    : > "$TMP/local/BUILT_LOCALLY"
    install_dest "$TMP/local"
    log "installed (built locally, not a published asset): $DEST"
    printf '%s\n' "$DEST"
    exit 0
}

# Download $1 to $2. Returns 0 on success and 1 when the server answers 404,
# which is the one outcome that means "this asset was never published". Every
# other failure (DNS, TLS, timeout, 403, 429, 5xx) stops the script: the asset
# may well exist, and treating an unreachable release as a missing one would
# let --build-if-missing install a local build in its place.
download() {
    local url="$1" out="$2" status
    status="$(curl -L --silent --show-error -o "$out" -w '%{http_code}' "$url" 2>"$TMP/curl.err")" || {
        log "$(cat "$TMP/curl.err")"
        die "could not download $url (network or TLS failure, not a missing asset). Nothing was installed."
    }
    case "$status" in
        200) return 0 ;;
        404) return 1 ;;
        *) die "could not download $url: HTTP $status (not a missing asset). Nothing was installed." ;;
    esac
}

missing_asset() {
    # $1: what was not found
    [ "$BUILD_IF_MISSING" = 1 ] && build_locally
    build_hint
    die "$1"
}

log "downloading $ASSET from $REPO"
download "$BASE_URL/$SUMS" "$TMP/$SUMS" \
    || missing_asset "no checksum file at $BASE_URL/$SUMS (HTTP 404). The prebuild workflow may not have run for ghostty $SHA yet."
download "$BASE_URL/$ASSET" "$TMP/$ASSET" \
    || missing_asset "no asset at $BASE_URL/$ASSET (HTTP 404)"

EXPECTED="$(awk -v f="$ASSET" '$2 == f {print $1}' "$TMP/$SUMS")"
[ -n "$EXPECTED" ] || die "$SUMS has no entry for $ASSET"
ACTUAL="$(sha256_of "$TMP/$ASSET")"
if [ "$EXPECTED" != "$ACTUAL" ]; then
    die "checksum mismatch for $ASSET (expected $EXPECTED, got $ACTUAL). Nothing was installed."
fi

mkdir "$TMP/x"
tar -xzf "$TMP/$ASSET" -C "$TMP/x"
[ -f "$TMP/x/$TARGET/lib/libghostty-vt.a" ] || die "$ASSET does not contain $TARGET/lib/libghostty-vt.a"
[ -f "$TMP/x/$TARGET/include/ghostty/vt.h" ] || die "$ASSET does not contain $TARGET/include/ghostty/vt.h"

install_dest "$TMP/x/$TARGET"

log "installed: $DEST"
printf '%s\n' "$DEST"
