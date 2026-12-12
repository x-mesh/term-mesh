#!/usr/bin/env python3
"""A relay pane from a Linux daemon host: detaching leaves the host shell,
ending on the host removes it.

`test_peer_remote_pane_end_vs_detach.py` checks the two ways out of a remote
pane on loopback, where this app is both host and viewer. This test checks
the same two paths against the staged remote fixture: a term-meshd on another
machine (a Linux host in the relay suite's linux group).

The fixture is shared by every test of that group, and the app can only open
the host's *first* attachable surface, which may belong to another test. So
this test makes its own host shells with the ssh relay offer's Open button
(`test_ssh_relay_suggestion_opens_relay_pane.py`), which asks the host for a
fresh shell, and ends only those.

1. Detach (`debug.peer.end_remote_pane` with `action: "detach"`, what ⌘W
   does) a fresh relay pane. The pane closes; on the host the shell keeps
   running (same PID, not a zombie) and its surface stays in the roster.
2. End (`action: "end"`) a second fresh relay pane. The pane closes, the
   shell exits on the host, and its surface leaves the host's roster.

The host side is read over ssh: `ps` for the shell PID, and the host's peer
socket (tunnelled with `ssh -L`) for its surface roster.

SKIP without the staged remote fixture. Run it with:

  TERMMESH_E2E_REATTACH_PHASE=full TERMMESH_E2E_REQUIRE_REMOTE_PROJECT=1 \\
  TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1 \\
  TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET=<host> TERMMESH_E2E_CANDIDATE_SHA=<HEAD> \\
  ./scripts/run-tests-v2.sh tests_v2/test_remote_pane_end_vs_detach_linux.py
"""
from __future__ import annotations

import base64
import contextlib
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from peer_client import PeerClient
from termmesh import termmesh, termmeshError

PROFILE_ENV = "TERMMESH_E2E_REMOTE_LEADER_HOST_PROFILE_JSON"
CLEANUP_TIMEOUT_S = 30.0
# Open only acknowledges the click. Its task still needs to connect, send
# the split and wait for the new surface (spawnSurface polls for 10 seconds).
FAILED_OPEN_OBSERVATION_S = 30.0


def _wait(predicate, timeout_s: float, interval_s: float = 0.25):
    deadline = time.time() + timeout_s
    while True:
        value = predicate()
        if value or time.time() >= deadline:
            return value
        time.sleep(interval_s)


def _remote(target: str, command: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["ssh", "-o", "BatchMode=yes", target, command],
        capture_output=True, text=True, timeout=30,
    )


def _shell_running(target: str, pid: int) -> bool:
    """The shell is a live process on the host; a zombie has exited."""
    result = _remote(target, f"ps -o stat= -p {pid}")
    stat = result.stdout.strip()
    return result.returncode == 0 and bool(stat) and not stat.startswith("Z")


@contextlib.contextmanager
def _host_peer(target: str, remote_sock: str):
    """A peer client on the host's peer socket, tunnelled with `ssh -L`."""
    tunnel_dir = Path(tempfile.mkdtemp(prefix=f"tm-c4-{uuid.uuid4().hex[:8]}-", dir="/tmp"))
    local = tunnel_dir / "peer.sock"
    tunnel = subprocess.Popen(
        [
            "ssh", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes",
            "-o", "ConnectTimeout=10", "-o", "ControlMaster=no", "-o", "ControlPath=none",
            "-N", "-L", f"{local}:{remote_sock}", target,
        ],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    client = PeerClient(str(local), display_name="end-vs-detach-linux")
    try:
        deadline = time.time() + 10
        while not local.exists():
            if tunnel.poll() is not None:
                raise termmeshError(f"ssh tunnel to {target}:{remote_sock} exited: {tunnel.returncode}")
            if time.time() >= deadline:
                raise termmeshError(f"ssh tunnel to {target}:{remote_sock} never opened")
            time.sleep(0.05)
        client.connect(timeout_s=5)
        client.handshake(timeout_s=10)
        yield client
    finally:
        client.close()
        tunnel.terminate()
        tunnel.wait(timeout=10)
        local.unlink(missing_ok=True)
        tunnel_dir.rmdir()


def _host_roster(target: str, remote_sock: str) -> set[str]:
    """Hex ids of the surfaces the host's peer socket lists right now."""
    with _host_peer(target, remote_sock) as client:
        return {bytes(s.surface_id).hex() for s in client.list_surfaces(timeout_s=10)}


def _drain_new_surfaces(
    client, before: set[str], quiet_s: float, timeout_s: float, *, observe_s: float = 0.0,
) -> tuple[set[str], set[str]]:
    """End host surfaces not in `before` until none has appeared for `quiet_s`.

    When Open may be in flight, do not return before `observe_s` has passed.
    Returns (ended, left): the surfaces this call ended and those the last look
    still listed. Every call to the host gets only the time left before
    `timeout_s`, so a host that stops answering cannot hold cleanup past it.
    """
    ended: set[str] = set()
    left: set[str] = set()
    started = time.monotonic()
    observe_until = started + observe_s
    deadline = started + timeout_s
    empty_since = None
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        left = {bytes(s.surface_id).hex() for s in client.list_surfaces(timeout_s=min(10.0, remaining))} - before
        for hex_id in sorted(left):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            client.terminate_surface(bytes.fromhex(hex_id), timeout_s=min(10.0, remaining))
            ended.add(hex_id)
        now = time.monotonic()
        if left:
            empty_since = None
        elif empty_since is None:
            empty_since = now
        quiet = empty_since is not None and now - empty_since >= quiet_s
        if (now >= observe_until and quiet) or now >= deadline:
            break
        time.sleep(min(0.5, max(0.0, deadline - now)))
    return ended, left


def _end_new_surfaces(
    target: str, remote_sock: str, before: set[str], observe_s: float = 0.0,
) -> set[str]:
    """End this test's host surfaces, with extra observation for an incomplete Open."""
    with _host_peer(target, remote_sock) as client:
        ended, left = _drain_new_surfaces(
            client, before, quiet_s=0.0, timeout_s=observe_s + CLEANUP_TIMEOUT_S,
            observe_s=observe_s,
        )
    print(f"cleanup: requested End for {len(ended)} host surface(s) made by this test")
    return left


def _panes(c) -> list[str]:
    return [sid for _, sid, _ in c.list_surfaces()]


def _sessions(c) -> list[dict]:
    return [s for s in c.peer_pane_status().get("pane_sessions") or [] if not s.get("torn_down")]


def _showing(c, sid: str) -> bool:
    return bool(c._call("debug.ssh_relay_suggestion", {"surface_id": sid})["showing"])


def _shell_identity(c, sid: str, label: str) -> tuple[int, str] | None:
    """The PID of the shell behind `sid` and the host surface id it was given.

    A host tells each shell its own surface id in `TERMMESH_SURFACE_ID` (32
    hex digits from the daemon), the 16 bytes of the peer surface id.
    """
    c.send_surface(sid, f"echo {label}:$$:${{TERMMESH_SURFACE_ID:-none}}\n")
    pattern = re.compile(rf"{label}:(\d+):([0-9A-Fa-f-]{{32,36}}|none)")
    match = _wait(lambda: pattern.search(c.read_terminal_text(sid)), timeout_s=15)
    if not match:
        return None
    return int(match.group(1)), match.group(2).replace("-", "").lower()


def _open_fresh(c, target: str, label: str, mark_open_pending) -> tuple[str, str, int]:
    """Press the ssh relay offer's Open; return (pane, host surface hex, shell PID)."""
    ssh_pane = c.new_split("right")
    if not _wait(lambda: c.read_terminal_text(ssh_pane).strip(), timeout_s=15):
        raise termmeshError(f"shell in {ssh_pane} never drew a prompt")
    # The ssh wrapper is installed from the first prompt.
    time.sleep(1.0)
    c.send_surface(ssh_pane, f"ssh -o ProxyCommand='sleep 40' {target}\n")
    if not _wait(lambda: _showing(c, ssh_pane), timeout_s=5):
        raise termmeshError(f"an ssh login to the fixture host {target} showed no relay offer")

    panes_before = set(_panes(c))
    sessions_before = {s["surface_id"] for s in _sessions(c)}
    mark_open_pending()
    pressed = c._call("debug.ssh_relay_suggestion", {"surface_id": ssh_pane, "action": "open"})
    if not pressed.get("pressed"):
        raise termmeshError(f"the offer's Open button was not pressed: {pressed!r}")
    added = _wait(lambda: [p for p in _panes(c) if p not in panes_before] or None, timeout_s=60)
    if not added or len(added) != 1:
        raise termmeshError(
            f"Open did not add exactly one pane: {added!r}; the host needs a terminal surface to split"
        )
    new = _wait(
        lambda: [s for s in _sessions(c) if s["surface_id"] not in sessions_before and s.get("healthy")] or None,
        timeout_s=30,
    )
    if not new or len(new) != 1:
        raise termmeshError(f"Open did not relay one new host surface: {_sessions(c)!r}")
    surface_hex = base64.b64decode(new[0]["surface_id"]).hex()
    identity = _shell_identity(c, added[0], label)
    if identity is None:
        raise termmeshError(f"the new relay pane's shell never answered: {c.read_terminal_text(added[0])[-300:]!r}")
    pid, reported = identity
    if reported != surface_hex:
        raise termmeshError(f"the new pane relays the shell of surface {reported}, not {surface_hex}")
    c.close_surface(ssh_pane)
    return added[0], surface_hex, pid


def _end_remote_pane(c, pane: str, action: str) -> None:
    kicked = c._call("debug.peer.end_remote_pane", {"surface_id": pane, "action": action}) or {}
    if not kicked.get("started"):
        raise termmeshError(f"end_remote_pane {action} did not start: {kicked!r}")


def main() -> int:
    raw = os.environ.get(PROFILE_ENV, "").strip()
    profile = json.loads(raw)[0] if raw else {}
    target = profile.get("sshTarget", "")
    remote_sock = profile.get("remoteSocket", "")
    if not target or not remote_sock:
        print("SKIP: needs the staged remote fixture (TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1)")
        return 0
    token = uuid.uuid4().hex[:6]
    before = _host_roster(target, remote_sock)
    open_pending = False

    def mark_open_pending() -> None:
        nonlocal open_pending
        open_pending = True

    try:
        with termmesh() as c:
            # 1. Detach: the pane leaves this screen, the host keeps its shell.
            pane, surface, pid = _open_fresh(c, target, f"C4D{token}", mark_open_pending)
            open_pending = False
            if surface not in _host_roster(target, remote_sock) or not _shell_running(target, pid):
                raise termmeshError(f"the new host shell {pid} (surface {surface}) is not on {target}")
            print(f"detach: pane {pane} relays host surface {surface}, shell {pid}")
            _end_remote_pane(c, pane, "detach")
            if not _wait(lambda: pane not in _panes(c), timeout_s=15):
                raise termmeshError(f"detach left the pane open: {_sessions(c)!r}")
            # A detach that wrongly reached the host would end the shell within a moment.
            if _wait(lambda: not _shell_running(target, pid), timeout_s=3, interval_s=0.5):
                raise termmeshError(f"detaching ended the host shell {pid} on {target}")
            if surface not in _host_roster(target, remote_sock):
                raise termmeshError(f"after detach the host no longer lists surface {surface}")
            print("PASS 1: detach closed the pane and kept the host shell and surface")

            # 2. End on host: a second fresh shell, ended from its pane.
            pane, surface, pid = _open_fresh(c, target, f"C4E{token}", mark_open_pending)
            open_pending = False
            if surface not in _host_roster(target, remote_sock) or not _shell_running(target, pid):
                raise termmeshError(f"the new host shell {pid} (surface {surface}) is not on {target}")
            print(f"end: pane {pane} relays host surface {surface}, shell {pid}")
            _end_remote_pane(c, pane, "end")
            if not _wait(lambda: not _shell_running(target, pid), timeout_s=15):
                raise termmeshError(f"ending on the host left shell {pid} running on {target}: {_sessions(c)!r}")
            if not _wait(lambda: surface not in _host_roster(target, remote_sock), timeout_s=15, interval_s=1.0):
                raise termmeshError(f"the host still lists surface {surface} after End")
            if not _wait(lambda: pane not in _panes(c), timeout_s=15):
                raise termmeshError(f"End left the pane open: {_sessions(c)!r}")
            print("PASS 2: End closed the pane and removed the host shell and surface")
    except BaseException:
        # Later tests of the group share this host: end the shells made here,
        # without hiding the failure that brought us here.
        try:
            left = _end_new_surfaces(
                target, remote_sock, before,
                observe_s=FAILED_OPEN_OBSERVATION_S if open_pending else 0.0,
            )
            if left:
                print(f"WARN: host surfaces made by this test are still listed: {sorted(left)}")
        except Exception as exc:
            print(f"WARN: could not end the host surfaces made by this test: {exc!r}")
        raise
    left = _end_new_surfaces(target, remote_sock, before)
    if left:
        raise termmeshError(f"host surfaces made by this test are still listed after cleanup: {sorted(left)}")

    print("PASS: on a Linux daemon host, detach keeps the shell and End removes it")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
