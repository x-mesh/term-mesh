#!/usr/bin/env python3
"""The ssh relay offer's Open button opens a new shell on the host as a relay pane.

An ssh login to a saved host shows an offer across the top of the pane
(`test_ssh_login_offers_relay_pane.py`). Pressing Open asks the host for a
fresh shell, by splitting one of its terminal panes, and opens it as a relay
pane beside the ssh pane. It must not attach a shell already running there.

The host is the staged remote fixture named by the runner's host profile
(`TERMMESH_E2E_REMOTE_LEADER_HOST_PROFILE_JSON`). The test first brings in an
existing host surface and records its shell PID, then presses Open and checks
that the new pane relays a different host surface whose shell has another PID
that is alive on the host. ssh itself never logs in: `ProxyCommand sleep N`
keeps it waiting, which is all the offer needs.

SKIP without the staged remote fixture. Run it with:

  TERMMESH_E2E_REATTACH_PHASE=full TERMMESH_E2E_REQUIRE_REMOTE_PROJECT=1 \\
  TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1 \\
  TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET=<host> TERMMESH_E2E_CANDIDATE_SHA=<HEAD> \\
  ./scripts/run-tests-v2.sh tests_v2/test_ssh_relay_suggestion_opens_relay_pane.py
"""
from __future__ import annotations

import base64
import json
import os
import re
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

PROFILE_ENV = "TERMMESH_E2E_REMOTE_LEADER_HOST_PROFILE_JSON"


def _wait(predicate, timeout_s: float, interval_s: float = 0.25):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        try:
            value = predicate()
        except termmeshError:
            value = None
        if value:
            return value
        time.sleep(interval_s)
    return None


def _remote(target: str, command: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["ssh", "-o", "BatchMode=yes", target, command],
        capture_output=True, text=True, timeout=30,
    )


def _text(c, sid: str) -> str:
    try:
        return c.read_terminal_text(sid)
    except termmeshError:
        return ""


def _surfaces(c) -> list[str]:
    return [sid for _, sid, _ in c.list_surfaces()]


def _sessions(c) -> list[dict]:
    return [s for s in c.peer_pane_status().get("pane_sessions") or [] if not s.get("torn_down")]


def _showing(c, sid: str) -> bool:
    return bool(c._call("debug.ssh_relay_suggestion", {"surface_id": sid})["showing"])


def _shell_identity(c, sid: str, label: str) -> tuple[int, str] | None:
    """The PID of the shell behind `sid` and the host surface id it was given.

    A host tells each shell its own surface id in `TERMMESH_SURFACE_ID`: a UUID
    from the app, 32 hex digits from the daemon. Both are the 16 bytes of the
    peer surface id, so the hex form compares with a pane session's id.
    """
    c.send_surface(sid, f"echo {label}:$$:${{TERMMESH_SURFACE_ID:-none}}\n")
    pattern = re.compile(rf"{label}:(\d+):([0-9A-Fa-f-]{{32,36}}|none)")
    match = _wait(lambda: pattern.search(_text(c, sid)), timeout_s=15)
    if not match:
        return None
    return int(match.group(1)), match.group(2).replace("-", "").lower()


def _surface_hex(b64: str) -> str:
    return base64.b64decode(b64).hex()


def main() -> int:
    raw = os.environ.get(PROFILE_ENV, "").strip()
    profile = json.loads(raw)[0] if raw else {}
    target = profile.get("sshTarget", "")
    remote_sock = profile.get("remoteSocket", "")
    if not target or not remote_sock:
        print("SKIP: needs the staged remote fixture (TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1)")
        return 0
    token = uuid.uuid4().hex[:6]

    with termmesh() as c:
        # An existing host shell, brought in the ordinary way.
        before = set(_surfaces(c))
        c._call("debug.peer.open_remote_pane", {"ssh_target": target, "remote_sock_path": remote_sock})
        opened = _wait(lambda: c.peer_pane_status().get("last_open_result") or None, timeout_s=90)
        if not isinstance(opened, dict) or not opened.get("ok"):
            raise termmeshError(f"opening an existing host surface failed: {opened!r}")
        existing = [sid for sid in _surfaces(c) if sid not in before]
        if len(existing) != 1:
            raise termmeshError(f"expected one pane for the existing host surface, got {existing!r}")
        existing_pane = existing[0]
        existing_surface = {s["surface_id"] for s in _sessions(c)}
        existing_id = _shell_identity(c, existing_pane, f"C2OLD{token}")
        if existing_id is None:
            raise termmeshError(f"the existing host shell never answered: {_text(c, existing_pane)[-300:]!r}")
        existing_pid, existing_hex = existing_id
        # The id the shell reports must name the surface its pane relays;
        # otherwise the same check on the new pane below would prove nothing.
        if [existing_hex] != [_surface_hex(s) for s in existing_surface]:
            raise termmeshError(
                f"the existing pane's shell reports surface {existing_hex}, "
                f"but its pane relays {[_surface_hex(s) for s in existing_surface]}"
            )

        # A local pane logs in to the saved host; the offer appears.
        ssh_pane = c.new_split("right")
        if not _wait(lambda: _text(c, ssh_pane).strip(), timeout_s=15):
            raise termmeshError(f"shell in {ssh_pane} never drew a prompt")
        # The ssh wrapper is installed from the first prompt.
        time.sleep(1.0)
        c.send_surface(ssh_pane, f"ssh -o ProxyCommand='sleep 40' {target}\n")
        if not _wait(lambda: _showing(c, ssh_pane), timeout_s=5):
            raise termmeshError(f"an ssh login to the fixture host {target} showed no relay offer")

        surfaces_before_open = set(_surfaces(c))
        pressed = c._call("debug.ssh_relay_suggestion", {"surface_id": ssh_pane, "action": "open"})
        if not pressed.get("pressed"):
            raise termmeshError(f"the offer's Open button was not pressed: {pressed!r}")
        if not _wait(lambda: not _showing(c, ssh_pane), timeout_s=5):
            raise termmeshError("the offer stayed after Open")

        added = _wait(
            lambda: [sid for sid in _surfaces(c) if sid not in surfaces_before_open] or None,
            timeout_s=60,
        )
        if not added or len(added) != 1:
            raise termmeshError(f"Open did not add exactly one pane: {added!r}")
        relay_pane = added[0]
        new_sessions = _wait(
            lambda: [s for s in _sessions(c) if s["surface_id"] not in existing_surface and s.get("healthy")] or None,
            timeout_s=30,
        )
        if not new_sessions or len(new_sessions) != 1:
            raise termmeshError(f"Open did not relay one new host surface: {_sessions(c)!r}")

        new = _shell_identity(c, relay_pane, f"C2NEW{token}")
        if new is None:
            raise termmeshError(f"the new relay pane's shell never answered: {_text(c, relay_pane)[-300:]!r}")
        new_pid, new_hex = new
        new_surface_hex = _surface_hex(new_sessions[0]["surface_id"])
        if new_hex != new_surface_hex:
            raise termmeshError(
                f"the new pane relays the shell of surface {new_hex}, "
                f"not the new host surface {new_surface_hex}"
            )
        if new_pid == existing_pid:
            raise termmeshError(f"Open attached the existing host shell {existing_pid} instead of a new one")
        if _remote(target, f"kill -0 {new_pid}").returncode != 0:
            raise termmeshError(f"the new relay pane's shell {new_pid} is not running on {target}")
        print(
            f"PASS: Open made host surface {new_sessions[0]['surface_id']} (shell {new_pid}) "
            f"beside the ssh pane; the existing host shell is {existing_pid}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
