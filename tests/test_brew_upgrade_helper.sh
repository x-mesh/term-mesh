#!/usr/bin/env bash
# Regression test for Resources/brew-upgrade-helper.sh.
#
# On 2026-12-02 three helpers ran `brew upgrade` at once. A late one removed
# the bundle an earlier one had just installed, /Applications/term-mesh.app
# was left empty, and relaunching by name started an old Xcode build.
#
# Runs the helper against a fake brew and an app folder with no bundle, so it
# never calls the real brew and never reaches `open`.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
HELPER="${HELPER:-$ROOT_DIR/Resources/brew-upgrade-helper.sh}"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"
mkdir -p "$HOME"
LOG="$HOME/Library/Logs/term-mesh-brew-upgrade.log"
CALLS="$WORK/brew-calls"
APP="$WORK/Applications/term-mesh.app"
mkdir -p "$APP"

BREW="$WORK/brew"
cat >"$BREW" <<EOF
#!/usr/bin/env bash
echo "\$1" >>"$CALLS"
if [[ "\$1" == upgrade ]]; then sleep 2; fi
exit 0
EOF
chmod +x "$BREW"

# A caller pid that has already exited, so the helper does not wait.
sleep 0 &
GONE_PID=$!
wait "$GONE_PID"

fail() {
  echo "FAIL: $*"
  echo "--- helper log"
  cat "$LOG" 2>/dev/null || true
  exit 1
}

# 1. Two helpers started together run one upgrade between them, even when
# they come from an app an earlier helper relaunched: that app inherited the
# lock variables of a run whose marker is gone.
export TERMMESH_BREW_HELPER_LOCKED=1
export TERMMESH_BREW_HELPER_MARKER="$WORK/deleted-marker"
/bin/bash "$HELPER" "$BREW" term-mesh "$APP" "$GONE_PID" &
FIRST=$!
sleep 0.5
SECOND_RC=0
/bin/bash "$HELPER" "$BREW" term-mesh "$APP" "$GONE_PID" || SECOND_RC=$?
wait "$FIRST" || true

[[ "$SECOND_RC" -eq 0 ]] || fail "second helper exited $SECOND_RC"
UPGRADES=$(grep -c '^upgrade$' "$CALLS" || true)
[[ "$UPGRADES" -eq 1 ]] || fail "expected 1 brew upgrade, saw $UPGRADES"
grep -q "another helper holds .*; exiting without touching the install" "$LOG" \
  || fail "second helper did not report the running one"

# 2. An app folder without a bundle is not relaunched.
grep -q "no app bundle at $APP — skipping relaunch" "$LOG" \
  || fail "empty app folder was not refused"
if grep -q "relaunching $APP" "$LOG"; then
  fail "helper tried to relaunch an empty app folder"
fi

# 3. The lock is free again once its holder has exited.
: >"$CALLS"
/bin/bash "$HELPER" "$BREW" term-mesh "$APP" "$GONE_PID" || true
UPGRADES=$(grep -c '^upgrade$' "$CALLS" || true)
[[ "$UPGRADES" -eq 1 ]] || fail "expected 1 brew upgrade after the first helper exited, saw $UPGRADES"

# 4. Without a lock file no helper upgrades, even two at once, since none
# can keep the other out.
: >"$CALLS"
rm -rf "$HOME/Library/Caches"
mkdir -p "$HOME/Library"
: >"$HOME/Library/Caches"
/bin/bash "$HELPER" "$BREW" term-mesh "$APP" "$GONE_PID" &
FIRST=$!
/bin/bash "$HELPER" "$BREW" term-mesh "$APP" "$GONE_PID" || true
wait "$FIRST" || true
grep -q "ERROR: cannot lock .*; skipping the upgrade" "$LOG" \
  || fail "missing lock file was not reported"
UPGRADES=$(grep -c '^upgrade$' "$CALLS" || true)
[[ "$UPGRADES" -eq 0 ]] || fail "expected no brew upgrade without a lock file, saw $UPGRADES"
grep -q "upgrade skipped; relaunching the installed build at $APP" "$LOG" \
  || fail "helper without a lock did not go on to the relaunch step"

# 5. A channel switch removes the installed cask before installing the other
# one, since conflicts_with refuses the install while both are present.
rm -rf "$HOME/Library/Caches"
mkdir -p "$HOME/Library/Caches"
cat >"$BREW" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$CALLS"
exit 0
EOF
: >"$CALLS"
/bin/bash "$HELPER" "$BREW" term-mesh "$APP" "$GONE_PID" \
  x-mesh/tap/term-mesh@preview x-mesh/tap/term-mesh || fail "channel switch exited non-zero"
grep -v '^update$' "$CALLS" >"$WORK/switch-calls"
printf 'uninstall --cask term-mesh\ninstall --cask x-mesh/tap/term-mesh@preview\n' >"$WORK/expected"
diff -u "$WORK/expected" "$WORK/switch-calls" || fail "channel switch ran the wrong brew commands"

# 6. A failed install puts the previous channel back.
cat >"$BREW" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$CALLS"
if [[ "\$*" == "install --cask x-mesh/tap/term-mesh@preview" ]]; then exit 1; fi
exit 0
EOF
: >"$CALLS"
/bin/bash "$HELPER" "$BREW" term-mesh "$APP" "$GONE_PID" \
  x-mesh/tap/term-mesh@preview x-mesh/tap/term-mesh && fail "failed switch exited zero"
grep -qx 'install --cask x-mesh/tap/term-mesh' "$CALLS" || fail "failed switch did not reinstall the previous cask"

# 8. A failed uninstall leaves the installed channel alone: nothing is installed.
cat >"$BREW" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$CALLS"
if [[ "\$1" == uninstall ]]; then exit 1; fi
exit 0
EOF
: >"$CALLS"
/bin/bash "$HELPER" "$BREW" term-mesh "$APP" "$GONE_PID" \
  x-mesh/tap/term-mesh@preview x-mesh/tap/term-mesh && fail "failed uninstall exited zero"
grep -q '^install' "$CALLS" && fail "failed uninstall still ran brew install"

# 9. When the rollback install fails too, the helper still fails and logs how
# to reinstall the previous cask by hand.
cat >"$BREW" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$CALLS"
if [[ "\$1" == install ]]; then exit 1; fi
exit 0
EOF
: >"$CALLS"
/bin/bash "$HELPER" "$BREW" term-mesh "$APP" "$GONE_PID" \
  x-mesh/tap/term-mesh@preview x-mesh/tap/term-mesh && fail "failed rollback exited zero"
grep -qx 'install --cask x-mesh/tap/term-mesh' "$CALLS" || fail "failed switch did not try the rollback"
grep -q "reinstall of x-mesh/tap/term-mesh failed; reinstall with: .* install --cask x-mesh/tap/term-mesh" "$LOG" \
  || fail "failed rollback did not log the manual reinstall command"

# 7. Only the two term-mesh casks are accepted as switch targets.
: >"$CALLS"
/bin/bash "$HELPER" "$BREW" term-mesh "$APP" "$GONE_PID" evil/tap/thing x-mesh/tap/term-mesh \
  && fail "foreign switch target was accepted"
[[ ! -s "$CALLS" ]] || fail "foreign switch target reached brew"

# 10. The progress window follows the update, and a retry runs brew again. The
# fake window records each phase and answers a failure from a file. It outlives
# the helper, as the real one does until the app is back.
PROGRESS="$WORK/progress"
PHASES="$WORK/phases"
mkdir -p "$PROGRESS"
cat >"$PROGRESS/update-progress" <<EOF
#!/usr/bin/env bash
LAST=
for _ in \$(seq 200); do
  NOW=\$(cat "\$1/phase" 2>/dev/null || true)
  if [[ -n "\$NOW" && "\$NOW" != "\$LAST" ]]; then
    echo "\$NOW" >>"$PHASES"
    if [[ "\$NOW" == failed ]]; then cat "$WORK/window-answer" >"\$1/answer"; fi
    LAST=\$NOW
  fi
  if [[ -f "$WORK/close-window" ]]; then exit 0; fi
  sleep 0.05
done
EOF
chmod +x "$PROGRESS/update-progress"
cat >"$BREW" <<EOF
#!/usr/bin/env bash
echo "\$1" >>"$CALLS"
sleep 0.3
if [[ "\$1" == upgrade && \$(grep -c '^upgrade$' "$CALLS") -eq 1 ]]; then exit 1; fi
exit 0
EOF
run_with_window() {
  : >"$CALLS"
  : >"$PHASES"
  rm -f "$WORK/close-window"
  TERMMESH_UPDATE_PROGRESS_DIR="$PROGRESS" /bin/bash "$HELPER" "$BREW" term-mesh "$APP" "$GONE_PID"
}
# The next window shares the files, so this one has to be gone first.
close_window() {
  touch "$WORK/close-window"
  while pgrep -f "$PROGRESS/update-progress" >/dev/null; do sleep 0.05; done
}

echo retry >"$WORK/window-answer"
TERMMESH_BREW_TAP_IS_FRESH=1 run_with_window || fail "retried update exited non-zero"
printf 'upgrade\nupdate\nupgrade\n' | diff -u - "$CALLS" \
  || fail "a fresh tap was updated again, or the retry did not refresh it"
printf 'installing\nfailed\ninstalling\n' | diff -u - "$PHASES" || fail "wrong phases for a retry"

# 11. The window of a finished update does not keep the lock.
/bin/bash "$HELPER" "$BREW" term-mesh "$APP" "$GONE_PID" || fail "update beside an old window failed"
[[ "$(grep -c '^upgrade$' "$CALLS")" -eq 3 ]] || fail "an old window kept the next helper out"
close_window

# 12. "Open Previous Version" stops asking.
echo open >"$WORK/window-answer"
run_with_window && fail "a failed update exited zero"
printf 'update\nupgrade\n' | diff -u - "$CALLS" || fail "opening the previous version ran brew again"
close_window

# A finished update reports that the app is opening. The bundle has a plist
# and nothing to run, so `open` refuses it.
cat >"$BREW" <<EOF
#!/usr/bin/env bash
mkdir -p "$APP/Contents"
: >"$APP/Contents/Info.plist"
EOF
run_with_window || fail "a successful update exited non-zero"
for _ in $(seq 20); do grep -q reopening "$PHASES" && break; sleep 0.05; done
printf 'installing\nreopening\n' | diff -u - "$PHASES" || fail "wrong phases for a finished update"
close_window

# The new daemon binary runs once, with --version, so that macOS checks it
# before the relaunched app needs it. A failed update leaves the old one alone.
DAEMON="$APP/Contents/Resources/bin/term-meshd"
mkdir -p "$(dirname "$DAEMON")"
printf '#!/bin/sh\necho "$*" >>"%s"\n' "$WORK/daemon-runs" >"$DAEMON"
chmod +x "$DAEMON"
/bin/bash "$HELPER" "$BREW" term-mesh "$APP" "$GONE_PID" || fail "an update with a daemon binary exited non-zero"
for _ in $(seq 40); do [[ -s "$WORK/daemon-runs" ]] && break; sleep 0.05; done
echo --version | diff -u - "$WORK/daemon-runs" || fail "the new daemon binary was not tried once"
rm -f "$WORK/daemon-runs"
printf '#!/bin/sh\nexit 1\n' >"$BREW"
/bin/bash "$HELPER" "$BREW" term-mesh "$APP" "$GONE_PID" && fail "a failed update exited zero"
sleep 0.5
[[ ! -e "$WORK/daemon-runs" ]] || fail "a failed update ran the daemon binary"
rm -rf "$APP/Contents"
cat >"$BREW" <<EOF
#!/usr/bin/env bash
echo "\$1" >>"$CALLS"
[[ "\$1" != upgrade ]]
EOF

# 13. A window that cannot run does not hold up the update.
printf '#!/bin/sh\nexit 1\n' >"$PROGRESS/update-progress"
run_with_window && fail "a failed update without a window exited zero"
printf 'update\nupgrade\n' | diff -u - "$CALLS" || fail "a missing window changed the update"

echo "PASS: brew upgrade helper runs one upgrade at a time, skips the upgrade without a lock file, relaunches only a complete bundle, switches channels with a rollback, and follows the progress window"
