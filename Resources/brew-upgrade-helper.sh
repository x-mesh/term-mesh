#!/bin/bash
# brew-upgrade-helper.sh — runs `brew upgrade --cask <token>` after the
# term-mesh app has fully exited, then relaunches it.
#
# Invoked by BrewSelfUpdater.triggerInstallAndRestart() as a detached
# /bin/bash subprocess immediately before NSApp.terminate. The Swift
# side does NOT wait for this script — it must finish on its own.
#
# Usage: brew-upgrade-helper.sh <brew_path> <cask_token> <app_path> <caller_pid>
#            [<switch_to_cask> <switch_from_cask>]
#
# With the two optional arguments it switches update channels instead of
# upgrading: the stable and preview casks install the same bundle and declare
# conflicts_with on each other, so the installed one has to go before the other
# can install. Both are full tap names (x-mesh/tap/term-mesh[@preview]); a failed
# install reinstalls <switch_from_cask> so the user is not left without an app.
#
# Two optional environment variables, since the argument count selects the mode:
#   TERMMESH_UPDATE_PROGRESS_DIR  directory with the update-progress window and
#                                 its config.json (Sources/BrewUpdate/UpdateProgress.swift).
#                                 Without it, or when the window does not run,
#                                 the helper works without one.
#   TERMMESH_BREW_TAP_IS_FRESH    1 when the app has just run `brew update`.
#
# All output is appended to ~/Library/Logs/term-mesh-brew-upgrade.log.
# The log path is also echoed at startup so callers can find it.
#
# The 4th arg <caller_pid> is the PID of the term-mesh process that spawned
# this helper. We wait for THAT specific PID to exit (via `kill -0`) instead
# of pgrep'ing by name — the latter false-matches when a separate term-mesh
# instance (e.g. /Applications prod build during DEV verification) is running.

set -u

LOG="${HOME}/Library/Logs/term-mesh-brew-upgrade.log"
mkdir -p "$(dirname "$LOG")" 2>/dev/null || true

ts() { date '+%Y-%m-%d %H:%M:%S'; }
log() { printf '[%s] %s\n' "$(ts)" "$*" >>"$LOG"; }

if [[ $# -ne 4 && $# -ne 6 ]]; then
    echo "Usage: $0 <brew_path> <cask_token> <app_path> <caller_pid> [<switch_to_cask> <switch_from_cask>]" >&2
    echo "Logs are written to: $LOG" >&2
    exit 64
fi

BREW="$1"
CASK="$2"
APP="$3"
CALLER_PID="$4"
SWITCH_TO="${5:-}"
SWITCH_FROM="${6:-}"

# One helper at a time. Two `brew upgrade` runs of the same cask race on the
# Caskroom: on 2026-12-02 a late run backed up the bundle an earlier run had
# just installed, removed it from /Applications, failed on the staged copy,
# and could not roll back, leaving an empty /Applications/term-mesh.app.
# The script re-runs itself under lockf(1). The kernel drops the lock when its
# holder exits, even when it is killed, so there is no stale lock to take
# over. -k keeps the lock file, so no helper can lock a file another one is
# about to unlink. The marker file tells a lockf result (73, 75) apart from
# the same exit code coming back from the locked run.
#
# The relaunched app inherits both variables, and so does every helper it
# spawns later. The outer helper deletes the marker when lockf returns, so a
# run counts as locked only while its marker file exists.
if [[ -z "${TERMMESH_BREW_HELPER_LOCKED:-}" || ! -f "${TERMMESH_BREW_HELPER_MARKER:-}" ]]; then
    LOCK_FILE="${HOME}/Library/Caches/term-mesh/brew-upgrade-helper.lock"
    mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || true
    MARKER=$(mktemp "${TMPDIR:-/tmp}/term-mesh-brew-helper.XXXXXX")
    TERMMESH_BREW_HELPER_LOCKED=1 TERMMESH_BREW_HELPER_MARKER="$MARKER" \
        /usr/bin/lockf -k -s -t 0 "$LOCK_FILE" /bin/bash "$0" "$@" 2>>"$LOG"
    RC=$?
    STARTED=$(cat "$MARKER" 2>/dev/null || true)
    rm -f "$MARKER"
    if [[ -n "$STARTED" ]]; then
        exit "$RC"
    fi
    if [[ $RC -eq 75 ]]; then
        log "another helper holds $LOCK_FILE; exiting without touching the install"
        exit 0
    fi
    # No lock means no way to keep a second helper out, so this one must not
    # touch the install either. The app has already quit, so it still waits
    # for the caller and relaunches the build that is there.
    log "ERROR: cannot lock $LOCK_FILE (lockf exit=$RC); skipping the upgrade"
    SKIP_UPGRADE=1
else
    [[ -n "${TERMMESH_BREW_HELPER_MARKER:-}" ]] && echo started >"$TERMMESH_BREW_HELPER_MARKER"
fi

log "=================================================="
log "brew-upgrade-helper start: cask=$CASK app=$APP brew=$BREW pid=$$ caller=$CALLER_PID"

# Defensive validation: caller_pid must be numeric so `kill -0 "$CALLER_PID"`
# can't be tricked by a crafted argument.
if [[ ! "$CALLER_PID" =~ ^[0-9]+$ ]]; then
    log "ERROR: invalid caller pid (not numeric): $CALLER_PID"
    exit 64
fi

if [[ -n "$SWITCH_TO" ]]; then
    CASK_NAME='^x-mesh/tap/term-mesh(@preview)?$'
    if [[ ! "$SWITCH_TO" =~ $CASK_NAME || ! "$SWITCH_FROM" =~ $CASK_NAME || "$SWITCH_TO" == "$SWITCH_FROM" ]]; then
        log "ERROR: invalid channel switch: from=$SWITCH_FROM to=$SWITCH_TO"
        exit 64
    fi
fi

if [[ ! -x "$BREW" ]]; then
    log "ERROR: brew binary not executable: $BREW"
    exit 1
fi

PROGRESS_DIR="${TERMMESH_UPDATE_PROGRESS_DIR:-}"
PROGRESS_PID=""

progress_runs() { [[ -n "$PROGRESS_PID" ]] && kill -0 "$PROGRESS_PID" 2>/dev/null; }

# The window reads the file at any time, so it is replaced, not rewritten.
progress_phase() {
    [[ -n "$PROGRESS_PID" ]] || return 0
    echo "$1" >"$PROGRESS_DIR/phase.new" && mv -f "$PROGRESS_DIR/phase.new" "$PROGRESS_DIR/phase"
}

if [[ -n "$PROGRESS_DIR" && -x "$PROGRESS_DIR/update-progress" ]]; then
    rm -f "$PROGRESS_DIR/phase" "$PROGRESS_DIR/answer"
    "$PROGRESS_DIR/update-progress" "$PROGRESS_DIR" >>"$LOG" 2>&1 &
    PROGRESS_PID=$!
    log "progress window pid=$PROGRESS_PID"
fi

# Wait up to 60s for the calling app's PID to exit. `kill -0 $PID` returns
# success while the process exists; we poll until it disappears.
log "waiting for caller pid=$CALLER_PID to exit (max 60s)…"
WAITED=0
while kill -0 "$CALLER_PID" 2>/dev/null; do
    sleep 0.1
    WAITED=$((WAITED + 1))
    if [[ $WAITED -ge 600 ]]; then
        log "WARN: caller pid=$CALLER_PID still running after 60s; proceeding anyway"
        break
    fi
done

# Settle briefly so brew can move the bundle without a "resource busy" race.
sleep 1

# Refresh the tap metadata BEFORE upgrading. Without this the local tap can be
# stale (it only knows about an intermediate version), so `brew upgrade` jumps
# just one release at a time and the user has to update repeatedly to reach the
# newest version. A fresh `brew update` lets the single upgrade below target the
# true latest cask version. Failure is non-fatal — we still try the upgrade
# against whatever tap state exists.
run_brew() {
    # Homebrew forces colour whenever HOMEBREW_COLOR is set, even to 0, and this
    # script inherits the app's environment; drop it and ask for no colour.
    unset HOMEBREW_COLOR
    if [[ "${TERMMESH_BREW_TAP_IS_FRESH:-}" == 1 ]]; then
        log "skipping $BREW update: the app has just run it"
    else
        log "running: $BREW update (refresh tap so upgrade targets the true latest)"
        HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_COLOR=1 \
            "$BREW" update >>"$LOG" 2>&1 || log "WARN: brew update failed; upgrading against existing tap state"
    fi

    if [[ -n "$SWITCH_TO" ]]; then
        log "switching channel: $BREW uninstall --cask $CASK, then install $SWITCH_TO"
        HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_COLOR=1 \
            "$BREW" uninstall --cask "$CASK" >>"$LOG" 2>&1
        RC=$?
        if [[ $RC -ne 0 ]]; then
            log "ERROR: uninstall of $CASK failed (exit=$RC); the installed channel is unchanged"
        else
            HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_COLOR=1 \
                "$BREW" install --cask "$SWITCH_TO" >>"$LOG" 2>&1
            RC=$?
            if [[ $RC -ne 0 ]]; then
                log "ERROR: install of $SWITCH_TO failed (exit=$RC); reinstalling $SWITCH_FROM"
                HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_COLOR=1 \
                    "$BREW" install --cask "$SWITCH_FROM" >>"$LOG" 2>&1 \
                    || log "ERROR: reinstall of $SWITCH_FROM failed; reinstall with: $BREW install --cask $SWITCH_FROM"
            fi
        fi
    else
        log "running: $BREW upgrade --cask --force $CASK"
        HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_COLOR=1 \
            "$BREW" upgrade --cask --force "$CASK" >>"$LOG" 2>&1
        RC=$?
    fi

    OPERATION="brew upgrade"
    [[ -n "$SWITCH_TO" ]] && OPERATION="channel switch to $SWITCH_TO"
    log "$OPERATION exit=$RC"
}

# Ask in the progress window what to do about a failed update. True for a
# retry. A window that is gone asks nothing, and the installed app opens.
wants_retry() {
    progress_runs || return 1
    rm -f "$PROGRESS_DIR/answer"
    progress_phase failed
    while progress_runs && [[ ! -f "$PROGRESS_DIR/answer" ]]; do sleep 0.2; done
    [[ "$(cat "$PROGRESS_DIR/answer" 2>/dev/null)" == retry ]]
}

if [[ -n "${SKIP_UPGRADE:-}" ]]; then
    RC=1
    log "upgrade skipped; relaunching the installed build at $APP"
else
    progress_phase installing
    run_brew
    while [[ $RC -ne 0 ]] && wants_retry; do
        log "retrying at the user's request"
        progress_phase installing
        # The failure may come from a tap that changed since the app read it.
        TERMMESH_BREW_TAP_IS_FRESH=""
        run_brew
    done
    if [[ $RC -ne 0 ]]; then
        log "ERROR: $OPERATION failed; relaunching the installed build at $APP"
    fi
fi

# A directory alone is not an app: a failed upgrade can leave an empty
# /Applications/term-mesh.app behind. Relaunch only a complete bundle, and by
# path. Asking for the app by name lets Launch Services pick any other copy
# with that name, such as an old Xcode build.
if [[ -f "$APP/Contents/Info.plist" ]]; then
    log "relaunching $APP"
    progress_phase reopening
    # macOS checks a new binary on its first run, which holds up the daemon
    # replacement the relaunched app asks for. --version exits before the
    # daemon starts anything, and the alarm ends a binary that does not.
    if [[ $RC -eq 0 && -x "$APP/Contents/Resources/bin/term-meshd" ]]; then
        /usr/bin/perl -e 'alarm 10; exec @ARGV' "$APP/Contents/Resources/bin/term-meshd" --version </dev/null >/dev/null 2>&1 &
    fi
    env -u TERMMESH_UPDATE_PROGRESS_DIR -u TERMMESH_BREW_TAP_IS_FRESH -u TERMMESH_BREW_HELPER_LOCKED -u TERMMESH_BREW_HELPER_MARKER \
        /usr/bin/open "$APP" >>"$LOG" 2>&1 || log "WARN: open exited non-zero"
else
    log "ERROR: no app bundle at $APP — skipping relaunch; reinstall with: $BREW install --cask --force $CASK"
fi

log "brew-upgrade-helper done"
exit "$RC"
