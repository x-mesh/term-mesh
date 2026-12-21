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
args=("$@")
dmg="${args[$((${#args[@]} - 2))]}"
dmg_dir="$(dirname "$dmg")"
dmg_base="$(basename "$dmg")"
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
    # A refused run can leave its read-write image mounted and on disk.
    for volume in /Volumes/dmg.* "/Volumes/term-mesh"; do
        [ -d "$volume" ] && hdiutil detach "$volume" -force >/dev/null 2>&1
    done
    rm -f "$dmg" "$dmg_dir"/rw.*."$dmg_base"
    sleep "${CREATE_DMG_RETRY_DELAY:-3}"
done
