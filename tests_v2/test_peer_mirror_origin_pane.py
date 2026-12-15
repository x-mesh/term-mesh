#!/usr/bin/env python3
"""A mirrored relay pane attaches to the machine its terminal runs on.

A host that shows a relay pane (a terminal on a third machine) used to leave
it out of the layout it serves, so a viewer of that workspace saw nothing
there. Now the host tags the leaf with where the terminal lives, and the
viewer attaches to that machine itself, over its own SSH route. The bytes do
not pass through the host.

Topology, one app plus the staged remote GUI fixture:
- this app opens a relay pane to a shell on the fixture (it is the host);
- this app then mirrors that workspace through its own peer server (it is
  also the viewer), so the mirror receives the tagged leaf;
- the fixture is the owner. Its keychain is private to the run, so its
  machine key differs from this app's even when both run on one Mac.

Asserted:
- the mirror shows the relay pane as an origin cell, never as missing;
- the cell resolves to the saved fixture profile and attaches. A cell that
  first reports `unverifiedHost` (no key recorded yet) clears itself once the
  saved host is connected, which is what the banner's [Connect Host] does;
- typing into the cell reaches the same remote shell the host's relay pane
  shows;
- the cell is marked remote, so this app never serves it as its own;
- a dropped mirror subscription keeps the cell, attached;
- closing the cell asks the host to close its pane.

When the fixture runs on this Mac, a second relay pane reaches the same
fixture through its socket path directly. A direct path names nothing on the
owner, so the host cannot say where that terminal lives. Asserted:
- the mirror still shows that pane, blocked with `ownerIdentityUnknown`, with
  no session, marked remote, and a banner that offers Retry and no Close;
- the blocked cell survives a mirror reconnect.

Run it with the staged remote fixture and its GUI host:

  TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1 TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE=1 \\
  TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET=<host> TERMMESH_E2E_CANDIDATE_SHA=<HEAD> \\
  ./scripts/run-tests-v2.sh tests_v2/test_peer_mirror_origin_pane.py
"""
from __future__ import annotations

import json
import os
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

PROFILE_ENV = "TERMMESH_E2E_REMOTE_LEADER_HOST_PROFILE_JSON"


def _wait(predicate, timeout_s: float, interval_s: float = 0.3):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(interval_s)
    return None


def _text(c, sid: str) -> str:
    try:
        return c.read_terminal_text(sid)
    except termmeshError:
        return ""


def _surfaces(c, workspace: str) -> set[str]:
    return {sid for _, sid, _ in c.list_surfaces(workspace)}


def _origins(c) -> list[dict]:
    return list(c.peer_mirror_status().get("origins") or [])


def _one_origin(c) -> dict | None:
    origins = _origins(c)
    return origins[0] if len(origins) == 1 else None


def _settled(c) -> dict | None:
    origin = _one_origin(c)
    if origin and origin.get("state") in ("attached", "blocked", "this_mac"):
        return origin
    return None


def _blocked_phase(c, host_ws: str, remote_sock: str) -> None:
    before = _surfaces(c, host_ws)
    c._call("debug.peer.open_remote_pane", {"sock_path": remote_sock})
    added = _wait(lambda: _surfaces(c, host_ws) - before, timeout_s=60)
    if not added or len(added) != 1:
        raise termmeshError(f"expected one direct relay pane in the host workspace, got {added!r}")
    relay_sid = next(iter(added))

    origin = _wait(
        lambda: (o := _one_origin(c)) and o.get("state") == "blocked" and o, timeout_s=60
    )
    if not origin:
        raise termmeshError(f"the direct relay pane never showed as a blocked cell: {_origins(c)!r}")
    print(f"blocked cell: {origin!r}")
    if origin.get("reason") != "ownerIdentityUnknown":
        raise termmeshError(f"a direct relay pane must be blocked as ownerIdentityUnknown: {origin!r}")
    if origin.get("has_session") or not origin.get("remote_origin"):
        raise termmeshError(f"a blocked cell holds no session and is still remote: {origin!r}")
    buttons = (origin.get("banner") or {}).get("buttons") or []
    if len(buttons) != 1 or any("Close" in b or "닫기" in b for b in buttons):
        raise termmeshError(f"a blocked cell offers exactly Retry, never Close: {origin!r}")
    cell = origin["panel_id"]
    if "term-mesh" not in _text(c, cell) and "terminal" not in _text(c, cell).lower():
        raise termmeshError(f"the blocked cell does not explain itself: {_text(c, cell)!r}")

    dropped = c.peer_mirror_drop_subscription()
    if not dropped.get("dropped"):
        raise termmeshError(f"subscription drop refused: {dropped!r}")
    if not _wait(lambda: c.peer_mirror_status().get("subscription_alive"), timeout_s=90):
        raise termmeshError(f"the mirror never resubscribed: {c.peer_mirror_status()!r}")
    time.sleep(2.0)
    after = _one_origin(c)
    if not after or after.get("panel_id") != cell or after.get("reason") != "ownerIdentityUnknown":
        raise termmeshError(f"the reconnect replaced the blocked cell: {after!r}")

    c.close_surface(cell)
    if not _wait(lambda: relay_sid not in _surfaces(c, host_ws), timeout_s=30):
        raise termmeshError("closing the blocked cell did not close the host's relay pane")


def main() -> int:
    raw = os.environ.get(PROFILE_ENV, "").strip()
    profile = json.loads(raw)[0] if raw else {}
    target = profile.get("sshTarget", "")
    remote_sock = profile.get("remoteSocket", "")
    if not target or not remote_sock.endswith("gui-peer.sock"):
        print(
            "SKIP: needs the staged remote GUI fixture "
            "(TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1, TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE=1)"
        )
        return 0
    host_id = f"ssh:{target}"
    token = uuid.uuid4().hex[:8]

    with termmesh() as c:
        host_ws = c.new_workspace()
        if not _wait(lambda: _surfaces(c, host_ws), timeout_s=15):
            raise termmeshError("the new workspace has no surface")
        before = _surfaces(c, host_ws)

        # ── the host: a relay pane to a shell on the fixture.
        c._call("debug.peer.open_remote_pane", {"ssh_target": target, "remote_sock_path": remote_sock})
        result = _wait(lambda: c.peer_pane_status().get("last_open_result") or None, timeout_s=90)
        if not isinstance(result, dict) or not result.get("ok"):
            raise termmeshError(f"opening the relay pane failed: {result!r}")
        added = _wait(lambda: _surfaces(c, host_ws) - before, timeout_s=15)
        if not added or len(added) != 1:
            raise termmeshError(f"expected one relay pane in the host workspace, got {added!r}")
        relay_sid = next(iter(added))
        c.send_surface(relay_sid, f"echo RELAY_{token}\n")
        if not _wait(lambda: f"RELAY_{token}" in _text(c, relay_sid), timeout_s=20):
            raise termmeshError("the relay pane's remote shell never answered")

        # ── the viewer: mirror that workspace through this app's own server.
        c.select_workspace(host_ws)
        kicked = c._call("debug.peer.open_workspace_mirror", {"live": True})
        if not (kicked or {}).get("started"):
            raise termmeshError(f"live mirror kick failed: {kicked!r}")
        if not _wait(lambda: c.peer_mirror_status().get("leaf_count") == len(before) + 1, timeout_s=90):
            raise termmeshError(f"the mirror never showed every pane: {c.peer_mirror_status()!r}")

        origin = _wait(lambda: _settled(c), timeout_s=60)
        if not origin:
            raise termmeshError(f"the relay pane never settled as an origin cell: {_origins(c)!r}")
        print(f"first resolution: {origin!r}")
        if origin.get("state") == "blocked" and origin.get("reason") == "unverifiedHost":
            if "Connect Host" not in json.dumps(origin.get("banner") or {}) and \
                    "호스트 연결" not in json.dumps(origin.get("banner") or {}, ensure_ascii=False):
                raise termmeshError(f"an unverified owner must offer to connect the host: {origin!r}")
            c.peer_host_connect(host_id)
            origin = _wait(
                lambda: (o := _one_origin(c)) and o.get("state") == "attached" and o, timeout_s=90
            )
            if not origin:
                raise termmeshError(f"connecting the saved host did not clear the cell: {_origins(c)!r}")
        if origin.get("state") != "attached":
            raise termmeshError(f"the origin cell did not attach: {origin!r}")
        if origin.get("resolved_host") != host_id:
            raise termmeshError(f"the cell attached through {origin.get('resolved_host')!r}, not {host_id!r}")
        if not origin.get("has_session") or not origin.get("remote_origin"):
            raise termmeshError(f"an attached cell must hold a session and be marked remote: {origin!r}")
        if origin.get("banner"):
            raise termmeshError(f"an attached cell must not show the blocked banner: {origin!r}")
        cell = origin["panel_id"]

        # ── bytes go to the owner: the host's relay pane sees what the cell typed.
        c.send_surface(cell, f"echo ORIGIN_{token}\n")
        if not _wait(lambda: f"ORIGIN_{token}" in _text(c, relay_sid), timeout_s=20):
            raise termmeshError("typing into the origin cell did not reach the owner's shell")
        if not _wait(lambda: f"ORIGIN_{token}" in _text(c, cell), timeout_s=20):
            raise termmeshError("the origin cell does not show the owner's output")

        # ── a mirror reconnect keeps the cell and its session.
        dropped = c.peer_mirror_drop_subscription()
        if not dropped.get("dropped"):
            raise termmeshError(f"subscription drop refused: {dropped!r}")
        if not _wait(lambda: c.peer_mirror_status().get("subscription_alive"), timeout_s=90):
            raise termmeshError(f"the mirror never resubscribed: {c.peer_mirror_status()!r}")
        time.sleep(2.0)
        after = _one_origin(c)
        if not after or after.get("panel_id") != cell or after.get("state") != "attached":
            raise termmeshError(f"the reconnect replaced or detached the origin cell: {after!r}")

        # ── closing the cell closes the host's pane, not the owner's shell directly.
        c.close_surface(cell)
        if not _wait(lambda: relay_sid not in _surfaces(c, host_ws), timeout_s=30):
            raise termmeshError("closing the origin cell did not close the host's relay pane")
        if not _wait(lambda: not _origins(c), timeout_s=30):
            raise termmeshError(f"the closed cell stayed in the mirror: {_origins(c)!r}")

        if target == "localhost" and Path(remote_sock).is_socket():
            _blocked_phase(c, host_ws, remote_sock)
        else:
            print("blocked phase skipped: the fixture socket is not on this Mac")

    print("PASS: a mirrored relay pane attached to its owner and behaved like any mirrored pane")
    return 0


if __name__ == "__main__":
    sys.exit(main())
