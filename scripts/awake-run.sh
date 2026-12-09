#!/usr/bin/env bash
# Run a command on a Mac whose display must stay on, such as a measurement or
# an E2E run on mac-sub over SSH.
#
#   scripts/awake-run.sh [--sleep-after] -- <command> [args...]
#
# A screen that sleeps or locks composites the lock screen, not the app, so a
# measurement taken then is meaningless. This script:
#   1. wakes the display. Within the lock grace period
#      (`sysadminctl -screenLock status`) that also clears a pending lock;
#   2. refuses to run while the session is still locked (exit 75), or when
#      the lock state cannot be read (exit 70). Unlock it in person or over
#      Screen Sharing; SSH cannot;
#   3. runs the command with `caffeinate -d -i -w`, so the display stays on
#      only while the command runs. The command is this script's own child: a
#      TERM, INT or HUP sent to this script is passed on to it as TERM, so it
#      can clean up, and this script waits for it to end;
#   4. with --sleep-after, turns the display off when the command ends, so the
#      normal lock delay starts at once. It leaves the display on when someone
#      used the keyboard, mouse or Screen Sharing in the last 5 minutes, so a
#      person working on the Mac is not locked out.
#
# Exits with the command's own status.
set -uo pipefail

sleep_after=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --sleep-after) sleep_after=1; shift ;;
    --) shift; break ;;
    -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
    *) break ;;
  esac
done

if [[ $# -eq 0 ]]; then
  echo "usage: $0 [--sleep-after] -- <command> [args...]" >&2
  exit 64
fi

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "awake-run: macOS only" >&2
  exit 69
fi

# Prints "locked" or "unlocked". The output is captured rather than piped into
# `grep -q`: it is ~94 KB, so grep stopping at the flag would SIGPIPE ioreg and,
# under pipefail, read a locked screen as unlocked.
lock_state() {
  local registry
  registry=$(ioreg -n Root -d1) || return 1
  if [[ "$registry" == *'"CGSSessionScreenIsLocked"=Yes'* ]]; then
    echo locked
  else
    echo unlocked
  fi
}

# Seconds since the last keyboard, mouse or Screen Sharing input. Captured
# before parsing, like lock_state, so ioreg never writes into a closed pipe.
idle_seconds() {
  local hid ns
  hid=$(ioreg -r -c IOHIDSystem -d 1 -k HIDIdleTime) || return 1
  ns=$(awk '/"HIDIdleTime"/ { print $NF; exit }' <<< "$hid")
  [[ "$ns" =~ ^[0-9]+$ ]] || return 1
  echo $((ns / 1000000000))
}

caffeinate -u -t 2
# The lock flag clears a moment after the display wakes.
for attempt in 1 2 3 4 5 6; do
  if ! state=$(lock_state); then
    echo "awake-run: could not read the session lock state from ioreg" >&2
    exit 70
  fi
  [[ "$state" == unlocked ]] && break
  if [[ $attempt -eq 6 ]]; then
    echo "awake-run: the screen is locked past its grace period; unlock it in person or over Screen Sharing, then rerun" >&2
    exit 75
  fi
  sleep 1
done

# The command runs as this script's child and caffeinate only watches it.
# Under `caffeinate -d -i <command>` a TERM killed this script and never
# reached the command, which kept running without its cleanup while the caller
# took the run for ended. An asynchronous command ignores INT, so every signal
# goes on as TERM. `<&0` keeps stdin, which `&` would replace with /dev/null.
# The trap is set before the command starts: a signal that lands between the
# two is kept and passed on as soon as the command's pid is known.
child=
signalled=0
trap 'signalled=1; [[ -n "$child" ]] && kill -TERM "$child" 2>/dev/null' TERM INT HUP
"$@" <&0 &
child=$!
[[ $signalled -eq 1 ]] && kill -TERM "$child" 2>/dev/null
caffeinate -d -i -w "$child" &
# wait returns early, with 128+signal, when a trapped signal arrives; wait
# until the command has ended. Then wait once more: bash keeps the status of a
# child it has reaped, so this returns the command's own status even when the
# last wait was the one cut short.
wait "$child"
while kill -0 "$child" 2>/dev/null; do
  wait "$child"
done
wait "$child"
status=$?
trap - TERM INT HUP

if [[ $sleep_after -eq 1 ]]; then
  if idle=$(idle_seconds) && [[ $idle -lt 300 ]]; then
    echo "awake-run: input ${idle}s ago; leaving the display on for whoever is using this Mac" >&2
  else
    pmset displaysleepnow
  fi
fi
exit "$status"
