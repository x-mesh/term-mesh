#!/usr/bin/env bash
# Behavioral tests for reload.sh's reclaim/deletion helpers.
#
# These functions `rm -rf` directories, and the only check on them used to be
# `bash -n` — which proves the file parses and nothing else. Every case here
# corresponds to a way one of them was observed to delete the wrong thing.
#
# Run: ./scripts/test-reload-cleanup.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); echo "  ok   — $1"; }
no() { FAIL=$((FAIL + 1)); echo "  FAIL — $1" >&2; }
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (want '$3', got '$2')"; fi; }

# Each case gets a fresh sandbox and a fresh source of the helpers, so a
# function that mutates global state cannot leak into the next one.
sandbox() {
  SB="$(mktemp -d)"
  export TERMMESH_RELOAD_TMP_ROOT="$SB/tmp"
  export TERMMESH_BUILD_CACHE_ROOT="$SB/cache"
  export HOME="$SB/home"
  mkdir -p "$TERMMESH_RELOAD_TMP_ROOT" "$TERMMESH_BUILD_CACHE_ROOT" \
    "$HOME/Library/Application Support/term-mesh"
  # shellcheck source=/dev/null
  TERMMESH_RELOAD_LIB_ONLY=1 source "$SCRIPT_DIR/reload.sh"
}

seed_tag() {
  local tag="$1"
  mkdir -p "${TAG_TMP_ROOT}/term-mesh-${tag}/Build" "${CARGO_TARGET_ROOT}/${tag}/release"
  : > "${TAG_TMP_ROOT}/term-mesh-debug-${tag}.log"
  : > "${TAG_TMP_ROOT}/term-mesh-debug-${tag}.sock"
  : > "$HOME/Library/Application Support/term-mesh/term-meshd-dev-${tag}.sock"
  mkdir -p "$HOME/Library/Application Support/term-mesh/term-meshd-dev-${tag}-state"
  : > "$HOME/Library/Application Support/term-mesh/term-meshd-dev-${tag}-state/peer-workspaces.json"
  mkdir -p "$HOME/Library/Application Support/term-mesh/term-meshd-dev-${tag}-state/app"
  : > "$HOME/Library/Application Support/term-mesh/term-meshd-dev-${tag}-state/app/session.json"
}

echo "safe_managed_tag_path"
(
  sandbox
  safe_managed_tag_path "${TAG_TMP_ROOT}/term-mesh-alpha" && r=yes || r=no
  check "accepts a managed tag path" "$r" "yes"
  safe_managed_tag_path "${TAG_TMP_ROOT}/term-mesh-a/../../etc" && r=yes || r=no
  check "rejects traversal out of the managed root" "$r" "no"
  safe_managed_tag_path "${TAG_TMP_ROOT}/term-mesh-" && r=yes || r=no
  check "rejects an empty tag" "$r" "no"
  safe_managed_tag_path "/somewhere/else/term-mesh-alpha" && r=yes || r=no
  check "rejects a path outside the managed root" "$r" "no"
  ln -s /etc "${TAG_TMP_ROOT}/term-mesh-linked"
  safe_managed_tag_path "${TAG_TMP_ROOT}/term-mesh-linked" && r=yes || r=no
  check "rejects a symlinked tag directory" "$r" "no"
  exit $FAIL
) || FAIL=$((FAIL + $?))

echo "remove_tag_artifacts"
(
  sandbox
  seed_tag alpha
  seed_tag beta
  remove_tag_artifacts alpha
  [[ -e "${TAG_TMP_ROOT}/term-mesh-alpha" ]] && r=yes || r=no
  check "removes the tag's derived data" "$r" "no"
  [[ -e "${CARGO_TARGET_ROOT}/alpha" ]] && r=yes || r=no
  check "removes the tag's cargo target" "$r" "no"
  [[ -e "$HOME/Library/Application Support/term-mesh/term-meshd-dev-alpha.sock" ]] && r=yes || r=no
  check "removes the tag's daemon socket" "$r" "no"
  [[ -e "$HOME/Library/Application Support/term-mesh/term-meshd-dev-alpha-state" ]] && r=yes || r=no
  check "removes the tag's peer state directory" "$r" "no"
  [[ -d "${TAG_TMP_ROOT}/term-mesh-beta" && -d "${CARGO_TARGET_ROOT}/beta" ]] && r=yes || r=no
  check "leaves another tag untouched" "$r" "yes"
  [[ -f "$HOME/Library/Application Support/term-mesh/term-meshd-dev-beta-state/peer-workspaces.json" ]] && r=yes || r=no
  check "leaves another tag's peer state untouched" "$r" "yes"

  # A tag's peer state directory sits under Application Support, so a link
  # planted there must not lead the removal into another directory.
  mkdir -p "$SB/state-outside"; : > "$SB/state-outside/keep"
  seed_tag stlinked
  rm -rf "$HOME/Library/Application Support/term-mesh/term-meshd-dev-stlinked-state"
  ln -s "$SB/state-outside" "$HOME/Library/Application Support/term-mesh/term-meshd-dev-stlinked-state"
  remove_tag_artifacts stlinked
  [[ -e "$SB/state-outside/keep" ]] && r=yes || r=no
  check "does not follow a symlinked peer state directory" "$r" "yes"
  [[ -L "$HOME/Library/Application Support/term-mesh/term-meshd-dev-stlinked-state" ]] && r=yes || r=no
  check "removes the symlinked peer state directory's link itself" "$r" "no"
  tag_artifacts_exist stlinked && r=yes || r=no
  check "a cleaned tag with a linked peer state is no longer an artifact" "$r" "no"

  # The cargo target lives under a different root than the guarded path, so it
  # gets its own component check rather than inheriting the first one.
  mkdir -p "$SB/outside"; : > "$SB/outside/keep"
  ln -s "$SB/outside" "${CARGO_TARGET_ROOT}/linked"
  seed_tag linked
  rm -rf "${CARGO_TARGET_ROOT}/linked" 2>/dev/null || true
  ln -s "$SB/outside" "${CARGO_TARGET_ROOT}/linked"
  remove_tag_artifacts linked
  [[ -e "$SB/outside/keep" ]] && r=yes || r=no
  check "does not follow a symlinked cargo target out of the cache root" "$r" "yes"
  exit $FAIL
) || FAIL=$((FAIL + $?))

echo "reclaim_tag_build"
(
  sandbox
  mkdir -p "${TAG_TMP_ROOT}/term-mesh-release-0.273.0/Build"
  out="$(reclaim_tag_build release-0.273.0 release-0-273-0)" && rc=0 || rc=$?
  check "a dotted release dir is reclaimed by its raw name" "$rc" "0"
  [[ -e "${TAG_TMP_ROOT}/term-mesh-release-0.273.0" ]] && r=yes || r=no
  check "the dotted release dir is gone" "$r" "no"
  check "reports the name it removed" "$out" "reclaimed tagged build release-0.273.0"
  exit $FAIL
) || FAIL=$((FAIL + $?))

(
  sandbox
  seed_tag bystander
  out="$(reclaim_tag_build gone gone)" && rc=0 || rc=$?
  check "a missing tag build is not an error" "$rc" "0"
  [[ "$out" == "nothing to reclaim:"* ]] && r=yes || r=no
  check "a missing tag build says nothing to reclaim" "$r" "yes"
  [[ -d "${TAG_TMP_ROOT}/term-mesh-bystander" && -d "${CARGO_TARGET_ROOT}/bystander" ]] && r=yes || r=no
  check "a missing tag build removes nothing else" "$r" "yes"
  exit $FAIL
) || FAIL=$((FAIL + $?))

(
  sandbox
  mkdir -p "${TAG_TMP_ROOT}/term-mesh-release-0-273-0/Build" \
    "${TAG_TMP_ROOT}/term-mesh-release-0.273.0/Build"
  out="$(reclaim_tag_build release-0.273.0 release-0-273-0)" || true
  [[ -e "${TAG_TMP_ROOT}/term-mesh-release-0-273-0" || -e "${TAG_TMP_ROOT}/term-mesh-release-0.273.0" ]] && r=yes || r=no
  check "both the slug and the dotted dir are reclaimed" "$r" "no"
  check "both reclaimed names are reported" "$out" "reclaimed tagged build release-0-273-0 release-0.273.0"
  exit $FAIL
) || FAIL=$((FAIL + $?))

(
  sandbox
  mkdir -p "${TAG_TMP_ROOT}/term-mesh-alpha.1/Build"
  out="$(reclaim_tag_build alpha alpha)" && rc=0 || rc=$?
  [[ "$rc" == 0 && "$out" == "nothing to reclaim:"* ]] && r=yes || r=no
  check "an unsanitized tag never falls back to another dir" "$r" "yes"
  [[ -d "${TAG_TMP_ROOT}/term-mesh-alpha.1" ]] && r=yes || r=no
  check "the unrelated dotted dir survives" "$r" "yes"
  exit $FAIL
) || FAIL=$((FAIL + $?))

(
  sandbox
  mkdir -p "${TAG_TMP_ROOT}/term-mesh-prod/Build"
  reclaim_tag_build prod prod >/dev/null 2>&1 && rc=0 || rc=$?
  check "refuses the Makefile prod build" "$rc" "1"
  [[ -d "${TAG_TMP_ROOT}/term-mesh-prod/Build" ]] && r=yes || r=no
  check "the prod build survives" "$r" "yes"
  exit $FAIL
) || FAIL=$((FAIL + $?))

(
  sandbox
  mkdir -p "$SB/outside"; : > "$SB/outside/keep"
  ln -s "$SB/outside" "${TAG_TMP_ROOT}/term-mesh-linked"
  out="$(reclaim_tag_build linked linked 2>/dev/null)" && rc=0 || rc=$?
  check "refuses a symlinked tag dir with status 1" "$rc" "1"
  [[ "$out" != *reclaimed* && -e "$SB/outside/keep" ]] && r=yes || r=no
  check "a refused tag dir is neither removed nor reported reclaimed" "$r" "yes"
  exit $FAIL
) || FAIL=$((FAIL + $?))

(
  sandbox
  mkdir -p "${CARGO_TARGET_ROOT}/cargoonly/release"
  out="$(reclaim_tag_build cargoonly cargoonly)" && rc=0 || rc=$?
  [[ "$rc" == 0 && "$out" == "reclaimed tagged build cargoonly" ]] && r=yes || r=no
  check "a tag whose derived data is gone still reclaims its other artifacts" "$r" "yes"
  [[ ! -e "${CARGO_TARGET_ROOT}/cargoonly" ]] && r=yes || r=no
  check "the cargo target of that tag is removed" "$r" "yes"
  exit $FAIL
) || FAIL=$((FAIL + $?))

(
  sandbox
  : > "${TAG_TMP_ROOT}/term-mesh-debug-logonly.log"
  out="$(reclaim_tag_build logonly logonly)" && rc=0 || rc=$?
  [[ "$rc" == 0 && ! -e "${TAG_TMP_ROOT}/term-mesh-debug-logonly.log" ]] && r=yes || r=no
  check "a tag with only its debug log left has the log reclaimed" "$r" "yes"
  exit $FAIL
) || FAIL=$((FAIL + $?))

(
  sandbox
  mkdir -p "${TAG_TMP_ROOT}/term-mesh-foo/Build"
  tag_cleanup_refusal Foo foo 2>/dev/null && r=allowed || r=refused
  check "an uppercase tag is not refused for its own slug directory" "$r" "allowed"
  exit $FAIL
) || FAIL=$((FAIL + $?))

(
  sandbox
  mkdir -p "$SB/outside"
  ln -s "$SB/outside" "${TAG_TMP_ROOT}/term-mesh-linked"
  ln -s "$SB/outside" "${TAG_TMP_ROOT}/term-mesh-dotted.1"
  tag_cleanup_refusal prod prod 2>/dev/null && r=allowed || r=refused
  check "cleanup refuses prod before touching anything" "$r" "refused"
  tag_cleanup_refusal linked linked 2>/dev/null && r=allowed || r=refused
  check "cleanup refuses a symlinked tag dir before touching anything" "$r" "refused"
  tag_cleanup_refusal dotted.1 dotted-1 2>/dev/null && r=allowed || r=refused
  check "cleanup refuses a symlinked dotted dir before touching anything" "$r" "refused"
  tag_cleanup_refusal fresh fresh 2>/dev/null && r=allowed || r=refused
  check "cleanup allows a tag with no directory yet" "$r" "allowed"
  exit $FAIL
) || FAIL=$((FAIL + $?))

echo "list_stale_tags"
(
  sandbox
  mkdir -p "${TAG_TMP_ROOT}/term-mesh-prod/Build" "${TAG_TMP_ROOT}/term-mesh-alpha/Build" \
    "${TAG_TMP_ROOT}/term-mesh-release-0.273.0/Build"
  out="$(list_stale_tags current | sort | tr '\n' ' ')"
  check "lists tags and dotted release dirs, never prod" "$out" "alpha release-0.273.0 "
  exit $FAIL
) || FAIL=$((FAIL + $?))

echo "reclaim_ended_tag_sessions"
(
  sandbox
  seed_tag ghost
  mkdir -p "$TAG_SESSION_ROOT"
  echo 999999 > "${TAG_SESSION_ROOT}/ghost.session"   # a PID that is not running
  tag_is_running() { return 1; }
  path_in_use() { return 1; }
  reclaim_ended_tag_sessions other >/dev/null
  [[ -e "${TAG_TMP_ROOT}/term-mesh-ghost" ]] && r=yes || r=no
  check "reclaims a tag whose session really ended" "$r" "no"
  exit $FAIL
) || FAIL=$((FAIL + $?))

(
  sandbox
  seed_tag live
  mkdir -p "$TAG_SESSION_ROOT"
  # The manifest holds a stale PID — the app relaunched without refreshing it.
  echo 999999 > "${TAG_SESSION_ROOT}/live.session"
  tag_is_running() { [[ "$1" == "live" ]]; }
  path_in_use() { return 1; }
  reclaim_ended_tag_sessions other >/dev/null
  [[ -d "${TAG_TMP_ROOT}/term-mesh-live" ]] && r=yes || r=no
  check "keeps a tag whose app is still running despite a stale manifest PID" "$r" "yes"
  exit $FAIL
) || FAIL=$((FAIL + $?))

(
  sandbox
  seed_tag socketed
  mkdir -p "$TAG_SESSION_ROOT"
  echo 999999 > "${TAG_SESSION_ROOT}/socketed.session"
  tag_is_running() { return 1; }
  path_in_use() { return 0; }
  reclaim_ended_tag_sessions other >/dev/null
  [[ -d "${TAG_TMP_ROOT}/term-mesh-socketed" ]] && r=yes || r=no
  check "keeps a tag whose daemon socket is still in use" "$r" "yes"
  exit $FAIL
) || FAIL=$((FAIL + $?))

echo "cleanup_failed_build"
(
  sandbox
  seed_tag working
  TAG_SLUG=working
  DERIVED_DATA="${TAG_TMP_ROOT}/term-mesh-working"
  MANAGED_DERIVED=1
  BUILD_LAUNCHED=0
  DERIVED_PREEXISTING=1        # the build that is already working
  tag_is_running() { return 1; }
  (exit 1); cleanup_failed_build 2>/dev/null || true
  [[ -d "${TAG_TMP_ROOT}/term-mesh-working" ]] && r=yes || r=no
  check "a failed rebuild keeps the previous build's derived data" "$r" "yes"
  exit $FAIL
) || FAIL=$((FAIL + $?))

(
  sandbox
  seed_tag fresh
  TAG_SLUG=fresh
  DERIVED_DATA="${TAG_TMP_ROOT}/term-mesh-fresh"
  MANAGED_DERIVED=1
  BUILD_LAUNCHED=0
  DERIVED_PREEXISTING=0        # this run created it
  tag_is_running() { return 1; }
  (exit 1); cleanup_failed_build 2>/dev/null || true
  [[ -e "${TAG_TMP_ROOT}/term-mesh-fresh" ]] && r=yes || r=no
  check "a first build that failed is reclaimed" "$r" "no"
  exit $FAIL
) || FAIL=$((FAIL + $?))

(
  sandbox
  seed_tag running
  TAG_SLUG=running
  DERIVED_DATA="${TAG_TMP_ROOT}/term-mesh-running"
  MANAGED_DERIVED=1
  BUILD_LAUNCHED=0
  DERIVED_PREEXISTING=0
  tag_is_running() { return 0; }   # an app is live in that directory anyway
  (exit 1); cleanup_failed_build 2>/dev/null || true
  [[ -d "${TAG_TMP_ROOT}/term-mesh-running" ]] && r=yes || r=no
  check "never reclaims while that tag's app is running" "$r" "yes"
  exit $FAIL
) || FAIL=$((FAIL + $?))

(
  sandbox
  seed_tag aborted
  TAG_SLUG=aborted
  DERIVED_DATA="${TAG_TMP_ROOT}/term-mesh-aborted"
  MANAGED_DERIVED=1
  BUILD_LAUNCHED=0
  DERIVED_PREEXISTING=0
  RELOAD_FINISHED=0            # bash 3.2 set -u abort: the trap sees status 0
  tag_is_running() { return 1; }
  (exit 0); cleanup_failed_build 2>/dev/null && rc=0 || rc=$?
  check "an unfinished run exits nonzero even when the trap sees status 0" "$rc" "1"
  [[ -e "${TAG_TMP_ROOT}/term-mesh-aborted" ]] && r=yes || r=no
  check "an unfinished first build is reclaimed" "$r" "no"
  exit $FAIL
) || FAIL=$((FAIL + $?))

(
  sandbox
  seed_tag finished
  TAG_SLUG=finished
  DERIVED_DATA="${TAG_TMP_ROOT}/term-mesh-finished"
  MANAGED_DERIVED=1
  BUILD_LAUNCHED=1
  DERIVED_PREEXISTING=0
  RELOAD_FINISHED=1
  tag_is_running() { return 1; }
  (exit 0); cleanup_failed_build 2>/dev/null && rc=0 || rc=$?
  check "a finished run keeps status 0" "$rc" "0"
  [[ -d "${TAG_TMP_ROOT}/term-mesh-finished" ]] && r=yes || r=no
  check "a finished run keeps its build" "$r" "yes"
  exit $FAIL
) || FAIL=$((FAIL + $?))

echo "tag_peer_state_dir"
(
  sandbox
  check "names a per-tag directory beside the tag's daemon socket" "$(tag_peer_state_dir alpha)" \
    "$HOME/Library/Application Support/term-mesh/term-meshd-dev-alpha-state"
  mkdir -p "$(tag_peer_state_dir onlystate)"
  tag_artifacts_exist onlystate && r=yes || r=no
  check "a leftover peer state directory counts as a tag artifact" "$r" "yes"
  ln -s "$SB/nowhere" "$(tag_peer_state_dir danglingstate)"
  tag_artifacts_exist danglingstate && r=yes || r=no
  check "a dangling peer state link counts as a tag artifact" "$r" "yes"
  check "keeps the tag app's own state inside its peer state directory" "$(tag_app_state_dir alpha)" \
    "$HOME/Library/Application Support/term-mesh/term-meshd-dev-alpha-state/app"
  exit $FAIL
) || FAIL=$((FAIL + $?))

echo "Debug tag launch environment"
(
  sandbox
  ALLOW_ALL=0
  USER_ENV=("TERMMESH_E2E_STATE_DIR=$SB/caller-state")
  TAG_SLUG=alpha
  TERMMESH_DAEMON_SOCKET="$SB/daemon.sock"
  TERMMESH_DEBUG_LOG="$SB/debug.log"

  # Exercise the launch argument assembly without building or opening an app.
  launch_fragment="$SB/debug-launch.sh"
  awk '
    /^# Build optional env vars for the open command/ { emit=1 }
    /^# `open` returns before LaunchServices/ { exit }
    emit { print }
  ' "$SCRIPT_DIR/reload.sh" > "$launch_fragment"
  open_clean() {
    state_dir=""
    local arg
    for arg in "$@"; do
      if [[ "$arg" == TERMMESH_E2E_STATE_DIR=* ]]; then
        state_dir="${arg#*=}"
      fi
    done
  }

  for TERMMESH_SOCKET in "$SB/app.sock" ""; do
    state_dir=""
    # shellcheck source=/dev/null
    source "$launch_fragment"
    check "tag app state overrides the caller's state at open_clean (socket: ${TERMMESH_SOCKET:-unset})" \
      "$state_dir" "$(tag_app_state_dir alpha)"
  done
  exit $FAIL
) || FAIL=$((FAIL + $?))

echo
if [[ "$FAIL" -eq 0 ]]; then
  echo "reload cleanup: all checks passed"
  exit 0
fi
echo "reload cleanup: ${FAIL} check(s) failed" >&2
exit 1
