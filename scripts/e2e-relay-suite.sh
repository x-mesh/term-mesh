#!/usr/bin/env bash
# Run the relay E2E tests that need a staged remote fixture. A plain suite run
# skips them because each needs a fixture host and several environment
# variables; this script runs them in groups through e2e-remote.sh.
#
#   linux        Project reattach and remote leader tests against a Linux peer
#                (a Rust daemon owns the Project there)
#   gui          GUI session-owner tests against a second test Mac
#   localhost    GUI session-owner tests whose fixture is the runner itself
#   scrollback   scrollback browse on an app host, whose queue the app's own
#                write delay overflows, and its continuation above the local
#                scrollback on app and daemon hosts
#   backpressure the bounded-output gate, with the release delay settings
#
# The fixture Mac also runs an E2E app, so this script holds its e2e-remote
# lock for the gui and backpressure groups.
set -uo pipefail

usage() {
  cat <<'EOF'
Usage:
  scripts/e2e-relay-suite.sh [--runner <host>] [--linux-peer <ssh target>]
                             [--mac-peer <host>] [--rev <rev>]
                             [--groups linux,gui,localhost,scrollback,backpressure] [--prebuilt]
                             [--receipt-dir <dir on the runner>]

Defaults: --runner mac-sub2, --linux-peer root@jw11, --mac-peer mac-sub,
--rev HEAD, all groups. The Linux peer needs ~/.local/bin/claude logged in.
The localhost group needs the runner to accept `ssh localhost` with its key.
Exit status is non-zero when any group failed.
--receipt-dir writes the release receipts on the runner: relay.json from the
Project reattach test and backpressure.json from the backpressure gate.
EOF
}

runner="mac-sub2"
linux_peer="root@jw11"
mac_peer="mac-sub"
rev="HEAD"
groups="linux,gui,localhost,scrollback,backpressure"
prebuilt=()
receipt_dir=""
while [ $# -gt 0 ]; do
  case "$1" in
    --runner) runner="${2:?}"; shift 2 ;;
    --linux-peer) linux_peer="${2:?}"; shift 2 ;;
    --mac-peer) mac_peer="${2:?}"; shift 2 ;;
    --rev) rev="${2:?}"; shift 2 ;;
    --groups) groups="${2:?}"; shift 2 ;;
    --prebuilt) prebuilt=(--prebuilt); shift ;;
    --receipt-dir) receipt_dir="${2:?}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "e2e-relay-suite: unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done
case ",$groups," in *,gui,*|*,backpressure,*)
  [ "$runner" != "$mac_peer" ] || { echo "e2e-relay-suite: --runner and --mac-peer must differ for gui and backpressure" >&2; exit 2; }
esac

cd "$(dirname "$0")/.."
sha=$(git rev-parse --verify "$rev^{commit}") || exit 2
run_id="relay-suite-$(date +%Y%m%d-%H%M%S)-${sha:0:9}"

linux_tests=(
  tests_v2/test_remote_project_restart_reattach.py
  tests_v2/test_remote_agent_report_route.py
  tests_v2/test_remote_project_host_matrix_contract.py
  tests_v2/test_ssh_relay_suggestion_opens_relay_pane.py
  tests_v2/test_remote_leader_launch.py
  tests_v2/test_remote_project_name_with_space.py
  tests_v2/test_remote_leader_owner_wake.py
  tests_v2/test_remote_pane_end_vs_detach_linux.py
  tests_v2/test_paste_copied_path_as_file.py
  tests_v2/test_peer_link_opens_from_linux_host.py
)
gui_tests=(
  tests_v2/test_peer_mirror_reconnect_restores_viewer_grid.py
  tests_v2/test_remote_adopted_pane_host_restarted.py
  tests_v2/test_remote_adopted_pane_restart_reattach.py
  tests_v2/test_workspace_team_remote_member_reply.py
  # Last: it stops and restarts the staged GUI host.
  tests_v2/test_peer_mirror_remote_daemon_panes.py
)
localhost_tests=(
  tests_v2/test_peer_ports_project_owner.py
)
common_env=(
  --env TERMMESH_E2E_REQUIRE_REMOTE_PROJECT=1
  --env TERMMESH_E2E_REATTACH_PHASE=full
  --env TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1
  --env "TERMMESH_E2E_CANDIDATE_SHA=$sha"
)
gui_env=(
  --env TERMMESH_E2E_REQUIRE_SESSION_OWNER_REDIRECT=1
  --env TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE=1
  --env "TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET=$mac_peer"
)

# Same lock directory and owner format as e2e-remote.sh, so its `status` and
# `unlock` commands work on it.
locked_peer=""
lock_mac_peer() {
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$mac_peer" bash -s -- "$run_id" "$sha" "$(hostname -s)" <<'REMOTE'
lock="$HOME/work/e2e/lock"
mkdir -p "$HOME/work/e2e"
if ! mkdir "$lock" 2>/dev/null; then
  echo "e2e-relay-suite: $(hostname -s) is held by another run:" >&2
  cat "$lock/owner" 2>/dev/null >&2
  exit 75
fi
printf 'run_id=%s\nsha=%s\norigin=%s:relay-suite fixture\npid=%s\nstarted=%s\nexpires=%s\n' \
  "$1" "$2" "$3" "$$" "$(date +%s)" "$(( $(date +%s) + 180 * 60 ))" > "$lock/owner"
REMOTE
}
unlock_mac_peer() {
  [ -n "$locked_peer" ] || return 0
  if ssh -o BatchMode=yes -o ConnectTimeout=10 "$mac_peer" bash -s -- "$run_id" <<'REMOTE'
lock="$HOME/work/e2e/lock"
[ -d "$lock" ] || exit 0
grep -qx "run_id=$1" "$lock/owner" 2>/dev/null || exit 0
rm -rf "$lock"
REMOTE
  then
    locked_peer=""
  else
    echo "e2e-relay-suite: could not release the lock on $mac_peer; run: ./scripts/e2e-remote.sh unlock $mac_peer" >&2
    status=1
    return 1
  fi
}
trap 'unlock_mac_peer || exit 1' EXIT

IFS=, read -r -a group_list <<<"$groups"
[ "${#group_list[@]}" -gt 0 ] || { echo "e2e-relay-suite: --groups is empty" >&2; exit 2; }
for g in "${group_list[@]}"; do
  case "$g" in
    linux|gui|localhost|scrollback|backpressure) ;;
    *) echo "e2e-relay-suite: unknown group '$g' (linux, gui, localhost, scrollback, backpressure)" >&2; exit 2 ;;
  esac
done

status=0
results=()
run_group() {
  local name="$1"; shift
  echo "== relay suite: $name on $runner =="
  ./scripts/e2e-remote.sh run "$runner" --rev "$sha" ${prebuilt[@]+"${prebuilt[@]}"} "$@"
  local rc=$?
  results+=("$name=$rc")
  [ "$rc" = 0 ] || status=1
}

linux_receipt=() bp_receipt=()
if [ -n "$receipt_dir" ]; then
  ssh -o BatchMode=yes "$runner" mkdir -p "$(printf '%q' "$receipt_dir")" || exit 2
  linux_receipt=(--env "TERMMESH_E2E_RELAY_RECEIPT=$receipt_dir/relay.json")
  bp_receipt=(--env "TERMMESH_E2E_BACKPRESSURE_RECEIPT=$receipt_dir/backpressure.json")
fi

case ",$groups," in *,linux,*)
  run_group linux "${common_env[@]}" ${linux_receipt[@]+"${linux_receipt[@]}"} \
    --env "TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET=$linux_peer" \
    -- --keep-going "${linux_tests[@]}"
esac
case ",$groups," in *,localhost,*)
  run_group localhost "${common_env[@]}" \
    --env TERMMESH_E2E_REQUIRE_SESSION_OWNER_REDIRECT=1 \
    --env TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE=1 \
    --env TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET=localhost \
    -- --keep-going "${localhost_tests[@]}"
esac
case ",$groups," in *,scrollback,*)
  run_group scrollback --env TERMMESH_E2E_PEER_SERVER_WRITE_DELAY_MS=1000 \
    -- --keep-going tests_v2/test_peer_app_host_scrollback_browse.py \
    tests_v2/test_peer_browse_wheel_local_top.py
esac
case ",$groups," in *,gui,*|*,backpressure,*)
  if lock_mac_peer; then
    locked_peer="$mac_peer"
  else
    echo "e2e-relay-suite: could not lock $mac_peer; skipping gui and backpressure" >&2
    results+=("gui=locked" "backpressure=locked"); status=1
  fi
esac
if [ -n "$locked_peer" ]; then
  case ",$groups," in *,gui,*)
    run_group gui "${common_env[@]}" "${gui_env[@]}" -- --keep-going "${gui_tests[@]}"
  esac
  case ",$groups," in *,backpressure,*)
    run_group backpressure "${common_env[@]}" "${gui_env[@]}" ${bp_receipt[@]+"${bp_receipt[@]}"} \
      --env TERMMESH_E2E_PEER_RELAY_READ_DELAY_MS=5 \
      --env TERMMESH_E2E_PEER_SERVER_WRITE_DELAY_MS=1000 \
      -- tests_v2/test_peer_output_backpressure_recovery.py
  esac
fi
unlock_mac_peer
echo "== relay suite ${sha:0:9}: ${results[*]} =="
exit "$status"
