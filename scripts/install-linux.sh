#!/usr/bin/env bash
# Install term-meshd as a systemd service on Linux.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/x-mesh/term-mesh/main/scripts/install-linux.sh | bash
#
# Service scope is chosen automatically: a per-user service (systemctl
# --user) when the user's systemd bus is reachable, otherwise a system
# service (/etc/systemd/system) when running as root. The daemon runs as the
# SSH/login account by default: a sudo install uses SUDO_USER, while a direct
# root login uses root. That keeps SSH preparation, project ownership, PATH,
# HOME, and pane processes under one identity. Set TERMMESH_SERVICE_USER to
# opt into a different system-service account.
# Hosts with no per-user bus — non-interactive ssh sessions and older
# systemd such as RHEL/CentOS 7's 219 — take the root/system path; a
# non-root run there stops with instructions instead of half-installing.
#
# Re-running this script is safe: it replaces the binary and unit file and
# preserves existing peer.env choices. A running daemon becomes the new binary
# in place and keeps its shells when only the binary changed; otherwise the
# service restarts. Missing installer-owned socket defaults are added during
# upgrade.
#
# Env overrides:
#   TERMMESH_INSTALL_TAG   Release tag to install (default: latest)
#   TERMMESH_INSTALL_REPO  GitHub repo to fetch from (default: x-mesh/term-mesh)
#   TERMMESH_INSTALL_PREFIX Install directory override (defaults: ~/.local/bin
#                           for user scope, /usr/local/bin for system scope)
#   TERMMESH_SERVICE_USER   Account for a system service (default: the
#                           connecting account; SUDO_USER under sudo)
#   TERMMESH_INSTALL_HARDEN Systemd hardening for system scope (default: 0)
#
# What this does NOT do: pick surfaces to expose. Socket defaults are scoped
# to systemd's runtime directories and can be overridden in peer.env.
set -euo pipefail

REPO="${TERMMESH_INSTALL_REPO:-x-mesh/term-mesh}"
TAG="${TERMMESH_INSTALL_TAG:-latest}"
PREFIX_OVERRIDE="${TERMMESH_INSTALL_PREFIX:-}"
BIN_NAME="term-meshd"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

resolve_connecting_user() {
  local install_uid=$1 current_user=$2 sudo_user=${3:-} sudo_uid=${4:-}
  if [[ "$install_uid" == 0 && "$current_user" == root \
    && -n "$sudo_user" && "$sudo_user" != root \
    && -n "$sudo_uid" && "$sudo_uid" != 0 ]]; then
    printf '%s\n' "$sudo_user"
  else
    printf '%s\n' "$current_user"
  fi
}

# ProtectHome=true empties /home, /root and /run/user for the service. That
# is free hardening when the daemon's own home is elsewhere — the account this
# installer creates lives in /var/lib/term-mesh — and it silently breaks the
# daemon when its home is one of those paths: the pane cannot read ~/.cache,
# so a pasted file staged over SSH is invisible to the agent that was handed
# its path, and ~/.term-mesh is not writable either.
#
# So decide on the home directory, not on which account it belongs to. The
# account that connects over SSH always has such a home, and an existing
# account named through TERMMESH_SERVICE_USER may well have one too.
resolve_protect_home() {
  case "${1:-}" in
    /home|/home/*|/root|/root/*|/run/user/*) printf 'false\n' ;;
    *) printf 'true\n' ;;
  esac
}

# Lets the account-selection contract run on macOS/CI without touching a
# service manager or filesystem. The full installer simulation remains in
# scripts/test-install-linux.sh.
if [[ "${TERMMESH_INSTALL_LIB_ONLY:-0}" == 1 ]]; then
  return 0 2>/dev/null || exit 0
fi

[[ "$(uname -s)" == "Linux" ]] || die "this script installs a Linux systemd service; run it on a Linux host"
command -v systemctl >/dev/null 2>&1 || die "systemctl not found — this script requires systemd"
command -v curl >/dev/null 2>&1 || die "curl not found"
command -v tar >/dev/null 2>&1 || die "tar not found"

# Select the scope before writing any files. The paths and ownership form a
# security boundary: a system service must not execute a root-owned daemon
# with root's HOME/config merely because the user bus happened to be absent.
INSTALL_UID=$(id -u)
CONNECTING_USER=$(resolve_connecting_user \
  "$INSTALL_UID" "$(id -un)" "${SUDO_USER:-}" "${SUDO_UID:-}")
SERVICE_USER="${TERMMESH_SERVICE_USER:-$CONNECTING_USER}"
if [[ "$INSTALL_UID" != 0 ]] && systemctl --user show-environment >/dev/null 2>&1; then
  SERVICE_SCOPE=user
  PREFIX="${PREFIX_OVERRIDE:-$HOME/.local/bin}"
  CONFIG_DIR="$HOME/.config/term-mesh"
  UNIT_DIR="$HOME/.config/systemd/user"
  UNIT_PATH="${UNIT_DIR}/${BIN_NAME}.service"
  ENV_FILE="${CONFIG_DIR}/peer.env"
  WANTED_BY=default.target
  PEER_SOCKET_DEFAULT="/run/user/$(id -u)/tm-peer.sock"
  CONTROL_SOCKET_DEFAULT="/run/user/$(id -u)/term-meshd.sock"
  systemctl_scoped() { systemctl --user "$@"; }
elif [[ "$INSTALL_UID" == 0 ]]; then
  SERVICE_SCOPE=system
  PREFIX="${PREFIX_OVERRIDE:-/usr/local/bin}"
  CONFIG_DIR=/etc/term-mesh
  UNIT_DIR=/etc/systemd/system
  UNIT_PATH="${UNIT_DIR}/${BIN_NAME}.service"
  ENV_FILE="${CONFIG_DIR}/peer.env"
  WANTED_BY=multi-user.target
  PEER_SOCKET_DEFAULT=/run/term-mesh/tm-peer.sock
  CONTROL_SOCKET_DEFAULT=/run/term-mesh/term-meshd.sock
  systemctl_scoped() { systemctl "$@"; }
  log "installing a system service as ${SERVICE_USER}"
else
  die "cannot reach your user systemd bus, so 'systemctl --user' will not work here.
This host has no per-user systemd session — common over non-interactive
ssh, and on older systemd (e.g. RHEL/CentOS 7). Either:
  • run it through sudo; the system service will still run as this SSH user:
        curl -fsSL https://raw.githubusercontent.com/${REPO}/main/scripts/install-linux.sh | sudo env TERMMESH_SERVICE_USER=$(whoami) bash
    or ask an administrator to set TERMMESH_SERVICE_USER=${SERVICE_USER}, or
  • start a lingering login session first:
        loginctl enable-linger $(whoami)
    then reconnect and re-run, so the --user bus exists."
fi

if [[ -n "${TERMMESH_INSTALL_HARDEN+x}" ]]; then
  case "$TERMMESH_INSTALL_HARDEN" in
    0|1) INSTALL_HARDEN="$TERMMESH_INSTALL_HARDEN" ;;
    *) die "TERMMESH_INSTALL_HARDEN must be 0 or 1" ;;
  esac
elif [[ "$SERVICE_SCOPE" == system && -f "$ENV_FILE" ]] \
  && grep -q '^[[:space:]]*TERMMESH_INSTALL_HARDEN=' "$ENV_FILE"; then
  existing_harden=$(sed -n 's/^[[:space:]]*TERMMESH_INSTALL_HARDEN=//p' "$ENV_FILE" \
    | tail -n 1 | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/^"//;s/"$//')
  case "$existing_harden" in
    0|1) INSTALL_HARDEN="$existing_harden" ;;
    *) die "${ENV_FILE} contains an invalid TERMMESH_INSTALL_HARDEN value: ${existing_harden}" ;;
  esac
else
  INSTALL_HARDEN=0
fi

if [[ "$SERVICE_SCOPE" == user && "$INSTALL_HARDEN" == 1 ]]; then
  log "TERMMESH_INSTALL_HARDEN=1 ignored (user scope)"
fi

# Normalize uname -m to the arch suffix release-linux.yml publishes assets
# under (x86_64 / aarch64). Some distros report arm64 for the same thing.
case "$(uname -m)" in
  x86_64|amd64) ARCH=x86_64 ;;
  aarch64|arm64) ARCH=aarch64 ;;
  *) die "unsupported architecture: $(uname -m) (term-mesh publishes x86_64 and aarch64 only)" ;;
esac

if [[ "$TAG" == "latest" ]]; then
  # Resolve the redirect from /releases/latest rather than hitting the API
  # (no auth needed, no rate-limit-sensitive JSON parsing dependency).
  TAG=$(curl -fsSL -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest" | sed 's#.*/tag/##')
  [[ -n "$TAG" ]] || die "could not resolve the latest release tag for ${REPO}"
fi
log "installing ${REPO} ${TAG} (${ARCH})"

ASSET="term-meshd-linux-${ARCH}.tar.gz"
BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

log "downloading ${ASSET}"
curl -fsSL -o "${WORK_DIR}/${ASSET}" "${BASE_URL}/${ASSET}" \
  || die "download failed — does ${TAG} have a Linux ${ARCH} asset? https://github.com/${REPO}/releases/tag/${TAG}"

if curl -fsSL -o "${WORK_DIR}/${ASSET}.sha256" "${BASE_URL}/${ASSET}.sha256" 2>/dev/null; then
  log "verifying checksum"
  (cd "$WORK_DIR" && sha256sum -c "${ASSET}.sha256") \
    || die "checksum verification failed — the downloaded asset is corrupt or tampered"
else
  log "warning: no .sha256 asset published for this release; skipping checksum verification"
fi

log "extracting"
tar -xzf "${WORK_DIR}/${ASSET}" -C "$WORK_DIR"
[[ -f "${WORK_DIR}/${BIN_NAME}" ]] || die "archive did not contain a '${BIN_NAME}' binary"

# Smoke-test the binary before wiring any service around it. `--version`
# exits before the daemon starts (main.rs), but the dynamic linker runs
# first — so a glibc-too-old host fails here with the exact "GLIBC_x.y
# not found" it would fail with at service start. Catching it now means a
# clear message instead of a service that flaps in the background.
if ! smoke_out=$("${WORK_DIR}/${BIN_NAME}" --version 2>&1); then
  die "the installed ${BIN_NAME} cannot run on this host:

  ${smoke_out}

This is almost always a glibc that is too old: the release binary is
built against a glibc 2.17 floor (RHEL/CentOS 7 and newer). Check this
host with 'ldd --version'. If it is older than 2.17 there is no
supported binary for it yet; on a supported host re-run this installer."
fi
log "binary runs: ${smoke_out}"

# The CLI ships in the same archive as of 0.170.2. Optional on purpose: an
# older tag's archive holds only the daemon, and installing one of those must
# still work rather than dying on a file that release never built.
CLI_NAME="tm-agent"
CLI_PRESENT=0
if [[ -f "${WORK_DIR}/${CLI_NAME}" ]]; then
  if ! cli_smoke_out=$("${WORK_DIR}/${CLI_NAME}" --version 2>&1); then
    die "the bundled ${CLI_NAME} cannot run on this host:

  ${cli_smoke_out}

Same cause as the daemon check above — see 'ldd --version'."
  fi
  CLI_PRESENT=1
  log "cli runs: ${cli_smoke_out}"
else
  log "warning: this release's archive carries no ${CLI_NAME}; leaving any existing one in place"
fi

# The bridge lets this host run codex / kiro / cursor / agy agents as native
# panels instead of raw terminal panes. It has to live HERE rather than on the
# viewer: the bridge owns the agent process, so running it on the Mac would
# make every agent a child of that Mac's ssh and kill them all when it
# disconnects. Installed beside the daemon, the agents belong to this machine
# and survive the viewer going away.
#
# Optional for the same reason as the CLI: an older tag's archive does not
# carry it, and installing one of those must still work.
#
# No --version smoke test. The bridge is spoken to over a pipe and has no
# version flag; the daemon check above already proved this host's glibc, which
# is all such a test would have caught.
BRIDGE_NAME="tm-agent-bridge"
BRIDGE_PRESENT=0
if [[ -f "${WORK_DIR}/${BRIDGE_NAME}" ]]; then
  BRIDGE_PRESENT=1
  log "bridge present in archive"
else
  log "warning: this release's archive carries no ${BRIDGE_NAME}; agents on codex/kiro/cursor/agy will stay plain terminal panes"
fi

# A scope switch must not leave two daemons serving different sockets. Stop,
# disable, and remove the old unit only after the replacement has downloaded
# and passed its smoke test. If cleanup cannot be done safely, fail closed
# before installing or starting the new scope.
if [[ "$SERVICE_SCOPE" == user && -e /etc/systemd/system/${BIN_NAME}.service ]]; then
  log "removing previous system-scope service"
  command -v sudo >/dev/null 2>&1 \
    || die "a system ${BIN_NAME} service exists but sudo is unavailable; refusing to start a duplicate daemon. Ask an administrator to disable/remove the system unit, then re-run."
  sudo -n systemctl disable --now "${BIN_NAME}.service" \
    || die "could not stop/disable the previous system service non-interactively; it remains installed and no user service was created. Ask an administrator to remove it, then re-run."
  sudo -n rm -f /etc/systemd/system/${BIN_NAME}.service
  sudo -n systemctl daemon-reload \
    || die "removed the old unit but could not reload the system manager; resolve that manager before re-running"
fi

if [[ "$SERVICE_SCOPE" == system ]]; then
  [[ "$SERVICE_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] \
    || die "TERMMESH_SERVICE_USER must be a simple system account name"
  if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
    command -v useradd >/dev/null 2>&1 \
      || die "useradd not found; create the '${SERVICE_USER}' system account first"
  fi

  # When invoked through sudo, HOME may be either root's home or the calling
  # user's home. Resolve the account explicitly so a prior user unit cannot
  # be missed. Commands target that user's bus without granting the daemon
  # any of root's privileges.
  command -v getent >/dev/null 2>&1 || die "getent not found; cannot safely locate the previous user's service"
  PREVIOUS_USER=${SUDO_USER:-root}
  PREVIOUS_UID=$(id -u "$PREVIOUS_USER")
  PREVIOUS_HOME=$(getent passwd "$PREVIOUS_USER" | awk -F: '{print $6}')
  [[ -n "$PREVIOUS_HOME" ]] || die "could not resolve home directory for ${PREVIOUS_USER}"
  PREVIOUS_USER_UNIT="${PREVIOUS_HOME}/.config/systemd/user/${BIN_NAME}.service"
  systemctl_previous_user() {
    if [[ "$PREVIOUS_USER" == root ]]; then
      systemctl --user "$@"
    else
      command -v runuser >/dev/null 2>&1 \
        || die "runuser is required to remove ${PREVIOUS_USER}'s previous user service"
      runuser -u "$PREVIOUS_USER" -- env \
        HOME="$PREVIOUS_HOME" \
        XDG_RUNTIME_DIR="/run/user/${PREVIOUS_UID}" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${PREVIOUS_UID}/bus" \
        systemctl --user "$@"
    fi
  }
  if [[ -e "$PREVIOUS_USER_UNIT" ]]; then
    log "removing previous user-scope service for ${PREVIOUS_USER}"
    systemctl_previous_user disable --now "${BIN_NAME}.service" \
      || die "the previous user service exists but ${PREVIOUS_USER}'s user bus is unreachable. Start that user's bus, disable/remove the user unit, and re-run; refusing to start a duplicate daemon."
    rm -f "$PREVIOUS_USER_UNIT"
    systemctl_previous_user daemon-reload \
      || die "removed the old unit but could not reload ${PREVIOUS_USER}'s user manager; resolve that manager before re-running"
  fi

  if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
    log "creating unprivileged system account ${SERVICE_USER}"
    useradd --system --home-dir /var/lib/term-mesh --create-home \
      --shell /sbin/nologin "$SERVICE_USER"
  fi
  SERVICE_GROUP=$(id -gn "$SERVICE_USER")
  SERVICE_HOME=$(getent passwd "$SERVICE_USER" | awk -F: '{print $6}')
  [[ -n "$SERVICE_HOME" ]] \
    || die "could not resolve home directory for service account ${SERVICE_USER}"
fi

# What the running service looks like before this script changes anything.
# A restart ends every shell the daemon holds; replace_in_place below uses
# these to decide whether the daemon can become the new binary instead.
# `show --value` is absent on systemd 219 (RHEL/CentOS 7), so strip the key.
service_main_pid() {
  local line
  line=$(systemctl_scoped show -p MainPID "${BIN_NAME}.service" 2>/dev/null || true)
  line=${line#MainPID=}
  [[ "$line" =~ ^[1-9][0-9]*$ ]] && echo "$line" || echo 0
}
RUNNING_PID=0
RUNNING_EXE=
RUNNING_SOCKET=
if systemctl_scoped is-active --quiet "${BIN_NAME}.service" 2>/dev/null; then
  RUNNING_PID=$(service_main_pid)
fi
if [[ "$RUNNING_PID" != 0 ]]; then
  # The installer below unlinks the old file, so the link then reads
  # "<path> (deleted)"; read it now.
  RUNNING_EXE=$(readlink "/proc/${RUNNING_PID}/exe" 2>/dev/null || true)
  if running_env=$(tr '\0' '\n' < "/proc/${RUNNING_PID}/environ" 2>/dev/null); then
    running_var() { printf '%s\n' "$running_env" | sed -n "s/^$1=//p" | tail -n 1; }
    # The daemon's own default_socket_path: the configured path, else the
    # runtime dir, else TMPDIR, else /tmp.
    RUNNING_SOCKET=$(running_var TERMMESH_DAEMON_UNIX_PATH)
    if [[ -z "$RUNNING_SOCKET" ]]; then
      socket_dir=$(running_var XDG_RUNTIME_DIR)
      [[ -n "$socket_dir" ]] || socket_dir=$(running_var TMPDIR)
      RUNNING_SOCKET="${socket_dir:-/tmp}/term-meshd.sock"
    fi
  fi
fi
UNIT_BEFORE=$(cat "$UNIT_PATH" 2>/dev/null || true)
ENV_BEFORE=$(cat "$ENV_FILE" 2>/dev/null || true)

mkdir -p "$PREFIX"
install -m 0755 "${WORK_DIR}/${BIN_NAME}" "${PREFIX}/${BIN_NAME}"
log "installed ${PREFIX}/${BIN_NAME}"

if [[ "$CLI_PRESENT" == 1 ]]; then
  install -m 0755 "${WORK_DIR}/${CLI_NAME}" "${PREFIX}/${CLI_NAME}"
  log "installed ${PREFIX}/${CLI_NAME}"
fi

if [[ "$BRIDGE_PRESENT" == 1 ]]; then
  install -m 0755 "${WORK_DIR}/${BRIDGE_NAME}" "${PREFIX}/${BRIDGE_NAME}"
  log "installed ${PREFIX}/${BRIDGE_NAME}"
fi

# term-mesh launches agents through a FIXED PATH, and it is not this script's
# PATH: `$HOME/.local/bin` comes first and `/usr/local/bin` last (see
# `PeerHostReadiness.binDirs`). A copy left in an earlier directory keeps
# winning no matter what lands here, so the host runs one version and reports
# another. Checking `$PATH` alone misses it completely — root's PATH usually
# has no `~/.local/bin`, so the copy that actually wins is invisible from
# here. That is not hypothetical: installing 0.170.2 onto two peers left both
# running the 0.170.1 copies in `~/.local/bin`, and nothing said so.
#
# Naming it is the whole job. Deleting someone else's binary is not this
# script's call.
TERMMESH_SEARCH_DIRS=(
  "$HOME/.local/bin" "$HOME/.cargo/bin" "$HOME/bin" "$HOME/go/bin"
  "$HOME/.bun/bin" "$HOME/.npm-global/bin" "$HOME/.npm-packages/bin"
  /opt/homebrew/bin /usr/local/bin
)
for name in "$BIN_NAME" "$CLI_NAME" "$BRIDGE_NAME"; do
  [[ "$name" == "$CLI_NAME" && "$CLI_PRESENT" != 1 ]] && continue
  [[ "$name" == "$BRIDGE_NAME" && "$BRIDGE_PRESENT" != 1 ]] && continue
  winner=
  for dir in "${TERMMESH_SEARCH_DIRS[@]}"; do
    if [[ -x "$dir/$name" ]]; then winner="$dir/$name"; break; fi
  done
  [[ -z "$winner" || "$winner" == "${PREFIX}/${name}" ]] && continue
  # The bridge has no --version (it is spoken to over a pipe), so asking would
  # print a usage error where a version belongs. Naming the path is the whole
  # point of this warning either way.
  if [[ "$name" == "$BRIDGE_NAME" ]]; then
    winner_version="no version flag"
  else
    winner_version=$("$winner" --version 2>&1 | head -1)
  fi
  log "warning: term-mesh will run ${winner} (${winner_version}),"
  log "         not the ${name} just installed at ${PREFIX}/${name}"
  log "         it searches \$HOME/.local/bin before ${PREFIX} — remove or replace the older copy"
done

case ":$PATH:" in
  *":${PREFIX}:"*) ;;
  *) log "note: ${PREFIX} is not on your PATH — add 'export PATH=\"${PREFIX}:\$PATH\"' to your shell profile if you want to run term-meshd directly" ;;
esac

mkdir -p "$CONFIG_DIR"
if [[ ! -f "$ENV_FILE" ]]; then
  log "writing default config to ${ENV_FILE}"
  cat > "$ENV_FILE" <<EOF
# term-meshd peer-host config, loaded by ${UNIT_PATH}.
# Edit this file, then restart the service (see the install output below).

# Required for the peer server to start at all (opt-in — see main.rs).
TERMMESH_PEER_SOCKET=${PEER_SOCKET_DEFAULT}

# JSON-RPC control plane used by tm-agent and host health checks. Keep this
# path under /run when systemd hardening is enabled.
TERMMESH_DAEMON_UNIX_PATH=${CONTROL_SOCKET_DEFAULT}

# One "name=command" pair per line. Omit this entirely for a single
# default "\$SHELL -l" surface named "shell". Example:
# TERMMESH_PEER_SURFACES=shell=/bin/bash -l
# logs=journalctl -f
EOF
else
  log "keeping existing config at ${ENV_FILE}"
  # Upgrade configs written before the control socket was pinned. Preserve an
  # explicit operator choice; only fill the previously absent managed key.
  existing_control=$(sed -n 's/^TERMMESH_DAEMON_UNIX_PATH=//p' "$ENV_FILE" | tail -n 1 | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/^"//;s/"$//')
  if [[ -z "$existing_control" ]]; then
    log "adding control socket path to existing config: ${CONTROL_SOCKET_DEFAULT}"
    sed -i '/^[[:space:]]*TERMMESH_DAEMON_UNIX_PATH=/d' "$ENV_FILE"
    cat >> "$ENV_FILE" <<EOF

# Added by install-linux.sh: reachable outside the service's PrivateTmp.
TERMMESH_DAEMON_UNIX_PATH=${CONTROL_SOCKET_DEFAULT}
EOF
  fi
  # A config left over from a different scope can point the socket somewhere
  # this service can't bind — most often a /run/user/<uid> path inherited by
  # a now-system service, where that dir does not exist. Warn loudly rather
  # than silently rewriting the user's surfaces/socket choices.
  if [[ "$SERVICE_SCOPE" == system ]]; then
    existing_sock=$(sed -n 's/^TERMMESH_PEER_SOCKET=//p' "$ENV_FILE" | tail -n 1 | tr -d '"'"'"' ')
    if [[ "$existing_sock" == /run/user/* ]]; then
      log "warning: ${ENV_FILE} sets TERMMESH_PEER_SOCKET=${existing_sock}, which a"
      log "         system service cannot create. Edit it to ${PEER_SOCKET_DEFAULT}"
      log "         (and keep RuntimeDirectory=term-mesh in the unit), then restart."
    fi
    existing_control=$(sed -n 's/^TERMMESH_DAEMON_UNIX_PATH=//p' "$ENV_FILE" | tail -n 1 | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/^"//;s/"$//')
    if [[ "$INSTALL_HARDEN" == 1 && "$existing_control" == /tmp/* ]]; then
      log "warning: ${ENV_FILE} sets TERMMESH_DAEMON_UNIX_PATH=${existing_control}, but"
      log "         PrivateTmp hides that socket from tm-agent and health probes."
      log "         Set it to ${CONTROL_SOCKET_DEFAULT}, then restart."
    fi
  fi
fi
if [[ "$SERVICE_SCOPE" == system ]]; then
  if grep -q '^[[:space:]]*TERMMESH_INSTALL_HARDEN=' "$ENV_FILE"; then
    sed -i "s/^[[:space:]]*TERMMESH_INSTALL_HARDEN=.*/TERMMESH_INSTALL_HARDEN=${INSTALL_HARDEN}/" "$ENV_FILE"
  else
    cat >> "$ENV_FILE" <<EOF

# Added by install-linux.sh: opt-in systemd service hardening.
TERMMESH_INSTALL_HARDEN=${INSTALL_HARDEN}
EOF
  fi
fi
if [[ "$SERVICE_SCOPE" == system ]]; then
  chown root:"$SERVICE_GROUP" "$CONFIG_DIR" "$ENV_FILE"
  chmod 0750 "$CONFIG_DIR"
  chmod 0640 "$ENV_FILE"
fi

mkdir -p "$UNIT_DIR"
if [[ "$SERVICE_SCOPE" == system ]]; then
  HARDENING_DIRECTIVES=
  if [[ "$INSTALL_HARDEN" == 1 ]]; then
    PROTECT_HOME=$(resolve_protect_home "$SERVICE_HOME")
    HARDENING_DIRECTIVES="NoNewPrivileges=true
PrivateTmp=true
CapabilityBoundingSet=
ProtectSystem=full
ProtectHome=${PROTECT_HOME}"
    log "systemd hardening enabled: relay shells see /usr and /etc as read-only and cannot use sudo"
  fi
  cat > "$UNIT_PATH" <<EOF
[Unit]
Description=term-mesh peer host
After=network.target

[Service]
EnvironmentFile=-${ENV_FILE}
ExecStart=${PREFIX}/${BIN_NAME}
User=${SERVICE_USER}
Group=${SERVICE_GROUP}
Environment=HOME=${SERVICE_HOME}
RuntimeDirectory=term-mesh
UMask=0077
${HARDENING_DIRECTIVES}
Restart=always
RestartSec=2
# The daemon bounds its own teardown (SHUTDOWN_BUDGET in term-meshd) and exits
# once that budget is spent. This backstop only has to sit above it. Leaving it
# at the distro default of 90s is what made one stuck step cost 90 seconds of
# relay downtime.
TimeoutStopSec=45

[Install]
WantedBy=${WANTED_BY}
EOF
else
  cat > "$UNIT_PATH" <<EOF
[Unit]
Description=term-mesh peer host
After=network.target

[Service]
EnvironmentFile=-${ENV_FILE}
ExecStart=${PREFIX}/${BIN_NAME}
Restart=always
RestartSec=2
# See the system unit above: the daemon owns the teardown bound, this is only
# the backstop above it.
TimeoutStopSec=45

[Install]
WantedBy=${WANTED_BY}
EOF
fi
log "wrote ${UNIT_PATH}"

# Have the running daemon become the just-installed binary in place
# (`daemon.replace`, docs/daemon-live-replace.md). It keeps its pid, so systemd
# sees no restart, and its shells keep running. Returns 1, after saying why,
# whenever a restart has to do the job instead.
replace_in_place() {
  [[ "$RUNNING_PID" != 0 ]] || return 1
  local cli="${PREFIX}/${CLI_NAME}"
  local reason=
  # tm-agent waits up to 150s; the app runs this script under a 180s ssh
  # limit, and a cut there would leave the old image running beside the new
  # file. A replacement takes seconds, so give up early and restart.
  local bound=()
  command -v timeout >/dev/null 2>&1 && bound=(timeout 60)
  if [[ "$CLI_PRESENT" != 1 ]]; then
    reason="this release carries no ${CLI_NAME}"
  elif [[ "$UNIT_BEFORE" != "$(cat "$UNIT_PATH")" || "$ENV_BEFORE" != "$(cat "$ENV_FILE")" ]]; then
    # The new image keeps the old process's environment and unit settings.
    reason="the unit or ${ENV_FILE} changed, and only a restart applies them"
  elif [[ "${RUNNING_EXE% (deleted)}" != "${PREFIX}/${BIN_NAME}" ]]; then
    reason="the service runs ${RUNNING_EXE:-an unreadable binary}, not ${PREFIX}/${BIN_NAME}"
  elif [[ ! -S "$RUNNING_SOCKET" ]]; then
    # tm-agent would fall back to another daemon's socket.
    reason="its control socket ${RUNNING_SOCKET:-(unknown)} is not there"
  fi
  if [[ -z "$reason" ]]; then
    local out
    if out=$(TERMMESH_DAEMON_SOCKET="$RUNNING_SOCKET" ${bound[@]+"${bound[@]}"} "$cli" daemon replace "${PREFIX}/${BIN_NAME}" 2>&1) \
      && [[ "$out" == *"pid ${RUNNING_PID},"* ]] \
      && [[ "$(service_main_pid)" == "$RUNNING_PID" ]]; then
      log "updated ${BIN_NAME}.service in place, keeping its shells: ${out}"
      return 0
    fi
    reason="the daemon was not replaced: ${out:-no output}"
  fi
  log "restarting ${BIN_NAME}.service; its running shells will end (${reason})"
  return 1
}

systemctl_scoped daemon-reload
systemctl_scoped enable "${BIN_NAME}.service" >/dev/null
if ! replace_in_place; then
  # `restart` (not start) so a re-run always picks up the just-installed
  # binary; on a stopped/first-install unit it simply starts it.
  systemctl_scoped restart "${BIN_NAME}.service"
  log "started ${BIN_NAME}.service"
fi

# Lingering only applies to a --user service: it keeps the user's systemd
# instance (and this service) alive across logout / before any interactive
# login after boot. A system service already starts at boot via
# WantedBy=multi-user.target, so this step is skipped there.
if [[ "$SERVICE_SCOPE" == user ]]; then
  if loginctl enable-linger "$(whoami)" 2>/dev/null; then
    log "enabled lingering for $(whoami) (service survives logout and reboot)"
  else
    log "warning: could not enable lingering (loginctl enable-linger $(whoami)) — the service will stop when you log out. Run that command with sudo, or as root, to fix."
  fi
fi

echo
log "done. Useful commands:"
if [[ "$SERVICE_SCOPE" == user ]]; then
  echo "    systemctl --user status ${BIN_NAME}"
  echo "    journalctl --user -u ${BIN_NAME} -f"
  echo "    \$EDITOR ${ENV_FILE}   # then: systemctl --user restart ${BIN_NAME}"
else
  echo "    systemctl status ${BIN_NAME}"
  echo "    journalctl -u ${BIN_NAME} -f"
  echo "    \$EDITOR ${ENV_FILE}   # then: systemctl restart ${BIN_NAME}"
fi
