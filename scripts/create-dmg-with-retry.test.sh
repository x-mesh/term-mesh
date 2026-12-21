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
cat > "$fakes/hdiutil" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$DMG_TEST_DIR/hdiutil.log"
EOF
chmod +x "$fakes/create-dmg" "$fakes/hdiutil"

failures=0
run() { # name expected_status expected_calls plan...
  local name=$1 want_status=$2 want_calls=$3; shift 3
  printf '%s\n' "$@" > "$work/plan"
  echo 0 > "$work/calls"
  rm -rf "$work/out"; mkdir -p "$work/out" "$work/src"
  DMG_TEST_DIR="$work" PATH="$fakes:$PATH" CREATE_DMG_RETRY_DELAY=0 \
    "$script" --volname term-mesh "$work/out/app.dmg" "$work/src" > "$work/output" 2>&1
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

run "clears each refused run's read-write image before retrying" 0 3 applescript applescript ok &&
  { [[ "$(ls "$work/out")" == app.dmg ]] ||
    { echo "FAIL left behind: $(ls "$work/out" | tr '\n' ' ')"; failures=$((failures + 1)); }; }

run "gives up after three refusals with create-dmg's status" 64 3 applescript applescript applescript applescript &&
  { grep -q "refused the AppleScript 3 times" "$work/output" ||
    { echo "FAIL no give-up message"; failures=$((failures + 1)); }; }

run "returns another failure at once" 1 1 other ok

run "returns another failure after a refusal" 1 2 applescript other ok

if (( failures > 0 )); then
  echo "$failures failed"
  exit 1
fi
echo "all passed"
