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
- the cell is marked remote, so this app never serves it as its own.

When the fixture runs on this Mac, a second relay pane reaches the same
fixture shell through its socket path directly. A direct path names nothing
on the owner, so the host cannot say where that terminal lives. Asserted:
- the mirror still shows that pane, blocked with `ownerIdentityUnknown`, with
  no session, marked remote, and a banner that offers Retry and no Close.

Then, with every cell present:
- a mirror reconnect keeps each cell, in the same panel and the same state;
- closing a cell asks the host to close its pane, blocked or attached.

Last, again only with the fixture on this Mac: the saved host is
disconnected, and the host opens a relay pane on the fixture daemon's socket,
which the saved profile does not name. This Mac knows the owner's key but not
that socket (`ownerSocketUnknown`). The new cell must connect the saved host
by itself, learn the daemon socket from it and attach, with no
`peer_host_connect` from the test.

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


def _origin(c, panel_id: str) -> dict | None:
    return next((o for o in _origins(c) if o.get("panel_id") == panel_id), None)


def _new_origin(c, known: set[str], states: tuple[str, ...]) -> dict | None:
    fresh = [o for o in _origins(c) if o.get("panel_id") not in known]
    if len(fresh) == 1 and fresh[0].get("state") in states:
        return fresh[0]
    return None


def _open_relay_pane(c, host_ws: str, params: dict, token: str, peer_sid: str | None) -> str:
    """Open a relay pane in `host_ws` and prove the new surface is it.

    The pane opens in the selected workspace. With the mirror selected, it
    would become a split request the host answers with a plain local shell.
    """
    c.select_workspace(host_ws)
    before = _surfaces(c, host_ws)
    c.focus_surface(sorted(before - {peer_sid})[0])
    c._call("debug.peer.open_remote_pane", params)
    result = _wait(lambda: c.peer_pane_status().get("last_open_result") or None, timeout_s=90)
    if not isinstance(result, dict) or not result.get("ok"):
        raise termmeshError(f"opening the relay pane failed: {result!r}")
    added = _wait(lambda: _surfaces(c, host_ws) - before, timeout_s=15)
    if not added or len(added) != 1:
        raise termmeshError(f"expected one new relay pane in the host workspace, got {added!r}")
    sid = next(iter(added))
    c.send_surface(sid, f"echo RELAY_{token}\n")
    if not _wait(lambda: f"RELAY_{token}" in _text(c, sid), timeout_s=20):
        raise termmeshError(f"the new pane's shell never answered: {_text(c, sid)!r}")
    if peer_sid and not _wait(lambda: f"RELAY_{token}" in _text(c, peer_sid), timeout_s=20):
        raise termmeshError("the new pane is not the fixture shell the first relay pane shows")
    return sid


def _reconnect(c) -> None:
    before = c.peer_mirror_status().get("layout_recovery_generation", 0)
    dropped = c.peer_mirror_drop_subscription()
    if not dropped.get("dropped"):
        raise termmeshError(f"subscription drop refused: {dropped!r}")

    def _back() -> bool:
        m = c.peer_mirror_status()
        return (
            bool(m.get("subscription_alive"))
            and m.get("layout_recovery_generation", 0) > before
            and (m.get("layout_recovery") or {}).get("state") == "ready"
        )

    if not _wait(_back, timeout_s=90):
        raise termmeshError(f"the mirror never came back from the drop: {c.peer_mirror_status()!r}")


def _close_cell(c, host_ws: str, cell: dict, relay_sid: str) -> None:
    if not cell.get("forwards_close"):
        raise termmeshError(f"the cell would not forward its close: {cell!r}")
    c.close_surface(cell["panel_id"])
    if not _wait(lambda: relay_sid not in _surfaces(c, host_ws), timeout_s=30):
        raise termmeshError(
            "closing the origin cell did not close the host's relay pane: "
            f"{c.peer_mirror_status()!r}"
        )
    if not _wait(lambda: _origin(c, cell["panel_id"]) is None, timeout_s=30):
        raise termmeshError(f"the closed cell stayed in the mirror: {_origins(c)!r}")


def _host_row(c, host_id: str) -> dict:
    return next((h for h in c.peer_host_list() if h.get("id") == host_id), {})


def _socket_learned_without_asking(c, host_ws: str, host_id: str, target: str, daemon_sock: str, token: str) -> None:
    """The saved host keeps the owner's key but holds no connection, and its
    profile names the fixture app's socket, so the owner has not told this
    Mac about its daemon socket, where the host's next relay pane runs. The
    cell must connect that host without `peer_host_connect` and attach once
    the host reports the daemon socket as its own."""
    c.peer_host_disconnect(host_id)
    if not _wait(lambda: _host_row(c, host_id).get("state") != "connected", timeout_s=30):
        raise termmeshError(f"the saved host stayed connected: {_host_row(c, host_id)!r}")
    print(f"saved host before the new pane: {_host_row(c, host_id)!r}")
    known = {o["panel_id"] for o in _origins(c)}
    relay_sid = _open_relay_pane(
        c, host_ws, {"ssh_target": target, "remote_sock_path": daemon_sock}, f"C{token}", None
    )
    cell = _wait(lambda: _new_origin(c, known, ("attached", "blocked", "connecting", "this_mac")), timeout_s=60)
    if not cell:
        raise termmeshError(f"the relay pane never showed as an origin cell: {_origins(c)!r}")
    print(f"unknown-socket cell, first look: {cell!r}")
    panel = cell["panel_id"]
    # Every look until the attach. A cell that attaches straight away never
    # took the path under test, so the blocked look must come first.
    seen = [(cell.get("state"), cell.get("reason"))]

    def _attached():
        o = _origin(c, panel)
        if o:
            seen.append((o.get("state"), o.get("reason")))
        return o if o and o.get("state") == "attached" else None

    cell = _wait(_attached, timeout_s=90)
    if not cell:
        raise termmeshError(
            "a cell blocked on a socket the owner had not reported did not connect the saved host "
            f"and attach: {_origin(c, panel)!r}, host {_host_row(c, host_id)!r}"
        )
    if ("blocked", "ownerSocketUnknown") not in seen:
        raise termmeshError(f"the cell attached without first being blocked on the unknown socket: {seen!r}")
    if _host_row(c, host_id).get("state") != "connected":
        raise termmeshError(f"the cell attached but the saved host is not connected: {_host_row(c, host_id)!r}")
    if cell.get("resolved_host") != host_id or not cell.get("has_session"):
        raise termmeshError(f"the cell attached somewhere else or holds no session: {cell!r}")
    c.send_surface(panel, f"echo ASKED_NOBODY_{token}\n")
    if not _wait(lambda: f"ASKED_NOBODY_{token}" in _text(c, relay_sid), timeout_s=20):
        raise termmeshError("typing into the cell did not reach the owner's shell")
    _close_cell(c, host_ws, cell, relay_sid)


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
        local_panes = len(_surfaces(c, host_ws))

        # ── the host: a relay pane to a shell on the fixture.
        relay_sid = _open_relay_pane(
            c, host_ws, {"ssh_target": target, "remote_sock_path": remote_sock}, f"A{token}", None
        )

        # ── the viewer: mirror that workspace through this app's own server.
        c.select_workspace(host_ws)
        kicked = c._call("debug.peer.open_workspace_mirror", {"live": True})
        if not (kicked or {}).get("started"):
            raise termmeshError(f"live mirror kick failed: {kicked!r}")
        if not _wait(lambda: c.peer_mirror_status().get("leaf_count") == local_panes + 1, timeout_s=90):
            raise termmeshError(f"the mirror never showed every pane: {c.peer_mirror_status()!r}")

        settled = ("attached", "blocked", "this_mac")
        origin = _wait(lambda: _new_origin(c, set(), settled), timeout_s=60)
        if not origin:
            raise termmeshError(f"the relay pane never settled as an origin cell: {_origins(c)!r}")
        print(f"first resolution: {origin!r}")
        if origin.get("state") == "blocked" and origin.get("reason") == "unverifiedHost":
            if "Connect Host" not in json.dumps(origin.get("banner") or {}) and \
                    "호스트 연결" not in json.dumps(origin.get("banner") or {}, ensure_ascii=False):
                raise termmeshError(f"an unverified owner must offer to connect the host: {origin!r}")
            c.peer_host_connect(host_id)
            panel = origin["panel_id"]
            origin = _wait(
                lambda: (o := _origin(c, panel)) and o.get("state") == "attached" and o, timeout_s=90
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
        attached = origin["panel_id"]

        # ── bytes go to the owner: the host's relay pane sees what the cell typed.
        c.send_surface(attached, f"echo ORIGIN_{token}\n")
        if not _wait(lambda: f"ORIGIN_{token}" in _text(c, relay_sid), timeout_s=20):
            raise termmeshError("typing into the origin cell did not reach the owner's shell")
        if not _wait(lambda: f"ORIGIN_{token}" in _text(c, attached), timeout_s=20):
            raise termmeshError("the origin cell does not show the owner's output")

        # ── a direct relay pane names nothing on the owner: blocked, not missing.
        blocked = None
        direct_sid = None
        if target == "localhost" and Path(remote_sock).is_socket():
            direct_sid = _open_relay_pane(c, host_ws, {"sock_path": remote_sock}, f"B{token}", relay_sid)
            cell = _wait(lambda: _new_origin(c, {attached}, ("blocked",)), timeout_s=60)
            if not cell:
                raise termmeshError(f"the direct relay pane never showed as a blocked cell: {_origins(c)!r}")
            print(f"blocked cell: {cell!r}")
            if cell.get("reason") != "ownerIdentityUnknown":
                raise termmeshError(f"a direct relay pane must be blocked as ownerIdentityUnknown: {cell!r}")
            if cell.get("has_session") or not cell.get("remote_origin"):
                raise termmeshError(f"a blocked cell holds no session and is still remote: {cell!r}")
            buttons = (cell.get("banner") or {}).get("buttons") or []
            if len(buttons) != 1 or any("Close" in b or "닫기" in b for b in buttons):
                raise termmeshError(f"a blocked cell offers exactly Retry, never Close: {cell!r}")
            blocked = cell["panel_id"]
        else:
            print("blocked phase skipped: the fixture socket is not on this Mac")

        # ── a mirror reconnect keeps every cell in place.
        before = {o["panel_id"]: o.get("state") for o in _origins(c)}
        _reconnect(c)
        time.sleep(1.0)
        after = {o["panel_id"]: o.get("state") for o in _origins(c)}
        if after != before:
            raise termmeshError(f"the reconnect replaced or changed origin cells: before={before!r} after={after!r}")

        # ── closing a cell closes the host's pane, blocked first, then attached.
        if blocked:
            _close_cell(c, host_ws, _origin(c, blocked), direct_sid)
            if (_origin(c, attached) or {}).get("state") != "attached":
                raise termmeshError(f"closing the blocked cell disturbed the attached one: {_origins(c)!r}")
        _close_cell(c, host_ws, _origin(c, attached), relay_sid)

        # ── a known owner whose socket this Mac has not heard from it: the
        # cell connects the saved host itself and attaches, no click needed.
        daemon_sock = Path(remote_sock).parent / "term-meshd-peer.sock"
        if target == "localhost" and daemon_sock.is_socket():
            _socket_learned_without_asking(c, host_ws, host_id, target, str(daemon_sock), token)
        else:
            print("unknown-socket phase skipped: the fixture daemon socket is not on this Mac")

    print("PASS: mirrored relay panes attach to their owner or show why they cannot")
    return 0


if __name__ == "__main__":
    sys.exit(main())
