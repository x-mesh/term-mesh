#!/usr/bin/env bash
# Tests for scripts/create-dmg-with-retry.sh with fake create-dmg and hdiutil
# on PATH, so no image is built and nothing is mounted or detached.
#
#   scripts/create-dmg-with-retry.test.sh [path/to/create-dmg-with-retry.sh]
set -uo pipefail

script=${1:-"$(cd "$(dirname "$0")" && pwd)/create-dmg-with-retry.sh"}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fakes="$work/bin"
mkdir -p "$fakes"

# create-dmg plays the outcomes listed in $work/plan, one line per call:
# "applescript" fails the way Finder's refusal does, "other" fails another
# way, "ok" writes the image. A failed call leaves its read-write image
# behind, as a refused run can, so any left after success were not cleared.
cat > "$fakes/create-dmg" <<'EOF'
#!/usr/bin/env bash
n=$(( $(cat "$DMG_TEST_DIR/calls") + 1 ))
echo "$n" > "$DMG_TEST_DIR/calls"
args=("$@")
dmg="${args[$((${#args[@]} - 2))]}"
case "$(sed -n "${n}p" "$DMG_TEST_DIR/plan")" in
  applescript)
    touch "$(dirname "$dmg")/rw.$n.$(basename "$dmg")"
    echo "execution error: Finder got an error: Can't set statusbar visible (-10006)"
    echo "Failed running AppleScript"
    exit 64 ;;
  other)
    echo "hdiutil: create failed - No space left on device"
    exit 1 ;;
  ok)
    touch "$dmg"
    exit 0 ;;
esac
EOF
# `hdiutil info` lists each read-write image a refused run left in out/ as
# mounted on /dev/disk9<n>, next to an unrelated create-dmg image elsewhere
# (/dev/disk42) and one in out/ made for another output name (/dev/disk43).
# `hdiutil detach` records the device it was given. $DMG_TEST_DIR/fail names
# a command to fail instead: "info", or "detach" (fails after recording).
cat > "$fakes/hdiutil" <<'EOF'
#!/usr/bin/env bash
out="$(cd "$DMG_TEST_DIR/out" && pwd -P)"
fail=$(cat "$DMG_TEST_DIR/fail" 2>/dev/null)
case "$1" in
  info)
    if [[ "$fail" == info ]]; then
      echo "hdiutil: info failed - Resource busy" >&2; exit 1
    fi
    block() { printf '%s\n' "================================================" \
      "image-path      : $1" "writeable       : TRUE" \
      "/dev/$2	GUID_partition_scheme	" "/dev/${2}s1	Apple_HFS	/Volumes/$3"; }
    block /private/tmp/elsewhere/rw.7.other.dmg disk42 dmg.other
    block "$out/rw.1.other.dmg" disk43 dmg.sibling
    for rw in "$out"/rw.*.app.dmg; do
      [[ -e "$rw" ]] || continue
      n=$(basename "$rw" | cut -d. -f2)
      block "$rw" "disk9$n" "dmg.own$n"
    done ;;
  detach)
    echo "detach $2" >> "$DMG_TEST_DIR/hdiutil.log"
    if [[ "$fail" == detach ]]; then
      echo "hdiutil: couldn't unmount \"$2\" - Resource busy" >&2; exit 16
    fi ;;
esac
EOF
chmod +x "$fakes/create-dmg" "$fakes/hdiutil"

failures=0
run() { # name expected_status expected_calls plan...
  local name=$1 want_status=$2 want_calls=$3; shift 3
  printf '%s\n' "$@" > "$work/plan"
  echo 0 > "$work/calls"
  rm -rf "$work/out" "$work/hdiutil.log"; mkdir -p "$work/out" "$work/src"
  printf '%s' "${HDIUTIL_FAIL-}" > "$work/fail"
  touch "$work/hdiutil.log"
  local -a env=(DMG_TEST_DIR="$work" PATH="$fakes:$PATH" CREATE_DMG_RETRY_DELAY=0)
  [[ -n ${ATTEMPTS+x} ]] && env+=(CREATE_DMG_ATTEMPTS="$ATTEMPTS")
  env "${env[@]}" "$script" --volname term-mesh "$work/out/app.dmg" "$work/src" > "$work/output" 2>&1
  local status=$? calls
  calls=$(cat "$work/calls")
  if [[ $status -ne $want_status || $calls -ne $want_calls ]]; then
    echo "FAIL $name: status $status (want $want_status), calls $calls (want $want_calls)"
    sed 's/^/    /' "$work/output"
    failures=$((failures + 1))
    return 1
  fi
  echo "PASS $name"
}

run "passes on the first try" 0 1 ok

run "retries a refused AppleScript and succeeds" 0 2 applescript ok

check() { # description command...
  local what=$1; shift
  "$@" || { echo "FAIL $what"; failures=$((failures + 1)); }
}

run "clears each refused run's read-write image before retrying" 0 3 applescript applescript ok &&
  check "only app.dmg is left in out/" test "$(find "$work/out" -mindepth 1 -exec basename {} \;)" = app.dmg &&
  check "each refused run's own image is detached, and only those" \
    test "$(sort "$work/hdiutil.log" | tr '\n' ' ')" = "detach /dev/disk91 detach /dev/disk92 "

run "gives up after three refusals with create-dmg's status" 64 3 applescript applescript applescript applescript &&
  { grep -q "refused the AppleScript 3 times" "$work/output" ||
    { echo "FAIL no give-up message"; failures=$((failures + 1)); }; }

run "returns another failure at once" 1 1 other ok

run "returns another failure after a refusal" 1 2 applescript other ok

HDIUTIL_FAIL=info run "stops when hdiutil cannot list the refused run's image" 64 1 applescript ok &&
  check "says why it stopped" grep -q "hdiutil info failed" "$work/output"

HDIUTIL_FAIL=detach run "stops when the refused run's image cannot be detached" 64 1 applescript ok &&
  check "names the device it could not detach" grep -q "could not detach /dev/disk91" "$work/output"

ATTEMPTS=1 run "CREATE_DMG_ATTEMPTS=1 does not retry" 64 1 applescript ok &&
  check "nothing is detached without a retry" test ! -s "$work/hdiutil.log"

ATTEMPTS=2 run "CREATE_DMG_ATTEMPTS=2 gives up after two refusals" 64 2 applescript applescript ok

for bad in 0 -1 abc; do
  ATTEMPTS=$bad run "rejects CREATE_DMG_ATTEMPTS='$bad'" 2 0 ok
done

if (( failures > 0 )); then
  echo "$failures failed"
  exit 1
fi
echo "all passed"
