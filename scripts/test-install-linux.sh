#!/usr/bin/env bash
# Focused, destructive-only-inside-the-container test for install-linux.sh.
# Run via the Docker command documented in this task's verification report.
set -euo pipefail

INSTALLER=${1:-/repo/scripts/install-linux.sh}
MOCK_BIN=/tmp/term-mesh-installer-mocks
CALLS=/tmp/term-mesh-installer-calls
mkdir -p "$MOCK_BIN"
: > "$CALLS"
chmod 0666 "$CALLS"

cat > "$MOCK_BIN/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> /tmp/term-mesh-installer-calls
if [[ "$*" == "--user show-environment" ]]; then
  [[ "${MOCK_USER_BUS:-0}" == 1 ]]
elif [[ "$*" == "disable --now term-meshd.service" ]]; then
  [[ "${MOCK_FAIL_SYSTEM_CLEANUP:-0}" != 1 ]]
elif [[ "$*" == "--user disable --now term-meshd.service" ]]; then
  [[ "${MOCK_FAIL_USER_CLEANUP:-0}" != 1 ]]
elif [[ "$*" == *"is-active --quiet term-meshd.service" ]]; then
  [[ "${MOCK_ACTIVE:-0}" == 1 ]]
elif [[ "$*" == *"show -p MainPID term-meshd.service" ]]; then
  echo "MainPID=${MOCK_MAIN_PID:-0}"
fi
EOF
cat > "$MOCK_BIN/curl" <<'EOF'
#!/usr/bin/env bash
out=
while (($#)); do
  if [[ "$1" == -o ]]; then out=$2; shift 2; else shift; fi
done
[[ -n "$out" ]] || exit 2
if [[ "$out" == *.sha256 ]]; then exit 22; fi
stage=$(mktemp -d)
cat > "$stage/term-meshd" <<'BIN'
#!/usr/bin/env bash
echo 'term-meshd test'
BIN
chmod +x "$stage/term-meshd"
members=term-meshd
# MOCK_ARCHIVE_HAS_CLI=0 reproduces a pre-0.170.2 asset, which carried only
# the daemon. The installer has to keep working against those.
if [[ "${MOCK_ARCHIVE_HAS_CLI:-1}" == 1 ]]; then
  cat > "$stage/tm-agent" <<'BIN'
#!/usr/bin/env bash
if [[ "${1:-}" == daemon && "${2:-}" == replace ]]; then
  printf 'tm-agent daemon replace %s socket=%s\n' "$3" "$TERMMESH_DAEMON_SOCKET" >> /tmp/term-mesh-installer-calls
  if [[ "${MOCK_REPLACE:-ok}" == ok ]]; then
    echo "replaced in place: pid ${MOCK_MAIN_PID}, version \"old\" -> \"new\", 1 surface(s) kept"
    exit 0
  fi
  echo "Not replaced: ${MOCK_REPLACE}" >&2
  exit 1
fi
echo 'tm-agent test'
BIN
  chmod +x "$stage/tm-agent"
  members="$members tm-agent"
fi
# MOCK_ARCHIVE_HAS_BRIDGE=0 reproduces an asset from before the bridge shipped.
# The bridge is optional: its absence warns, never fails.
if [[ "${MOCK_ARCHIVE_HAS_BRIDGE:-1}" == 1 ]]; then
  cat > "$stage/tm-agent-bridge" <<'BIN'
#!/usr/bin/env bash
echo 'tm-agent-bridge test'
BIN
  chmod +x "$stage/tm-agent-bridge"
  members="$members tm-agent-bridge"
fi
tar -czf "$out" -C "$stage" $members
rm -rf "$stage"
EOF
cat > "$MOCK_BIN/loginctl" <<'EOF'
#!/usr/bin/env bash
printf 'loginctl %s\n' "$*" >> /tmp/term-mesh-installer-calls
EOF
cat > "$MOCK_BIN/sudo" <<'EOF'
#!/usr/bin/env bash
printf 'sudo %s\n' "$*" >> /tmp/term-mesh-installer-calls
[[ "${1:-}" == -n ]] && shift
exec "$@"
EOF
chmod +x "$MOCK_BIN/systemctl" "$MOCK_BIN/curl" "$MOCK_BIN/loginctl" "$MOCK_BIN/sudo"

export PATH="$MOCK_BIN:$PATH" TERMMESH_INSTALL_TAG=vtest

TERMMESH_INSTALL_LIB_ONLY=1 source "$INSTALLER"
[[ "$(resolve_connecting_user 0 root tester '')" == root ]]
[[ "$(resolve_connecting_user 0 root tester 1000)" == tester ]]
[[ "$(resolve_connecting_user 0 root root 0)" == root ]]
[[ "$(resolve_connecting_user 1000 tester '' '')" == tester ]]
# ProtectHome is decided by the home directory, because that is what it hides.
[[ "$(resolve_protect_home /var/lib/term-mesh)" == true ]]
[[ "$(resolve_protect_home /home/tester)" == false ]]
[[ "$(resolve_protect_home /home)" == false ]]
[[ "$(resolve_protect_home /root)" == false ]]
[[ "$(resolve_protect_home /run/user/1000)" == false ]]
[[ "$(resolve_protect_home /srv/term-mesh)" == true ]]
unset TERMMESH_INSTALL_LIB_ONLY

echo '==> system install disables hardening by default'
unset TERMMESH_INSTALL_HARDEN
bash "$INSTALLER"
grep -qx 'User=root' /etc/systemd/system/term-meshd.service
grep -qx 'Group=root' /etc/systemd/system/term-meshd.service
for directive in NoNewPrivileges PrivateTmp CapabilityBoundingSet ProtectSystem ProtectHome; do
  if grep -q "^${directive}=" /etc/systemd/system/term-meshd.service; then
    echo "unexpected default hardening directive: ${directive}" >&2
    exit 1
  fi
done
grep -qx 'TERMMESH_INSTALL_HARDEN=0' /etc/term-mesh/peer.env
grep -qx 'RuntimeDirectory=term-mesh' /etc/systemd/system/term-meshd.service
# Without this the unit inherits the 90s default, which is how one stuck
# teardown step cost 90 seconds of relay downtime (#403).
grep -qx 'TimeoutStopSec=45' /etc/systemd/system/term-meshd.service
grep -qx 'TERMMESH_PEER_SOCKET=/run/term-mesh/tm-peer.sock' /etc/term-mesh/peer.env
grep -qx 'TERMMESH_DAEMON_UNIX_PATH=/run/term-mesh/term-meshd.sock' /etc/term-mesh/peer.env
if grep -q '^sudo ' "$CALLS"; then
  echo 'direct root install must not invoke sudo' >&2
  exit 1
fi

echo '==> explicit hardening writes the decision and all five directives'
TERMMESH_INSTALL_HARDEN=1 TERMMESH_INSTALL_PREFIX=/opt/term-mesh-hardened \
  bash "$INSTALLER" > /tmp/hardened-install.log 2>&1
for directive in \
  'NoNewPrivileges=true' \
  'PrivateTmp=true' \
  'CapabilityBoundingSet=' \
  'ProtectSystem=full' \
  'ProtectHome=false'; do
  grep -qx "$directive" /etc/systemd/system/term-meshd.service
done
grep -qx 'TERMMESH_INSTALL_HARDEN=1' /etc/term-mesh/peer.env
grep -q 'relay shells see /usr and /etc as read-only and cannot use sudo' \
  /tmp/hardened-install.log

echo '==> the recorded hardening choice survives a reinstall without the environment variable'
unset TERMMESH_INSTALL_HARDEN
TERMMESH_INSTALL_PREFIX=/opt/term-mesh-recorded bash "$INSTALLER"
for directive in \
  'NoNewPrivileges=true' \
  'PrivateTmp=true' \
  'CapabilityBoundingSet=' \
  'ProtectSystem=full' \
  'ProtectHome=false'; do
  grep -qx "$directive" /etc/systemd/system/term-meshd.service
done
grep -qx 'TERMMESH_INSTALL_HARDEN=1' /etc/term-mesh/peer.env

echo '==> explicit hardening disable removes all five directives'
TERMMESH_INSTALL_HARDEN=0 TERMMESH_INSTALL_PREFIX=/opt/term-mesh-unhardened \
  bash "$INSTALLER"
for directive in NoNewPrivileges PrivateTmp CapabilityBoundingSet ProtectSystem ProtectHome; do
  if grep -q "^${directive}=" /etc/systemd/system/term-meshd.service; then
    echo "hardening directive remained after opt-out: ${directive}" >&2
    exit 1
  fi
done
grep -qx 'TERMMESH_INSTALL_HARDEN=0' /etc/term-mesh/peer.env

echo '==> repeated installs keep one hardening record in peer.env'
for pattern in '^TERMMESH_INSTALL_HARDEN=' '^# Added by install-linux.sh: opt-in systemd service hardening\.$'; do
  count=$(grep -c "$pattern" /etc/term-mesh/peer.env || true)
  if [[ "$count" != 1 ]]; then
    echo "peer.env has ${count} lines matching ${pattern} after repeated installs" >&2
    exit 1
  fi
done

echo '==> an invalid hardening value fails before installation'
if TERMMESH_INSTALL_HARDEN=2 TERMMESH_INSTALL_PREFIX=/opt/term-mesh-invalid \
  bash "$INSTALLER" >/tmp/invalid-hardening.log 2>&1; then
  echo 'invalid TERMMESH_INSTALL_HARDEN value was accepted' >&2
  exit 1
fi
grep -q 'TERMMESH_INSTALL_HARDEN must be 0 or 1' /tmp/invalid-hardening.log

echo '==> an old system config gains the reachable control socket on upgrade'
sed -i '/^TERMMESH_DAEMON_UNIX_PATH=/d' /etc/term-mesh/peer.env
printf '%s\n' 'TERMMESH_DAEMON_UNIX_PATH=/tmp/overridden.sock' >> /etc/term-mesh/peer.env
printf '%s\n' 'TERMMESH_DAEMON_UNIX_PATH=' >> /etc/term-mesh/peer.env
TERMMESH_INSTALL_PREFIX=/opt/term-mesh-upgrade bash "$INSTALLER"
grep -qx 'TERMMESH_DAEMON_UNIX_PATH=/run/term-mesh/term-meshd.sock' /etc/term-mesh/peer.env
[[ "$(grep -c '^TERMMESH_DAEMON_UNIX_PATH=' /etc/term-mesh/peer.env)" == 1 ]]

echo '==> an explicit control socket choice survives reinstall'
sed -i 's#^TERMMESH_DAEMON_UNIX_PATH=.*#TERMMESH_DAEMON_UNIX_PATH=/srv/term-mesh/control.sock#' \
  /etc/term-mesh/peer.env
TERMMESH_INSTALL_PREFIX=/opt/term-mesh-explicit bash "$INSTALLER"
grep -qx 'TERMMESH_DAEMON_UNIX_PATH=/srv/term-mesh/control.sock' /etc/term-mesh/peer.env
[[ "$(grep -c '^TERMMESH_DAEMON_UNIX_PATH=' /etc/term-mesh/peer.env)" == 1 ]]

echo '==> sudo system install follows the invoking SSH account'
useradd --create-home tester
SUDO_USER=tester SUDO_UID=$(id -u tester) TERMMESH_INSTALL_HARDEN=1 \
  TERMMESH_INSTALL_PREFIX=/opt/term-mesh-sudo-user bash "$INSTALLER"
grep -qx 'User=tester' /etc/systemd/system/term-meshd.service
grep -qx 'Group=tester' /etc/systemd/system/term-meshd.service
grep -qx 'Environment=HOME=/home/tester' /etc/systemd/system/term-meshd.service
grep -qx 'ProtectHome=false' /etc/systemd/system/term-meshd.service

echo '==> a dedicated account created here lives outside /home and stays hardened when opted in'
TERMMESH_INSTALL_HARDEN=1 TERMMESH_SERVICE_USER=term-mesh TERMMESH_INSTALL_PREFIX=/opt/term-mesh-dedicated \
  bash "$INSTALLER"
grep -qx 'User=term-mesh' /etc/systemd/system/term-meshd.service
grep -qx 'Environment=HOME=/var/lib/term-mesh' /etc/systemd/system/term-meshd.service
grep -qx 'ProtectHome=true' /etc/systemd/system/term-meshd.service

echo '==> a dedicated account that already lives under /home is not hidden from itself'
TERMMESH_SERVICE_USER=tester TERMMESH_INSTALL_PREFIX=/opt/term-mesh-existing \
  bash "$INSTALLER"
grep -qx 'User=tester' /etc/systemd/system/term-meshd.service
grep -qx 'Environment=HOME=/home/tester' /etc/systemd/system/term-meshd.service
grep -qx 'ProtectHome=false' /etc/systemd/system/term-meshd.service

echo '==> system to user switch removes the old scope first'
chmod 0777 /etc/systemd/system
if runuser -u tester -- env HOME=/home/tester PATH="$PATH" \
  MOCK_USER_BUS=1 MOCK_FAIL_SYSTEM_CLEANUP=1 TERMMESH_INSTALL_TAG=vtest \
  bash "$INSTALLER"; then
  echo 'expected system cleanup failure' >&2
  exit 1
fi
[[ -e /etc/systemd/system/term-meshd.service ]]
[[ ! -e /home/tester/.local/bin/term-meshd ]]
runuser -u tester -- env HOME=/home/tester PATH="$PATH" \
  MOCK_USER_BUS=1 TERMMESH_INSTALL_TAG=vtest bash "$INSTALLER"
[[ ! -e /etc/systemd/system/term-meshd.service ]]
grep -qx 'ExecStart=/home/tester/.local/bin/term-meshd' \
  /home/tester/.config/systemd/user/term-meshd.service
tester_uid=$(id -u tester)
grep -qx "TERMMESH_PEER_SOCKET=/run/user/${tester_uid}/tm-peer.sock" \
  /home/tester/.config/term-mesh/peer.env
grep -qx "TERMMESH_DAEMON_UNIX_PATH=/run/user/${tester_uid}/term-meshd.sock" \
  /home/tester/.config/term-mesh/peer.env
grep -q 'systemctl disable --now term-meshd.service' "$CALLS"

echo '==> user scope ignores hardening without recording it'
runuser -u tester -- env HOME=/home/tester PATH="$PATH" \
  MOCK_USER_BUS=1 TERMMESH_INSTALL_TAG=vtest TERMMESH_INSTALL_HARDEN=1 \
  bash "$INSTALLER" >/tmp/user-hardening.log 2>&1
grep -q 'TERMMESH_INSTALL_HARDEN=1 ignored (user scope)' /tmp/user-hardening.log
if grep -q '^TERMMESH_INSTALL_HARDEN=' /home/tester/.config/term-mesh/peer.env; then
  echo 'user scope recorded TERMMESH_INSTALL_HARDEN' >&2
  exit 1
fi

echo '==> user to system switch fails closed when the user bus is unavailable'
mkdir -p /root/.config/systemd/user
touch /root/.config/systemd/user/term-meshd.service
if MOCK_FAIL_USER_CLEANUP=1 TERMMESH_INSTALL_PREFIX=/opt/term-mesh-fail \
  bash "$INSTALLER"; then
  echo 'expected cleanup failure' >&2
  exit 1
fi
[[ -e /root/.config/systemd/user/term-meshd.service ]]
[[ ! -e /opt/term-mesh-fail/term-meshd ]]

echo '==> user to system switch removes the old scope on success'
TERMMESH_INSTALL_PREFIX=/opt/term-mesh-switch bash "$INSTALLER"
[[ ! -e /root/.config/systemd/user/term-meshd.service ]]
grep -qx 'ExecStart=/opt/term-mesh-switch/term-meshd' \
  /etc/systemd/system/term-meshd.service

echo '==> an explicit service account remains available'
TERMMESH_INSTALL_HARDEN=1 TERMMESH_SERVICE_USER=term-mesh TERMMESH_INSTALL_PREFIX=/opt/term-mesh-service \
  bash "$INSTALLER"
grep -qx 'User=term-mesh' /etc/systemd/system/term-meshd.service
grep -qx 'Group=term-mesh' /etc/systemd/system/term-meshd.service
grep -qx 'ProtectHome=true' /etc/systemd/system/term-meshd.service

# The CLI is why the fleet drifted: the asset carried only the daemon, so
# nothing on a Linux host could ever update tm-agent and every peer sat
# versions behind while its daemon tracked releases.
echo '==> the CLI ships and installs beside the daemon'
TERMMESH_INSTALL_PREFIX=/opt/term-mesh-cli bash "$INSTALLER" > /tmp/cli-install.log 2>&1
[[ -x /opt/term-mesh-cli/tm-agent ]] || { echo 'tm-agent was not installed' >&2; exit 1; }
[[ "$(/opt/term-mesh-cli/tm-agent --version)" == 'tm-agent test' ]]
grep -q 'installed /opt/term-mesh-cli/tm-agent' /tmp/cli-install.log

# The copy that wins lives in a directory term-mesh searches, which is NOT
# the same as a directory on this script's PATH. Installing 0.170.2 onto two
# peers left both running the 0.170.1 copies in ~/.local/bin precisely
# because the first version of this check only consulted $PATH — and root's
# PATH has no ~/.local/bin, so it saw nothing. $PATH stays deliberately
# clean here: the warning has to fire anyway.
echo '==> a stale CLI in a term-mesh search dir is named even when it is off $PATH'
mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/tm-agent" <<'SH'
#!/usr/bin/env bash
echo 'tm-agent 0.0.1-stale'
SH
chmod +x "$HOME/.local/bin/tm-agent"
case ":$PATH:" in
  *":$HOME/.local/bin:"*) echo 'fixture invalid: ~/.local/bin must not be on PATH' >&2; exit 1 ;;
esac
TERMMESH_INSTALL_PREFIX=/opt/term-mesh-cli bash "$INSTALLER" > /tmp/shadow-install.log 2>&1
grep -q "$HOME/.local/bin/tm-agent" /tmp/shadow-install.log \
  || { echo 'the shadowing copy was not reported' >&2; exit 1; }
grep -q '0.0.1-stale' /tmp/shadow-install.log
grep -q 'term-mesh will run' /tmp/shadow-install.log \
  || { echo 'the warning must say which binary actually runs' >&2; exit 1; }
rm -f "$HOME/.local/bin/tm-agent"

# An older tag's archive holds no tm-agent. Installing one must still work.
echo '==> an archive without the CLI still installs the daemon'
MOCK_ARCHIVE_HAS_CLI=0 TERMMESH_INSTALL_PREFIX=/opt/term-mesh-nocli \
  bash "$INSTALLER" > /tmp/nocli-install.log 2>&1
[[ -x /opt/term-mesh-nocli/term-meshd ]]
[[ ! -e /opt/term-mesh-nocli/tm-agent ]]
grep -q 'carries no tm-agent' /tmp/nocli-install.log

# The bridge rides the same asset so a Linux peer can hold native codex/kiro
# agents. It has no --version (pipe-only), so presence and mode are the checks.
echo '==> the bridge ships and installs beside the daemon'
TERMMESH_INSTALL_PREFIX=/opt/term-mesh-bridge bash "$INSTALLER" > /tmp/bridge-install.log 2>&1
[[ -x /opt/term-mesh-bridge/tm-agent-bridge ]] || { echo 'tm-agent-bridge was not installed' >&2; exit 1; }
grep -q 'installed /opt/term-mesh-bridge/tm-agent-bridge' /tmp/bridge-install.log

# An archive from before the bridge shipped must warn, not fail — peers on
# older tags keep updating their daemon either way.
echo '==> an archive without the bridge still installs the daemon'
MOCK_ARCHIVE_HAS_BRIDGE=0 TERMMESH_INSTALL_PREFIX=/opt/term-mesh-nobridge \
  bash "$INSTALLER" > /tmp/nobridge-install.log 2>&1
[[ -x /opt/term-mesh-nobridge/term-meshd ]]
[[ ! -e /opt/term-mesh-nobridge/tm-agent-bridge ]]
grep -q 'carries no tm-agent-bridge' /tmp/nobridge-install.log

# A restart ends every shell the daemon holds, so a running service is
# replaced in place when nothing but the binary changed. The stand-in daemon
# is a copy of sleep at the installed path, so /proc reports the exe and the
# environment the installer reads, and a perl listener provides its socket.
REPLACE_PREFIX=/opt/term-mesh-replace
FAKE_SOCKET=/tmp/term-mesh-fake-daemon.sock
echo '==> a stopped service is started with a restart'
: > "$CALLS"
TERMMESH_INSTALL_PREFIX=$REPLACE_PREFIX bash "$INSTALLER" > /tmp/replace-first.log 2>&1
grep -qx 'systemctl restart term-meshd.service' "$CALLS"
if grep -q 'daemon replace' "$CALLS"; then
  echo 'a stopped service must not be asked to replace itself' >&2
  exit 1
fi

rm -f "$FAKE_SOCKET"
# Minimal images carry one of perl (Debian, Ubuntu) or python (CentOS 7).
if command -v perl >/dev/null 2>&1; then
  perl -MIO::Socket::UNIX -e \
    'IO::Socket::UNIX->new(Type => SOCK_STREAM(), Local => $ARGV[0], Listen => 1) or die "$!"; sleep 600' \
    "$FAKE_SOCKET" &
else
  python -c 'import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(1); time.sleep(600)' \
    "$FAKE_SOCKET" &
fi
SOCKET_HOLDER=$!
cp /bin/sleep "$REPLACE_PREFIX/term-meshd"
env TERMMESH_DAEMON_UNIX_PATH="$FAKE_SOCKET" "$REPLACE_PREFIX/term-meshd" 600 &
FAKE_DAEMON=$!
trap 'kill "$FAKE_DAEMON" "$SOCKET_HOLDER" 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do [[ -S "$FAKE_SOCKET" ]] && break; sleep 0.1; done
[[ -S "$FAKE_SOCKET" ]] || { echo 'fixture invalid: the fake socket never appeared' >&2; exit 1; }

echo '==> a running service with an unchanged unit is replaced in place'
: > "$CALLS"
MOCK_ACTIVE=1 MOCK_MAIN_PID=$FAKE_DAEMON TERMMESH_INSTALL_PREFIX=$REPLACE_PREFIX \
  bash "$INSTALLER" > /tmp/replace-ok.log 2>&1
grep -qx "tm-agent daemon replace ${REPLACE_PREFIX}/term-meshd socket=${FAKE_SOCKET}" "$CALLS"
if grep -q 'systemctl restart' "$CALLS"; then
  echo 'a replaced daemon must not also be restarted' >&2
  exit 1
fi
grep -q 'updated term-meshd.service in place, keeping its shells' /tmp/replace-ok.log

echo '==> a refused replacement falls back to a restart and says why'
: > "$CALLS"
MOCK_ACTIVE=1 MOCK_MAIN_PID=$FAKE_DAEMON MOCK_REPLACE='a headless agent is in a turn' \
  TERMMESH_INSTALL_PREFIX=$REPLACE_PREFIX bash "$INSTALLER" > /tmp/replace-refused.log 2>&1
grep -q 'daemon replace' "$CALLS"
grep -qx 'systemctl restart term-meshd.service' "$CALLS"
grep -q 'running shells will end (the daemon was not replaced: Not replaced: a headless agent is in a turn)' \
  /tmp/replace-refused.log

echo '==> a changed unit is applied with a restart, not a replacement'
recorded_harden=$(sed -n 's/^TERMMESH_INSTALL_HARDEN=//p' /etc/term-mesh/peer.env | tail -n 1)
: > "$CALLS"
MOCK_ACTIVE=1 MOCK_MAIN_PID=$FAKE_DAEMON TERMMESH_INSTALL_HARDEN=$((1 - recorded_harden)) \
  TERMMESH_INSTALL_PREFIX=$REPLACE_PREFIX bash "$INSTALLER" > /tmp/replace-unit.log 2>&1
if grep -q 'daemon replace' "$CALLS"; then
  echo 'a changed unit must not be replaced in place' >&2
  exit 1
fi
grep -qx 'systemctl restart term-meshd.service' "$CALLS"
grep -q 'only a restart applies them' /tmp/replace-unit.log

echo '==> a peer.env the installer amends is applied with a restart'
# An older config without the control socket gains it during the upgrade.
sed -i '/^TERMMESH_DAEMON_UNIX_PATH=/d' /etc/term-mesh/peer.env
: > "$CALLS"
MOCK_ACTIVE=1 MOCK_MAIN_PID=$FAKE_DAEMON TERMMESH_INSTALL_PREFIX=$REPLACE_PREFIX \
  bash "$INSTALLER" > /tmp/replace-env.log 2>&1
if grep -q 'daemon replace' "$CALLS"; then
  echo 'an amended peer.env must not be replaced in place' >&2
  exit 1
fi
grep -qx 'systemctl restart term-meshd.service' "$CALLS"
grep -q 'only a restart applies them' /tmp/replace-env.log

echo '==> a service running another binary is restarted'
: > "$CALLS"
MOCK_ACTIVE=1 MOCK_MAIN_PID=$SOCKET_HOLDER TERMMESH_INSTALL_PREFIX=$REPLACE_PREFIX \
  bash "$INSTALLER" > /tmp/replace-exe.log 2>&1
if grep -q 'daemon replace' "$CALLS"; then
  echo 'a service running another binary must not be replaced in place' >&2
  exit 1
fi
grep -qx 'systemctl restart term-meshd.service' "$CALLS"
grep -q "not ${REPLACE_PREFIX}/term-meshd" /tmp/replace-exe.log

echo '==> a missing control socket is restarted rather than sent to another daemon'
kill "$SOCKET_HOLDER"
wait "$SOCKET_HOLDER" 2>/dev/null || true
rm -f "$FAKE_SOCKET"
: > "$CALLS"
MOCK_ACTIVE=1 MOCK_MAIN_PID=$FAKE_DAEMON TERMMESH_INSTALL_PREFIX=$REPLACE_PREFIX \
  bash "$INSTALLER" > /tmp/replace-socket.log 2>&1
if grep -q 'daemon replace' "$CALLS"; then
  echo 'a missing socket must not reach tm-agent' >&2
  exit 1
fi
grep -qx 'systemctl restart term-meshd.service' "$CALLS"
grep -q "control socket ${FAKE_SOCKET} is not there" /tmp/replace-socket.log

echo '==> installer scope simulations passed'
