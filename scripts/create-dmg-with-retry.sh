#!/usr/bin/env bash
# Runs create-dmg with the given arguments, and runs it again when Finder
# refused its window-layout AppleScript ("Failed running AppleScript",
# usually error -10006). That refusal stopped release DMG builds four times
# (v0.234.0, v0.271.1, v0.278.0, 0.316.0-preview.24) and a plain rerun passed
# each time. Any other failure is returned at once.
#
# Usage: create-dmg-with-retry.sh <create-dmg arguments...> <output.dmg> <source dir>
set -uo pipefail

attempts="${CREATE_DMG_ATTEMPTS:-3}"
if ! [[ "$attempts" =~ ^[1-9][0-9]*$ ]]; then
    echo "create-dmg-with-retry: CREATE_DMG_ATTEMPTS must be a positive integer, got '$attempts'" >&2
    exit 2
fi
args=("$@")
dmg="${args[$((${#args[@]} - 2))]}"
dmg_dir="$(cd "$(dirname "$dmg")" && pwd -P)"
dmg_base="$(basename "$dmg")"

# Detaches the images create-dmg made for this output and left mounted: those
# backed by rw.*.<output name> next to the output. Other mounts are left alone.
# Fails, naming what it could not do, when hdiutil cannot list or detach them.
detach_own_images() {
    local info device failed=0
    if ! info="$(hdiutil info)"; then
        echo "==> create-dmg: hdiutil info failed; cannot clear the refused run's image" >&2
        return 1
    fi
    while read -r device; do
        if ! hdiutil detach "$device" -force >/dev/null 2>&1; then
            echo "==> create-dmg: could not detach $device left by the refused run" >&2
            failed=1
        fi
    done < <(printf '%s\n' "$info" | awk -v dir="$dmg_dir/" -v base=".$dmg_base" '
        /^image-path/ {
            path = substr($0, index($0, ":") + 2)
            name = substr(path, length(dir) + 1)
            own = index(path, dir) == 1 && index(name, "/") == 0 &&
                  substr(name, 1, 3) == "rw." &&
                  substr(name, length(name) - length(base) + 1) == base
            next
        }
        own && /^\/dev\/disk/ { print $1; own = 0 }
    ')
    return "$failed"
}
log="$(mktemp)"
trap 'rm -f "$log"' EXIT

for attempt in $(seq 1 "$attempts"); do
    create-dmg "${args[@]}" 2>&1 | tee "$log"
    status=${PIPESTATUS[0]}
    if [ "$status" -eq 0 ]; then
        exit 0
    fi
    if ! grep -q "Failed running AppleScript" "$log"; then
        exit "$status"
    fi
    if [ "$attempt" -ge "$attempts" ]; then
        echo "==> create-dmg: Finder refused the AppleScript $attempts times; giving up" >&2
        exit "$status"
    fi
    echo "==> create-dmg: Finder refused the AppleScript (attempt $attempt/$attempts); retrying" >&2
    # A refused run can leave its read-write image mounted and on disk. A run
    # on top of one that could not be cleared would hide it, so stop instead.
    if ! detach_own_images; then
        exit "$status"
    fi
    rm -f "$dmg" "$dmg_dir"/rw.*."$dmg_base"
    sleep "${CREATE_DMG_RETRY_DELAY:-3}"
done
