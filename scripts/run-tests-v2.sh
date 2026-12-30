#!/usr/bin/env bash
set -euo pipefail

# This runner kills any running term-mesh instances while it exercises the app.
# Keep it guarded to known test hosts/users so it is not run accidentally on a
# daily-driver session. Override with TERMMESH_E2E_ALLOWED_USERS/HOSTS when
# provisioning a new runner.
csv_contains() {
  local csv="$1"
  local needle="$2"
  local item
  IFS=',' read -r -a items <<<"$csv"
  for item in "${items[@]}"; do
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    if [ "$item" = "$needle" ]; then
      return 0
    fi
  done
  return 1
}

CURRENT_USER="$(id -un)"
CURRENT_HOST="$(hostname 2>/dev/null || true)"
CURRENT_HOST_SHORT="$(hostname -s 2>/dev/null || printf '%s' "$CURRENT_HOST")"
ALLOWED_USERS="${TERMMESH_E2E_ALLOWED_USERS:-term-mesh}"
ALLOWED_HOSTS="${TERMMESH_E2E_ALLOWED_HOSTS:-term-mesh-vm,mac-sub,jinwooui-MacBookPro,jinwooui-MacBookPro.local,mac-sub2,mac-sub2.local}"

if ! csv_contains "$ALLOWED_USERS" "$CURRENT_USER" \
  && ! csv_contains "$ALLOWED_HOSTS" "$CURRENT_HOST" \
  && ! csv_contains "$ALLOWED_HOSTS" "$CURRENT_HOST_SHORT"; then
  echo "ERROR: E2E runner is not enabled for this user/host." >&2
  echo "Current: user=$CURRENT_USER host=$CURRENT_HOST short=$CURRENT_HOST_SHORT" >&2
  echo "Allowed users: $ALLOWED_USERS" >&2
  echo "Allowed hosts: $ALLOWED_HOSTS" >&2
  echo "Run via: ./scripts/e2e-remote.sh run mac-sub -- <tests>" >&2
  echo "Or set TERMMESH_E2E_ALLOWED_HOSTS/USERS explicitly for a dedicated runner." >&2
  exit 2
fi

cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rust/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"

preflight_remote_project_fixture() {
  [ "${TERMMESH_E2E_REATTACH_PHASE:-}" = "full" ] || return 0
  [ "${TERMMESH_E2E_REQUIRE_REMOTE_PROJECT:-}" = "1" ] || return 0

  local host="${TERMMESH_E2E_REMOTE_LEADER_HOST:-}"
  local remote_dir="${TERMMESH_E2E_REMOTE_LEADER_DIR:-}"
  local profiles="${TERMMESH_E2E_REMOTE_LEADER_HOST_PROFILE_JSON:-}"
  if [ -z "$host" ] || [ -z "$remote_dir" ] || [ -z "$profiles" ]; then
    echo "ERROR: required remote Project E2E needs host, directory, and seeded host profile JSON." >&2
    return 1
  fi

  local ssh_target
  ssh_target=$(/usr/bin/python3 - "$host" "$profiles" <<'PY'
import json
import sys

host, raw = sys.argv[1:]
try:
    profiles = json.loads(raw)
except (TypeError, ValueError) as exc:
    raise SystemExit(f"invalid remote leader host profile JSON: {exc}")
for profile in profiles:
    target = str(profile.get("sshTarget") or "")
    if target and host == f"ssh:{target}":
        print(target)
        break
else:
    raise SystemExit(f"no seeded profile matches remote host {host!r}")
PY
  ) || return 1

  local remote_dir_q
  printf -v remote_dir_q '%q' "$remote_dir"
  if ! ssh -o BatchMode=yes -o ConnectTimeout=10 "$ssh_target" \
    "git -C $remote_dir_q rev-parse --verify HEAD >/dev/null"; then
    echo "ERROR: remote Project source must be a reachable Git checkout with a committed HEAD: $ssh_target:$remote_dir" >&2
    return 1
  fi
  echo "remote Project fixture ready: host=$host source=$remote_dir"
}

verify_runner_checkout() {
  local expected_ghostty actual_ghostty
  expected_ghostty=$(git ls-tree HEAD ghostty | awk '{print $3}')
  actual_ghostty=$(git -C ghostty rev-parse HEAD 2>/dev/null || true)
  if [ -z "$expected_ghostty" ] || [ "$actual_ghostty" != "$expected_ghostty" ]; then
    echo "ERROR: ghostty submodule is not initialized at the commit pinned by this checkout; run ./scripts/setup.sh." >&2
    return 1
  fi
  if [ ! -d GhosttyKit.xcframework ]; then
    echo "ERROR: GhosttyKit.xcframework is missing; run ./scripts/setup.sh before E2E." >&2
    return 1
  fi
}

verify_runner_checkout

# scripts/e2e-remote.sh gives each runner slot its own DerivedData next to
# its fixed checkout, so a run rebuilds only what changed since the last one.
DERIVED_DATA_PATH="${TERMMESH_E2E_DERIVED_DATA_PATH:-$HOME/Library/Developer/Xcode/DerivedData/term-mesh-tests-v2}"
APP="$DERIVED_DATA_PATH/Build/Products/Debug/term-mesh DEV.app"
CLI="$DERIVED_DATA_PATH/Build/Products/Debug/term-mesh"
DAEMON_BIN="$PWD/daemon/target/release/term-meshd"
E2E_RUN_ID="$$"
APP_SOCK_PATH="${TMPDIR:-/tmp}/term-mesh-e2e-app-${E2E_RUN_ID}.sock"
DAEMON_SOCK_PATH="${TMPDIR:-/tmp}/term-meshd-e2e-${E2E_RUN_ID}.sock"
APP_PEER_SOCKET_PATH="${DAEMON_SOCK_PATH%.sock}-app-peer.sock"
DAEMON_LOG_PATH="/tmp/term-meshd-e2e-${E2E_RUN_ID}.log"
# Mobile remote-control listener (docs/mobile-remote-control.md §9 T7): the
# e2e daemon exposes it on a per-run loopback port in loopback auth mode so
# tests_v2/test_mobile_remote_control.py can drive it without Tailscale.
MOBILE_LISTENER_ADDR="127.0.0.1:$(( 21000 + E2E_RUN_ID % 1000 ))"
E2E_APP_PID=""
E2E_DAEMON_PID=""
E2E_APP_PID_FILE="${TMPDIR:-/tmp}/term-mesh-e2e-app-${E2E_RUN_ID}.pid"
REMOTE_FIXTURE_SSH_TARGET=""
REMOTE_FIXTURE_ROOT=""
# The local daemon inherits TERMMESH_PEER_SCREEN_ENGINE from this script. The
# fixture daemon starts over ssh with its own environment, so it is handed the
# same value; empty selects the daemon's default engine.
REMOTE_FIXTURE_SCREEN_ENGINE="${TERMMESH_PEER_SCREEN_ENGINE:-}"
case "$REMOTE_FIXTURE_SCREEN_ENGINE" in
  ""|vt100|ghostty) ;;
  *) echo "ERROR: TERMMESH_PEER_SCREEN_ENGINE must be vt100 or ghostty" >&2; exit 1 ;;
esac
# Where the peer's agent CLI symlink pointed before this run, when it resolved.
REMOTE_AGENT_CLI_BACKUP=""
REMOTE_AGENT_CLI_PRESENT=0
PYTHON_VENV="$DERIVED_DATA_PATH/python-venv"
PYTHON="$PYTHON_VENV/bin/python3"
SYSTEM_PYTHON="/usr/bin/python3"

stage_remote_relay_fixture() {
  [ "${TERMMESH_E2E_REATTACH_PHASE:-}" = "full" ] || return 0
  [ "${TERMMESH_E2E_REQUIRE_REMOTE_PROJECT:-0}" = "1" ] || return 0
  if [ "${TERMMESH_E2E_STAGE_REMOTE_FIXTURE:-0}" != "1" ]; then
    echo "ERROR: required full relay E2E must set TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1" >&2
    echo "This prevents a stale production daemon from being mistaken for the candidate." >&2
    exit 1
  fi
  REMOTE_FIXTURE_SSH_TARGET="${TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET:-}"
  if [ -z "$REMOTE_FIXTURE_SSH_TARGET" ]; then
    echo "ERROR: TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET is required" >&2
    exit 1
  fi
  local gui_session_owner_fixture="${TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE:-0}"
  case "$gui_session_owner_fixture" in
    0|1) ;;
    *) echo "ERROR: TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE must be 0 or 1" >&2; exit 1 ;;
  esac
  if [ "$gui_session_owner_fixture" = "1" ] \
      && [ "${TERMMESH_E2E_REQUIRE_SESSION_OWNER_REDIRECT:-}" != "1" ]; then
    echo "ERROR: GUI session-owner fixture requires the strict route gate" >&2
    exit 1
  fi

  local candidate_sha expected_sha fixture_id remote_version remote_socket remote_dir profile_socket
  candidate_sha="${TERMMESH_E2E_CANDIDATE_SHA:-}"
  expected_sha="$(git rev-parse HEAD)"
  if [ -z "$candidate_sha" ] || [ "$candidate_sha" != "$expected_sha" ]; then
    echo "ERROR: candidate SHA must equal the exact runner checkout HEAD" >&2
    echo "expected=$expected_sha supplied=${candidate_sha:-<empty>}" >&2
    exit 1
  fi
  # The read-delay hook changes only the local viewer relay, not the staged daemon packages.
  if ! git diff --quiet -- daemon Proto ':(exclude)daemon/term-mesh-peer-relay/src/main.rs' \
    || ! git diff --cached --quiet -- daemon Proto ':(exclude)daemon/term-mesh-peer-relay/src/main.rs'; then
    echo "ERROR: daemon/proto must be clean so the remote fixture proves candidate_sha" >&2
    exit 1
  fi

  # The fixture daemon can repoint the agent CLI link into state that cleanup removes.
  fixture_id="${candidate_sha:0:12}-$E2E_RUN_ID"
  REMOTE_FIXTURE_ROOT="/tmp/term-mesh-release-relay-$fixture_id"
  REMOTE_AGENT_CLI_BACKUP="/tmp/term-mesh-release-relay-cli-$fixture_id"
  cli_check=0
  ssh "$REMOTE_FIXTURE_SSH_TARGET" 'test -x "$HOME/.local/bin/claude"' || cli_check=$?
  # ssh exits 255 when it cannot connect or authenticate (a dead ssh-agent,
  # an unreachable host); that is not a missing CLI on the peer.
  if [ "$cli_check" -eq 255 ]; then
    echo "ERROR: cannot reach the fixture host over ssh: $REMOTE_FIXTURE_SSH_TARGET" >&2
    exit 1
  elif [ "$cli_check" -ne 0 ]; then
    echo "ERROR: peer agent CLI must be executable before staging the fixture" >&2
    exit 1
  fi
  REMOTE_AGENT_CLI_PRESENT=1
  ssh "$REMOTE_FIXTURE_SSH_TARGET" \
    "rm -rf '$REMOTE_AGENT_CLI_BACKUP'; mkdir -p '$REMOTE_AGENT_CLI_BACKUP'; cp -a \"\$HOME/.local/bin/claude\" '$REMOTE_AGENT_CLI_BACKUP/claude'"
  # The lifecycle test is a transport and adoption proof, not a live-provider
  # availability test.  A real Claude process can remain authenticated and
  # idle indefinitely, leaving a task `assigned` without distinguishing the
  # relay path from provider scheduling.  This opt-in fixture speaks Claude's
  # stream-json protocol and returns one deterministic STATUS result per turn.
  # It exists only under this run's private fixture root and cleanup restores
  # the original executable before removing that root.
  if [ "${TERMMESH_E2E_REMOTE_FAKE_CLAUDE:-0}" = "1" ]; then
    fake_claude=$(cat <<'PY' | base64 | tr -d '\n'
#!/usr/bin/env python3
import json
import sys
import threading
import time
import os

if not os.environ.get("TERMMESH_AGENT_ROLE"):
    real = os.path.join(os.path.dirname(os.path.abspath(__file__)), "claude.real")
    os.execv(real, ["claude", *sys.argv[1:]])

def announce_ready():
    while True:
        print(json.dumps({"type": "system", "subtype": "init", "model": "e2e-fake"}), flush=True)
        time.sleep(0.5)

threading.Thread(target=announce_ready, daemon=True).start()

for raw in sys.stdin:
    try:
        event = json.loads(raw)
    except json.JSONDecodeError:
        continue
    if event.get("type") != "user":
        continue
    message = event.get("message") or {}
    text = message.get("content") if isinstance(message, dict) else ""
    if "hostname" not in text.lower() or "pwd" not in text.lower():
        print(json.dumps({"type": "result", "result": "unsupported e2e proof", "is_error": True}), flush=True)
        continue
    print(json.dumps({"type": "user", "message": {"role": "user", "content": text}}), flush=True)
    result = "STATUS: DONE\nFILES: none\nVERIFY: hostname; pwd\nNEXT: NONE\nFULL_REPORT: n/a\n\nhostname and pwd completed"
    print(json.dumps({"type": "assistant", "message": {"content": [{"type": "text", "text": result}]}}), flush=True)
    print(json.dumps({"type": "result", "result": result, "stop_reason": "end_turn", "is_error": False}), flush=True)
PY
    )
    ssh "$REMOTE_FIXTURE_SSH_TARGET" \
      "mkdir -p '$REMOTE_FIXTURE_ROOT/bin'; cp -a '$REMOTE_AGENT_CLI_BACKUP/claude' '$REMOTE_FIXTURE_ROOT/bin/claude.real'; printf '%s' '$fake_claude' | base64 -D > '$REMOTE_FIXTURE_ROOT/bin/claude'; chmod 700 '$REMOTE_FIXTURE_ROOT/bin/claude' '$REMOTE_FIXTURE_ROOT/bin/claude.real'; ln -sfn '$REMOTE_FIXTURE_ROOT/bin/claude' ~/.local/bin/claude"
  fi
  remote_socket="$REMOTE_FIXTURE_ROOT/term-meshd-peer.sock"
  remote_dir="$REMOTE_FIXTURE_ROOT/src"
  profile_socket="$remote_socket"
  if [ "$gui_session_owner_fixture" = "1" ]; then
    profile_socket="$REMOTE_FIXTURE_ROOT/gui-peer.sock"
  fi
  echo "== stage remote candidate fixture ($REMOTE_FIXTURE_SSH_TARGET) =="
  ssh "$REMOTE_FIXTURE_SSH_TARGET" "mkdir -p '$remote_dir'"
  git archive HEAD \
    | ssh "$REMOTE_FIXTURE_SSH_TARGET" \
      "tar -xf - -C '$remote_dir' && cd '$remote_dir' && git init -q && \
       git add -A && git -c user.name=term-mesh-e2e -c user.email=e2e@invalid \
       commit -qm candidate"
  remote_fixture_claude_trust add
  # term-meshd links libghostty-vt. The fixture is a submodule-less archive,
  # so the script takes the SHA from daemon/ghostty-vt/GHOSTTY_SHA.
  ssh "$REMOTE_FIXTURE_SSH_TARGET" \
    "cd '$REMOTE_FIXTURE_ROOT/src' && ./scripts/fetch-libghostty-vt.sh >/dev/null"
  ssh "$REMOTE_FIXTURE_SSH_TARGET" \
    "cd '$REMOTE_FIXTURE_ROOT/src/daemon' && \
     PATH=\"\$HOME/.cargo/bin:\$HOME/.local/bin:/opt/homebrew/opt/rust/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\$PATH\" \
     CARGO_TARGET_DIR=/tmp/term-mesh-release-relay-target \
     cargo build --release --locked -p term-meshd -p term-mesh-cli -p tm-agent-bridge"
  remote_version="$(ssh "$REMOTE_FIXTURE_SSH_TARGET" \
    '/tmp/term-mesh-release-relay-target/release/term-meshd --version' | awk '{print $2}')"
  if [ -z "$remote_version" ]; then
    echo "ERROR: staged remote daemon did not report a version" >&2
    exit 1
  fi
  ssh "$REMOTE_FIXTURE_SSH_TARGET" \
    "mkdir -p '$REMOTE_FIXTURE_ROOT/state' '$REMOTE_FIXTURE_ROOT/runtime'; \
     chmod 700 '$REMOTE_FIXTURE_ROOT' '$REMOTE_FIXTURE_ROOT/state' '$REMOTE_FIXTURE_ROOT/runtime'; \
     env XDG_DATA_HOME='$REMOTE_FIXTURE_ROOT/state' XDG_RUNTIME_DIR='$REMOTE_FIXTURE_ROOT/runtime' \
       TERMMESH_PEER_STATE_DIR='$REMOTE_FIXTURE_ROOT/state/peer-state' \
       TERMMESH_SYNC_KEYCHAIN_DIR='$REMOTE_FIXTURE_ROOT/state/keychain' \
       PATH=/tmp/term-mesh-release-relay-target/release:\$HOME/.cargo/bin:\$HOME/.local/bin:/opt/homebrew/opt/rust/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\$PATH \
       TERMMESH_PEER_SOCKET='$remote_socket' \
       TERMMESH_DAEMON_UNIX_PATH='$REMOTE_FIXTURE_ROOT/term-meshd.sock' \
       TERMMESH_PEER_SCREEN_ENGINE='$REMOTE_FIXTURE_SCREEN_ENGINE' \
       nohup /tmp/term-mesh-release-relay-target/release/term-meshd \
       >'$REMOTE_FIXTURE_ROOT/daemon.log' 2>&1 & echo \$! >'$REMOTE_FIXTURE_ROOT/pid'"
  for _ in {1..120}; do
    if ssh "$REMOTE_FIXTURE_SSH_TARGET" \
      "test -S '$remote_socket' && test -S '$REMOTE_FIXTURE_ROOT/term-meshd.sock'"; then break; fi
    sleep 0.25
  done
  if ! ssh "$REMOTE_FIXTURE_SSH_TARGET" \
    "test -S '$remote_socket' && test -S '$REMOTE_FIXTURE_ROOT/term-meshd.sock'"; then
    echo "ERROR: staged remote daemon sockets did not become ready" >&2
    ssh "$REMOTE_FIXTURE_SSH_TARGET" "tail -100 '$REMOTE_FIXTURE_ROOT/daemon.log'" >&2 || true
    exit 1
  fi
  # The fixture root is removed at cleanup, so its daemon log is the only
  # record of which engine the staged daemon ran. Copy that line here.
  echo "remote fixture $(ssh "$REMOTE_FIXTURE_SSH_TARGET" \
    "grep -m1 -o 'peer screen engine: .*' '$REMOTE_FIXTURE_ROOT/daemon.log'" \
    || echo 'peer screen engine: not reported')"
  export TERMMESH_E2E_REMOTE_LEADER_HOST="ssh:$REMOTE_FIXTURE_SSH_TARGET"
  export TERMMESH_E2E_REMOTE_LEADER_DIR="$remote_dir"
  export TERMMESH_E2E_REMOTE_FIXTURE_PEER_SOCKET="$remote_socket"
  export TERMMESH_E2E_REMOTE_FIXTURE_CANDIDATE_SHA="$candidate_sha"
  export TERMMESH_E2E_REMOTE_FIXTURE_VERSION="v$remote_version"
  export TERMMESH_E2E_REMOTE_LEADER_HOST_PROFILE_JSON
  TERMMESH_E2E_REMOTE_LEADER_HOST_PROFILE_JSON="[{\"id\":\"11111111-1111-4111-8111-111111111111\",\"displayName\":\"release-candidate-relay\",\"sshTarget\":\"$REMOTE_FIXTURE_SSH_TARGET\",\"remoteSocket\":\"$profile_socket\",\"createdAt\":0}]"
}

# Claude Code 2.1.341 asks whether to trust every folder it has not seen, even
# with --dangerously-skip-permissions, and nobody answers that prompt in a
# fixture. It decides by the Git repository root, so trust the fixture's source
# checkout (the Project folder) alone, and remove the entry at cleanup.
remote_fixture_claude_trust() {
  ssh "$REMOTE_FIXTURE_SSH_TARGET" "python3 -I - '$1' '$REMOTE_FIXTURE_ROOT/src'" <<'PY'
import json, os, sys, tempfile, time
action, path = sys.argv[1], os.path.realpath(sys.argv[2])
cfg = os.path.expanduser("~/.claude.json")
if not os.path.exists(cfg):
    if action == "remove":
        sys.exit(0)
    sys.exit("ERROR: no ~/.claude.json on the fixture host: run claude there once and sign in")

def stamp():
    st = os.stat(cfg)
    return st.st_mtime_ns, st.st_size

def apply_once():
    """Change the file once; False when it changed under us and must be redone."""
    before = stamp()
    with open(cfg) as f:
        data = json.load(f)
    projects = data.setdefault("projects", {})
    if action == "add":
        projects.setdefault(path, {})["hasTrustDialogAccepted"] = True
    elif projects.pop(path, None) is None:
        return True
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(cfg), prefix=".claude.json.")
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=2)
    os.chmod(tmp, os.stat(cfg).st_mode & 0o777)
    # Claude Code rewrites this file without a lock. Replace it only if no one
    # wrote it since it was read, so another session's change is not lost.
    if stamp() != before:
        os.unlink(tmp)
        return False
    os.replace(tmp, cfg)
    return True

# An agent that is still exiting writes its own copy of this file back, with
# the entry in it, so removal checks again for a few seconds.
for attempt in range(4 if action == "remove" else 1):
    if attempt:
        time.sleep(2)
    for _ in range(10):
        if apply_once():
            break
        time.sleep(0.2)
    else:
        sys.exit(f"ERROR: ~/.claude.json kept changing; could not {action} the fixture trust entry")
PY
}

cleanup_remote_relay_fixture() {
  [ -n "$REMOTE_FIXTURE_SSH_TARGET" ] || return 0
  [ -n "$REMOTE_FIXTURE_ROOT" ] || return 0
  ssh "$REMOTE_FIXTURE_SSH_TARGET" \
    "for pidfile in '$REMOTE_FIXTURE_ROOT/gui.pid' '$REMOTE_FIXTURE_ROOT/pid'; do \
       if test -f \"\$pidfile\"; then kill \$(cat \"\$pidfile\") 2>/dev/null || true; fi; \
     done; \
     for _ in \$(seq 1 50); do \
       alive=0; \
       for pidfile in '$REMOTE_FIXTURE_ROOT/gui.pid' '$REMOTE_FIXTURE_ROOT/pid'; do \
         if test -f \"\$pidfile\" && kill -0 \$(cat \"\$pidfile\") 2>/dev/null; then alive=1; fi; \
       done; \
       test \"\$alive\" -eq 0 && break; sleep .1; \
     done; \
     current=\$(readlink \"\$HOME/.local/bin/claude\" 2>/dev/null || true); \
     case \"\$current\" in \
       '$REMOTE_FIXTURE_ROOT'/*) \
         rm -f \"\$HOME/.local/bin/claude\"; \
         if [ '$REMOTE_AGENT_CLI_PRESENT' = '1' ]; then \
           cp -a '$REMOTE_AGENT_CLI_BACKUP/claude' \"\$HOME/.local/bin/claude\"; \
         fi;; \
     esac; \
     rm -rf '$REMOTE_FIXTURE_ROOT' '$REMOTE_AGENT_CLI_BACKUP'" \
    >/dev/null 2>&1 || true
  # After the fixture's processes are gone, so no agent writes the entry back.
  remote_fixture_claude_trust remove >/dev/null 2>&1 || true
}

restart_remote_relay_fixture_for_repair() {
  [ -n "$REMOTE_FIXTURE_SSH_TARGET" ] || return 1
  [ -n "$REMOTE_FIXTURE_ROOT" ] || return 1
  ssh "$REMOTE_FIXTURE_SSH_TARGET" \
    "root='$REMOTE_FIXTURE_ROOT'; \
     old=\$(cat \"\$root/pid\"); kill \"\$old\" 2>/dev/null || true; \
     for _ in \$(seq 1 80); do kill -0 \"\$old\" 2>/dev/null || break; sleep .1; done; \
     rm -f \"\$root/term-meshd-peer.sock\" \"\$root/term-meshd.sock\"; \
     env XDG_DATA_HOME=\"\$root/state\" XDG_RUNTIME_DIR=\"\$root/runtime\" \
       TERMMESH_PEER_STATE_DIR='$REMOTE_FIXTURE_ROOT/state/peer-state' \
       TERMMESH_SYNC_KEYCHAIN_DIR='$REMOTE_FIXTURE_ROOT/state/keychain' \
       PATH=/tmp/term-mesh-release-relay-target/release:\$HOME/.cargo/bin:\$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:\$PATH \
       TERMMESH_PEER_SOCKET=\"\$root/term-meshd-peer.sock\" \
       TERMMESH_DAEMON_UNIX_PATH=\"\$root/term-meshd.sock\" \
       TERMMESH_PEER_SCREEN_ENGINE='$REMOTE_FIXTURE_SCREEN_ENGINE' \
       nohup /tmp/term-mesh-release-relay-target/release/term-meshd \
       >\"\$root/daemon.log\" 2>&1 & echo \$! >\"\$root/pid\"; \
     for _ in \$(seq 1 120); do [ -S \"\$root/term-meshd-peer.sock\" ] && exit 0; sleep .25; done; \
     tail -100 \"\$root/daemon.log\" >&2; exit 1"
}

trap 'cleanup_remote_relay_fixture' EXIT
stage_remote_relay_fixture
preflight_remote_project_fixture

# TERMMESH_E2E_PREBUILT=1: scripts/e2e-remote.sh --prebuilt built the app, CLI
# and daemon on the development Mac and placed them where the build below would
# have. They must come from this exact checkout, or the run would test other
# code under this commit's name.
PREBUILT="${TERMMESH_E2E_PREBUILT:-0}"
if [ "$PREBUILT" = "1" ]; then
  prebuilt_sha=$(cat "$DERIVED_DATA_PATH/prebuilt-sha" 2>/dev/null || true)
  if [ "$prebuilt_sha" != "$(git rev-parse HEAD)" ]; then
    echo "ERROR: prebuilt artifacts are for '${prebuilt_sha:-none}', not $(git rev-parse HEAD)" >&2
    exit 1
  fi
  echo "== prebuilt ${prebuilt_sha:0:9} =="
else
echo "== build =="
./scripts/generate-build-info.sh
command -v cargo >/dev/null 2>&1 || { echo "ERROR: cargo not found" >&2; exit 1; }
# term-meshd links the prebuilt libghostty-vt; cargo stops without it.
./scripts/fetch-libghostty-vt.sh >/dev/null
(cd daemon && cargo build --release)
fi
if [ ! -x "$PYTHON" ] \
  || ! grep -q '^home = /usr/bin$' "$PYTHON_VENV/pyvenv.cfg" 2>/dev/null; then
  rm -rf "$PYTHON_VENV"
  "$SYSTEM_PYTHON" -m venv "$PYTHON_VENV"
fi
"$PYTHON" -m pip install --disable-pip-version-check -q -r tests_v2/requirements.txt
# Work around stale explicit-module cache artifacts (notably Sentry headers) that can
# intermittently break incremental VM builds with "file ... has been modified since the
# module file ... was built".
if [ "$PREBUILT" != "1" ]; then
rm -rf "$DERIVED_DATA_PATH/Build/Intermediates.noindex/SwiftExplicitPrecompiledModules" || true
xcodebuild \
  -project GhosttyTabs.xcodeproj \
  -scheme term-mesh \
  -configuration Debug \
  -destination "platform=macOS" \
  -derivedDataPath "$DERIVED_DATA_PATH" \
  build >/dev/null
xcodebuild \
  -project GhosttyTabs.xcodeproj \
  -scheme term-mesh-cli \
  -configuration Debug \
  -destination "platform=macOS" \
  -derivedDataPath "$DERIVED_DATA_PATH" \
  build >/dev/null
fi

if [ ! -d "$APP" ]; then
  echo "ERROR: term-mesh DEV.app not found at expected path: $APP" >&2
  exit 1
fi
if [ ! -x "$CLI" ]; then
  echo "ERROR: term-mesh CLI not found at expected path: $CLI" >&2
  exit 1
fi
# `xcodebuild` copies scripts but not the Rust binaries that an installed app
# exposes under Resources/bin. Tests that found `tm-agent` on the runner PATH
# therefore passed without proving the bundle contract. Materialize the same
# layout as reload/release and re-sign after mutating the app bundle.
APP_BIN_DIR="$APP/Contents/Resources/bin"
mkdir -p "$APP_BIN_DIR"
for bin in term-meshd term-mesh-run tm-agent term-mesh-peer-relay tm-agent-bridge; do
  src="$PWD/daemon/target/release/$bin"
  if [ -x "$src" ]; then
    cp "$src" "$APP_BIN_DIR/$bin"
    chmod +x "$APP_BIN_DIR/$bin"
  fi
done
if [ ! -x "$APP_BIN_DIR/tm-agent" ]; then
  echo "ERROR: bundled tm-agent missing after Cargo build: $APP_BIN_DIR/tm-agent" >&2
  exit 1
fi
/usr/bin/codesign --force --sign - --timestamp=none --generate-entitlement-der "$APP" >/dev/null
export TERMMESH_CLI="$CLI"
export TERMMESH_CLI_BIN="$CLI"

stage_remote_gui_fixture() {
  [ "${TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE:-0}" = "1" ] || return 0
  local archive="${TMPDIR:-/tmp}/term-mesh-e2e-gui-$E2E_RUN_ID.zip"
  /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP" "$archive"
  scp -q "$archive" "$REMOTE_FIXTURE_SSH_TARGET:$REMOTE_FIXTURE_ROOT/gui.zip"
  rm -f "$archive"
  # allowAll: tests drive gui-control.sock over ssh, which is not a descendant of this
  # nohup-launched app; the app and socket live only under this run's private 0700 root.
  ssh "$REMOTE_FIXTURE_SSH_TARGET" \
    "mkdir -p '$REMOTE_FIXTURE_ROOT/gui-bundle' '$REMOTE_FIXTURE_ROOT/gui-state'; \
     /usr/bin/ditto -x -k '$REMOTE_FIXTURE_ROOT/gui.zip' '$REMOTE_FIXTURE_ROOT/gui-bundle'; \
     mv '$REMOTE_FIXTURE_ROOT/gui-bundle/term-mesh DEV.app' '$REMOTE_FIXTURE_ROOT/gui.app'; \
     rm -f '$REMOTE_FIXTURE_ROOT/gui.zip'; \
     /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.termmesh.e2e.release.$E2E_RUN_ID' '$REMOTE_FIXTURE_ROOT/gui.app/Contents/Info.plist'; \
     /usr/bin/codesign --force --sign - --timestamp=none --generate-entitlement-der '$REMOTE_FIXTURE_ROOT/gui.app' >/dev/null; \
     env PROJECT_DIR='$REMOTE_FIXTURE_ROOT/src' \
       TERMMESH_PEER_STATE_DIR='$REMOTE_FIXTURE_ROOT/state/peer-state' \
       TERMMESH_SYNC_KEYCHAIN_DIR='$REMOTE_FIXTURE_ROOT/state/keychain' \
       DAEMON_BINARY_PATH=/tmp/term-mesh-release-relay-target/release/term-meshd \
       TERMMESH_DAEMON_UNIX_PATH='$REMOTE_FIXTURE_ROOT/term-meshd.sock' \
       TERMMESH_PEER_SERVER_PATH='$REMOTE_FIXTURE_ROOT/gui-peer.sock' \
       TERMMESH_SOCKET_PATH='$REMOTE_FIXTURE_ROOT/gui-control.sock' \
       TERMMESH_ALLOW_SOCKET_OVERRIDE=1 TERMMESH_UI_TEST_MODE=1 TERMMESH_SOCKET_MODE=allowAll \
       TERMMESH_E2E_STATE_DIR='$REMOTE_FIXTURE_ROOT/gui-state' \
       TERMMESH_E2E_PEER_RELAY_READ_DELAY_MS='${TERMMESH_E2E_PEER_RELAY_READ_DELAY_MS:-0}' \
       nohup '$REMOTE_FIXTURE_ROOT/gui.app/Contents/MacOS/term-mesh DEV' -AppleLanguages '(en)' \
       >'$REMOTE_FIXTURE_ROOT/gui.log' 2>&1 </dev/null & echo \$! >'$REMOTE_FIXTURE_ROOT/gui.pid'"
  for _ in {1..120}; do
    if ssh "$REMOTE_FIXTURE_SSH_TARGET" \
      "test -S '$REMOTE_FIXTURE_ROOT/gui-peer.sock' && test -S '$REMOTE_FIXTURE_ROOT/gui-control.sock'"; then
      return 0
    fi
    sleep 0.25
  done
  echo "ERROR: staged GUI sockets did not become ready" >&2
  ssh "$REMOTE_FIXTURE_SSH_TARGET" "tail -100 '$REMOTE_FIXTURE_ROOT/gui.log'" >&2 || true
  return 1
}

cleanup() {
  local app_descendants=""
  local relaunched_app_pid=""
  if [ -f "$E2E_APP_PID_FILE" ]; then
    relaunched_app_pid=$(cat "$E2E_APP_PID_FILE" 2>/dev/null || true)
    case "$relaunched_app_pid" in
      ''|*[!0-9]*) ;;
      *) E2E_APP_PID="$relaunched_app_pid" ;;
    esac
  fi
  if [ -n "$E2E_APP_PID" ] && kill -0 "$E2E_APP_PID" 2>/dev/null; then
    local frontier="$E2E_APP_PID" next="" parent child
    while [ -n "$frontier" ]; do
      next=""
      for parent in $frontier; do
        for child in $(ps -axo pid=,ppid= | awk -v p="$parent" '$2 == p { print $1 }'); do
          case " $app_descendants " in *" $child "*) ;; *)
            app_descendants="$app_descendants $child"
            next="$next $child"
          esac
        done
      done
      frontier="$next"
    done
  fi
  local descendants_ps=""
  if [ -n "$app_descendants" ]; then
    # shellcheck disable=SC2086 # one -p per pid
    descendants_ps=$(ps -o pid,ppid,pgid,stat,etime,command $(printf -- '-p %s ' $app_descendants) 2>/dev/null || true)
  fi
  if [ -n "$E2E_APP_PID" ]; then kill "$E2E_APP_PID" 2>/dev/null || true; fi
  if [ -n "$E2E_DAEMON_PID" ]; then kill "$E2E_DAEMON_PID" 2>/dev/null || true; fi
  for _ in {1..30}; do
    { [ -z "$E2E_APP_PID" ] || ! kill -0 "$E2E_APP_PID" 2>/dev/null; } \
      && { [ -z "$E2E_DAEMON_PID" ] || ! kill -0 "$E2E_DAEMON_PID" 2>/dev/null; } \
      && break
    sleep 0.1
  done
  if { [ -n "$E2E_APP_PID" ] && kill -0 "$E2E_APP_PID" 2>/dev/null; } \
      || { [ -n "$E2E_DAEMON_PID" ] && kill -0 "$E2E_DAEMON_PID" 2>/dev/null; }; then
    echo "ERROR: E2E app or daemon survived cleanup: app=${E2E_APP_PID:-none} daemon=${E2E_DAEMON_PID:-none}" >&2
    return 1
  fi
  # SSH relay helpers may daemonize/reparent while the app is terminating.
  # Reap only exact descendants captured before SIGTERM; unrelated developer
  # tunnels are never selected by a broad process-name match.
  for child in $app_descendants; do
    kill -0 "$child" 2>/dev/null || continue
    kill "$child" 2>/dev/null || true
  done
  for _ in {1..30}; do
    local survivors=0
    for child in $app_descendants; do
      kill -0 "$child" 2>/dev/null && survivors=$((survivors + 1))
    done
    [ "$survivors" -eq 0 ] && break
    sleep 0.1
  done
  for child in $app_descendants; do
    if kill -0 "$child" 2>/dev/null; then
      echo "ERROR: app descendant survived E2E cleanup: pid=$child" >&2
      # Who it was before SIGTERM, and who holds the pid now: a pid reused
      # by an unrelated process shows a different command or a short etime.
      echo "  before SIGTERM:" >&2
      printf '%s\n' "$descendants_ps" | awk -v p="$child" 'NR == 1 || $1 == p { print "    " $0 }' >&2
      echo "  now (stat: Z = zombie, T = stopped):" >&2
      ps -o pid,ppid,pgid,stat,etime,command -p "$child" 2>&1 | sed 's/^/    /' >&2 || true
      return 1
    fi
  done
  E2E_APP_PID=""
  E2E_DAEMON_PID=""
  rm -f "$DAEMON_SOCK_PATH"
  rm -f "$APP_SOCK_PATH" "$E2E_APP_PID_FILE" || true
}

# State a test is allowed to destroy. `SessionRestoreSettings.sessionFilePath` is
# deliberately shared by every build on the machine, so without this a test that
# saved for real would overwrite the developer's own session; the same variable
# moves the project declarations to their own defaults suite.
#
# Reset per test, never between the relaunches inside one — a test that restarts
# the app is asserting on exactly this state surviving.
reset_e2e_state() {
  rm -rf "$E2E_STATE_DIR"
  mkdir -p "$E2E_STATE_DIR"
  defaults delete com.termmesh.e2e >/dev/null 2>&1 || true
  if [ -n "${TERMMESH_E2E_REMOTE_LEADER_HOST_PROFILE_JSON:-}" ]; then
    printf '%s\n' "$TERMMESH_E2E_REMOTE_LEADER_HOST_PROFILE_JSON" \
      > "$E2E_STATE_DIR/peer-host-profiles.json"
  fi
}

E2E_STATE_DIR="${TMPDIR:-/tmp}/termmesh-e2e-state.$$"
export TERMMESH_E2E_STATE_DIR="$E2E_STATE_DIR"
export TERMMESH_E2E_REATTACH_STATE="$E2E_STATE_DIR/remote-project-reattach.json"
# macOS ignores XDG_DATA_HOME for the daemon's peer state, so without this the
# E2E daemon (and any daemon the app respawns, which inherits this env) shares
# the production peer-workspaces.json and restores every workspace it holds.
export TERMMESH_PEER_STATE_DIR="$E2E_STATE_DIR/peer-state"
# Standalone unsigned daemons otherwise select the macOS protected Keychain.
# Keep host identity and sync keys private to this run, including app respawns.
export TERMMESH_SYNC_KEYCHAIN_DIR="$E2E_STATE_DIR/keychain"
export TERMMESH_E2E_MOBILE_ADDR="$MOBILE_LISTENER_ADDR"
# A test that relaunches the app respawns this exact binary with this exact env.
export TERMMESH_APP_BIN="$APP/Contents/MacOS/term-mesh DEV"
export TERMMESH_E2E_APP_PID_FILE="$E2E_APP_PID_FILE"
trap 'cleanup; cleanup_remote_relay_fixture; rm -rf "$E2E_STATE_DIR"; defaults delete com.termmesh.e2e >/dev/null 2>&1 || true' EXIT
stage_remote_gui_fixture

launch_and_wait() {
  local preserve_state="${1:-0}"
  cleanup
  if [ "$preserve_state" != "1" ]; then
    reset_e2e_state
  fi
  # cleanup has already waited for this run's previous app and daemon to exit,
  # by PID. Do not wait on the process name: every tagged Debug app on the
  # test Mac is also named "term-mesh DEV", so that wait ran its full 5 s on
  # each launch whenever another session had one open.

  # Force socket mode for deterministic automation runs, independent of prior user settings.
  defaults write com.termmesh.app.debug socketControlMode -string full >/dev/null 2>&1 || true

  TERMMESH_DAEMON_UNIX_PATH="$DAEMON_SOCK_PATH" \
    TERMMESH_PEER_SOCKET="${DAEMON_SOCK_PATH%.sock}-peer.sock" \
    TERM_MESH_HTTP_DISABLED=1 \
    TERM_MESH_MOBILE_ENABLED=1 \
    TERM_MESH_MOBILE_AUTH=loopback \
    TERM_MESH_MOBILE_ADDR="$MOBILE_LISTENER_ADDR" \
    "$DAEMON_BIN" >>"$DAEMON_LOG_PATH" 2>&1 &
  E2E_DAEMON_PID=$!

  # Launch directly with UI test mode enabled so startup follows deterministic test codepaths.
  # Pin the app to English: it otherwise follows the test Mac's system
  # language, and tests match English UI text in the terminal. The argument
  # domain lasts for this process only, so no saved setting changes.
  PROJECT_DIR="$PWD" \
  DAEMON_BINARY_PATH="$PWD/daemon/target/release/term-meshd" \
  TERMMESH_DAEMON_UNIX_PATH="$DAEMON_SOCK_PATH" \
  TERMMESH_PEER_SERVER_PATH="$APP_PEER_SOCKET_PATH" \
  TERMMESH_SOCKET_PATH="$APP_SOCK_PATH" \
  TERMMESH_ALLOW_SOCKET_OVERRIDE=1 \
  TERMMESH_UI_TEST_MODE=1 \
  TERM_MESH_MOBILE_ENABLED=1 \
  TERM_MESH_MOBILE_AUTH=loopback \
  TERM_MESH_MOBILE_ADDR="$MOBILE_LISTENER_ADDR" \
  TERMMESH_E2E_DISABLE_AUTO_REPAIR_PLACEHOLDERS="${TERMMESH_E2E_DISABLE_AUTO_REPAIR_PLACEHOLDERS:-0}" \
  "$APP/Contents/MacOS/term-mesh DEV" -AppleLanguages '(en)' >/dev/null 2>&1 &
  E2E_APP_PID=$!
  printf '%s\n' "$E2E_APP_PID" > "$E2E_APP_PID_FILE"

  SOCK="$APP_SOCK_PATH"
  for _ in {1..120}; do
    if [ -n "$SOCK" ] && [ -S "$SOCK" ]; then
      break
    fi
    sleep 0.25
  done

  if [ -z "$SOCK" ] || [ ! -S "$SOCK" ]; then
    echo "ERROR: Socket not ready (looked for /tmp/term-mesh*.sock)" >&2
    exit 1
  fi
  export TERMMESH_SOCKET_PATH="$SOCK"
  export TERMMESH_SOCKET="$SOCK"

  DAEMON_SOCK=""
  for _ in {1..80}; do
    for candidate in "$DAEMON_SOCK_PATH" "${TMPDIR:-/tmp}/term-meshd.sock" /tmp/term-meshd.sock; do
      if [ -S "$candidate" ]; then
        DAEMON_SOCK="$candidate"
        break
      fi
    done
    if [ -n "$DAEMON_SOCK" ]; then
      break
    fi
    sleep 0.1
  done
  if [ -n "$DAEMON_SOCK" ]; then
  export TERMMESH_DAEMON_SOCKET="$DAEMON_SOCK"
  export TERMMESH_DAEMON_UNIX_PATH="$DAEMON_SOCK"
  export TERMMESH_PEER_SERVER_PATH="$APP_PEER_SOCKET_PATH"
  else
    echo "ERROR: daemon socket not ready: $DAEMON_SOCK_PATH" >&2
    exit 1
  fi

  # Ensure LaunchServices has a visible/main window attached for rendering checks.
  open "$APP" >/dev/null 2>&1 || true
  sleep 0.5

  echo "== wait ready =="
  TERMMESH_E2E_PRESERVE_RELAUNCH_STATE="$preserve_state" "$PYTHON" - <<'PY'
import time
import os
import sys

sys.path.insert(0, os.path.join(os.getcwd(), "tests_v2"))
from termmesh import termmesh  # type: ignore

deadline = time.time() + 30.0
last = None
client = None
while time.time() < deadline:
    try:
        client = termmesh()
        client.connect()
        break
    except Exception as e:
        last = e
        time.sleep(0.1)
else:
    raise SystemExit(f"ERROR: Socket path exists but connect keeps failing: {last}")

workspace_ready = False
while time.time() < deadline:
    try:
        _ = client.current_workspace()
        # Many focus-sensitive tests require the main window to be key.
        # `open "$APP"` does not reliably activate the app when launched from SSH.
        try:
            client.activate_app()
        except Exception:
            pass
        workspace_ready = True
        break
    except Exception as e:
        last = e
        time.sleep(0.1)

if not workspace_ready:
    print(f"WARN: continuing without workspace-ready state: {last}")

# Use a fresh connection to avoid stale-listener races where the first connection succeeds but
# immediate reconnects fail with ECONNREFUSED.
probe_deadline = time.time() + 10.0
while time.time() < probe_deadline:
    probe = None
    try:
        probe = termmesh()
        probe.connect()
        if not probe.ping():
            raise RuntimeError("ping returned false")
        print("ready")
        break
    except Exception as e:
        last = e
        time.sleep(0.1)
    finally:
        if probe is not None:
            try:
                probe.close()
            except Exception:
                pass
else:
    raise SystemExit(f"ERROR: Ready-check reconnect/ping failed: {last}")

# Force a single fresh workspace so startup-state restoration doesn't leave tests
# focused on non-terminal panels (which breaks read_screen/read_terminal_text assumptions)
# or with extra pre-existing workspaces that make ordering-dependent tests flaky.
preserve_relaunch_state = os.environ.get("TERMMESH_E2E_PRESERVE_RELAUNCH_STATE") == "1"
bootstrap_last = None
for _ in range(0 if preserve_relaunch_state else 3):
    try:
        if client is not None:
            try:
                client.close()
            except Exception:
                pass
        client = termmesh()
        client.connect()

        existing_ids = []
        try:
            existing_ids = [row[1] for row in client.list_workspaces() if len(row) >= 2]
        except Exception:
            existing_ids = []

        ws_id = client.new_workspace()
        client.select_workspace(ws_id)

        for old_id in existing_ids:
            if old_id == ws_id:
                continue
            try:
                client.close_workspace(old_id)
            except Exception:
                pass

        surfaces = client.list_surfaces()
        if not surfaces:
            raise RuntimeError("new workspace has no surfaces")
        client.focus_surface(0)
        break
    except Exception as e:
        bootstrap_last = e
        time.sleep(0.2)
else:
    if preserve_relaunch_state:
        bootstrap_last = None
    else:
        raise SystemExit(f"ERROR: Failed to bootstrap fresh terminal workspace: {bootstrap_last}")
if bootstrap_last is not None:
    raise SystemExit(f"ERROR: Failed to bootstrap fresh terminal workspace: {bootstrap_last}")

window_last = None
window_deadline = time.time() + 10.0
while time.time() < window_deadline:
    try:
        health = client.surface_health()
        if any(bool(row.get("in_window")) for row in health):
            break
        client.activate_app()
    except Exception as e:
        window_last = e
    time.sleep(0.1)
else:
    print(f"WARN: no in-window terminal surface detected before test start: {window_last}")

if client is not None:
    try:
        client.close()
    except Exception:
        pass
PY
}

# The retry relaunches the app, and the new app keeps writing the same debug
# log, which rotates once it grows. Copy it first, or the failed attempt's log
# is gone by the time anyone reads the run.
APP_DEBUG_LOG="/tmp/cmux-debug-com.termmesh.app.debug.log"
FAILED_ATTEMPT_LOG_DIR="/tmp/term-mesh-e2e-failed/${E2E_RUN_ID}"

save_failed_attempt_log() {
  local f="$1" n="$2"
  local dest
  dest="$FAILED_ATTEMPT_LOG_DIR/$(basename "$f" .py)-attempt${n}.log"
  local sources=()
  local src
  for src in "$APP_DEBUG_LOG.1" "$APP_DEBUG_LOG"; do
    [ -f "$src" ] && sources+=("$src")
  done
  if [ "${#sources[@]}" -eq 0 ]; then
    echo "NOT SAVED app debug log of failed attempt $n: no log at $APP_DEBUG_LOG"
    return 0
  fi
  if mkdir -p "$FAILED_ATTEMPT_LOG_DIR" && cat "${sources[@]}" > "$dest"; then
    echo "SAVED app debug log of failed attempt $n: $dest (${sources[*]})"
  else
    echo "NOT SAVED app debug log of failed attempt $n: copy to $dest failed"
  fi
}

run_test_with_retry() {
  local f="$1"
  local attempts=3
  if [ "$f" = "tests_v2/test_peer_output_backpressure_recovery.py" ]; then
    attempts=1
  fi
  local n=1
  local output_file
  output_file=$(mktemp "${TMPDIR:-/tmp}/term-mesh-e2e-output.XXXXXX")

  while [ "$n" -le "$attempts" ]; do
    echo "RUN  $f (attempt $n/$attempts)"
    : > "$output_file"
    set +e
    "$PYTHON" "$f" 2>&1 | tee "$output_file"
    local command_status=${PIPESTATUS[0]}
    set -e
    set +e
    ./scripts/classify-test-result.sh "$command_status" "$output_file"
    local classified=$?
    set -e
    if [ "$classified" -eq 0 ] || [ "$classified" -eq 2 ]; then
      rm -f "$output_file"
      return "$classified"
    fi

    save_failed_attempt_log "$f" "$n"
    if [ "$n" -ge "$attempts" ]; then
      rm -f "$output_file"
      return 1
    fi

    echo "WARN: attempt $n failed for $f; relaunching and retrying" >&2
    echo "== relaunch (retry) =="
    launch_and_wait
    n=$((n + 1))
  done

  rm -f "$output_file"
  return 1
}

# Stopping at the first failure means a suite with several pre-existing
# failures can only be surveyed by re-running with a growing exclusion list,
# and every re-run repeats the tests that already passed. `--keep-going`
# collects them in one pass instead. The exit status is unchanged: any
# failure still exits non-zero.
KEEP_GOING="${TERMMESH_E2E_KEEP_GOING:-0}"
# --shard i/n runs the i-th of n parts of the suite, so n test Macs can split
# one suite (scripts/e2e-remote.sh split). The parts are balanced by the run
# times in tests_v2/e2e-durations.tsv; scripts/e2e-shard.py explains how.
SHARD=""
positional=()
expect_shard=0
for arg in "$@"; do
  if [ "$expect_shard" = 1 ]; then
    SHARD="$arg"
    expect_shard=0
    continue
  fi
  case "$arg" in
    --keep-going)
      KEEP_GOING=1
      ;;
    --shard)
      expect_shard=1
      ;;
    --shard=*)
      SHARD="${arg#--shard=}"
      ;;
    *)
      # bash 3.2 (the macOS system bash) has no `+=` on empty arrays under
      # `set -u`, so index explicitly.
      positional[${#positional[@]}]="$arg"
      ;;
  esac
done

if [ "$expect_shard" = 1 ]; then
  echo "ERROR: --shard needs i/n" >&2
  exit 2
fi

echo "== tests (v2) =="
fail=0
if [ "${#positional[@]}" -gt 0 ]; then
  test_files=("${positional[@]}")
else
  test_files=(tests_v2/test_*.py)
fi
if [ -n "$SHARD" ]; then
  shard_i="${SHARD%/*}"
  shard_n="${SHARD#*/}"
  if ! [[ "$SHARD" =~ ^[0-9]+/[0-9]+$ ]]; then
    echo "ERROR: --shard needs i/n, got '$SHARD'" >&2
    exit 2
  fi
  if [ "$shard_n" -lt 1 ] || [ "$shard_i" -lt 1 ] || [ "$shard_i" -gt "$shard_n" ]; then
    echo "ERROR: --shard needs 1 <= i <= n, got '$SHARD'" >&2
    exit 2
  fi
  shard_files=()
  shard_list=$("$SYSTEM_PYTHON" scripts/e2e-shard.py pick "$shard_i/$shard_n" \
    tests_v2/e2e-durations.tsv "${test_files[@]}" 2>"$DERIVED_DATA_PATH/shard.err") \
    || { cat "$DERIVED_DATA_PATH/shard.err" >&2; echo "ERROR: could not split the suite" >&2; exit 2; }
  while IFS= read -r f; do
    [ -n "$f" ] && shard_files[${#shard_files[@]}]="$f"
  done <<< "$shard_list"
  echo "shard $shard_i/$shard_n: ${#shard_files[@]} of ${#test_files[@]} tests, $(cat "$DERIVED_DATA_PATH/shard.err")"
  if [ "${#shard_files[@]}" -eq 0 ]; then
    echo "summary: nothing to run in this shard"
    exit 0
  fi
  test_files=("${shard_files[@]}")
fi

passed=0
skipped=0
failed_tests=()

# `TIME <seconds> <file>` per test, launch and retries included, so
# scripts/e2e-shard.py update can refresh tests_v2/e2e-durations.tsv.
timed_test=""
timed_since=0
note_test_time() {
  if [ -n "$timed_test" ]; then
    echo "TIME $(( $(date +%s) - timed_since )) $timed_test"
  fi
  timed_test="${1:-}"
  timed_since=$(date +%s)
}

for f in "${test_files[@]}"; do
  note_test_time "$f"
  base=$(basename "$f")
  if [ "$base" = "test_ctrl_interactive.py" ]; then
    echo "SKIP $f"
    skipped=$((skipped + 1))
    continue
  fi
  if [ "$base" = "test_runner_skip_accounting.py" ]; then
    echo "RUN  $f (host-safe; no app launch)"
    if "$PYTHON" "$f"; then
      passed=$((passed + 1))
    else
      fail=1
      failed_tests[${#failed_tests[@]}]="$f"
      [ "$KEEP_GOING" = "1" ] || break
    fi
    continue
  fi
  if [ "$base" = "test_remote_project_restart_reattach.py" ] \
    && [ "${TERMMESH_E2E_REATTACH_PHASE:-}" = "full" ]; then
    phase_result() {
      local output_file="$1"
      shift
      set +e
      "$@" 2>&1 | tee "$output_file"
      local command_status=${PIPESTATUS[0]}
      set -e
      set +e
      ./scripts/classify-test-result.sh "$command_status" "$output_file"
      local classified=$?
      set -e
      return "$classified"
    }
    phase_failed=0
    phase_skipped=0
    phase_output=$(mktemp "${TMPDIR:-/tmp}/term-mesh-phase-output.XXXXXX")
    echo "== launch ($base create) =="
    launch_and_wait
    echo "RUN  $f (phase create)"
    set +e
    phase_result "$phase_output" env TERMMESH_E2E_REATTACH_PHASE=create "$PYTHON" "$f"
    create_result=$?
    set -e
    if [ "$create_result" -eq 2 ]; then
      phase_skipped=1
    elif [ "$create_result" -ne 0 ]; then
      echo "FAIL $f (phase create)" >&2
      phase_failed=1
      failed_tests[${#failed_tests[@]}]="$f:create"
    fi
    if [ "$create_result" -eq 0 ]; then
      if [ "${TERMMESH_E2E_REATTACH_STATE_ONLY:-0}" = "1" ]; then
        echo "RUN  $f (phase state-only cleanup)"
        set +e
        phase_result "$phase_output" env TERMMESH_E2E_REATTACH_PHASE=state-only "$PYTHON" "$f"
        state_only_result=$?
        set -e
        if [ "$state_only_result" -eq 2 ]; then
          phase_skipped=1
        elif [ "$state_only_result" -ne 0 ]; then
          echo "FAIL $f (phase state-only cleanup)" >&2
          phase_failed=1
          failed_tests[${#failed_tests[@]}]="$f:state-only"
        fi
        adopt_result=2
      else
      echo "== relaunch ($base adopt; fresh viewer installation) =="
      TERMMESH_PEER_IDENTITY_EPHEMERAL=1 launch_and_wait 1
      echo "RUN  $f (phase adopt/reconnect)"
      set +e
      phase_result "$phase_output" env TERMMESH_E2E_REATTACH_PHASE=adopt \
        TERMMESH_E2E_CROSS_INSTALLATION_VIEWER=1 "$PYTHON" "$f"
      adopt_result=$?
      set -e
      if [ "$adopt_result" -eq 2 ]; then
        phase_skipped=1
      elif [ "$adopt_result" -ne 0 ]; then
        echo "FAIL $f (phase adopt/reconnect)" >&2
        phase_failed=1
        failed_tests[${#failed_tests[@]}]="$f:adopt"
      fi

      if [ "$adopt_result" -eq 0 ]; then
        echo "== relaunch ($base repair; original owner identity) =="
        # Reproduce the production boundary: the owner app is down while the
        # remote daemon restarts, so its first roster already has a durable
        # manifest with missing processes/surfaces.
        cleanup
        restart_remote_relay_fixture_for_repair
        TERMMESH_E2E_DISABLE_AUTO_REPAIR_PLACEHOLDERS=1 launch_and_wait 1
        echo "RUN  $f (phase missing-surface repair)"
        set +e
        phase_result "$phase_output" env TERMMESH_E2E_REATTACH_PHASE=repair "$PYTHON" "$f"
        repair_result=$?
        set -e
        if [ "$repair_result" -eq 2 ]; then
          phase_skipped=1
        elif [ "$repair_result" -ne 0 ]; then
          echo "FAIL $f (phase missing-surface repair)" >&2
          phase_failed=1
          failed_tests[${#failed_tests[@]}]="$f:repair"
        fi
      fi

      fi

      if [ "${TERMMESH_E2E_REATTACH_STATE_ONLY:-0}" != "1" ]; then
      echo "RUN  $f (phase owner cleanup)"
      set +e
      phase_result "$phase_output" env TERMMESH_E2E_REATTACH_PHASE=cleanup "$PYTHON" "$f"
      cleanup_result=$?
      set -e
      if [ "$cleanup_result" -eq 2 ]; then
        phase_skipped=1
      elif [ "$cleanup_result" -ne 0 ]; then
        echo "FAIL $f (phase owner cleanup)" >&2
        phase_failed=1
        failed_tests[${#failed_tests[@]}]="$f:cleanup"
      fi
      fi
    fi
    rm -f "$phase_output"
    if [ "$phase_failed" -ne 0 ]; then
      fail=1
      [ "$KEEP_GOING" = "1" ] || break
      continue
    fi
    if [ "$phase_skipped" -ne 0 ]; then
      skipped=$((skipped + 1))
    else
      passed=$((passed + 1))
    fi
    continue
  fi

  echo "== launch ($base) =="
  launch_and_wait
  if run_test_with_retry "$f"; then
    test_result=0
  else
    test_result=$?
  fi
  if [ "$test_result" -eq 2 ]; then
    skipped=$((skipped + 1))
  elif [ "$test_result" -ne 0 ]; then
    echo "FAIL $f" >&2
    fail=1
    failed_tests[${#failed_tests[@]}]="$f"
    if [ "$KEEP_GOING" != "1" ]; then
      break
    fi
  else
    passed=$((passed + 1))
  fi
done
note_test_time

echo "== summary =="
echo "passed:  $passed"
echo "failed:  ${#failed_tests[@]}"
echo "skipped: $skipped"
if [ "${#failed_tests[@]}" -gt 0 ]; then
  for t in "${failed_tests[@]}"; do
    echo "  FAIL $t"
  done
fi
if [ "$fail" != "0" ] && [ "$KEEP_GOING" != "1" ]; then
  echo "  (stopped at the first failure; pass --keep-going to survey them all)"
fi

echo "== cleanup =="
cleanup

exit "$fail"
