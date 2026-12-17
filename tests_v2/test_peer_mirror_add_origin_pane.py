#!/usr/bin/env python3
"""A mirror viewer adds a relay pane to the host's workspace.

A relay pane (a terminal on a third machine) brought into a mirror cannot
move there: the mirror only shows the host's layout. Instead the viewer asks
the host (`AddOriginPaneRequest`), the host opens one more relay pane on the
owner over its own SSH route, and the viewer's mirror shows that pane as an
origin cell attached to the owner directly. The design is
`docs/design/relay-add-pane-to-host-workspace.md`, section 9.

Topology, one app plus the staged remote GUI fixture, as in
`test_peer_mirror_origin_pane.py`:
- this app opens a relay pane to a shell on the fixture in workspace A;
- this app mirrors its own workspace B through its own peer server, so it is
  both the host of B and the viewer of the mirror;
- the fixture is the owner. Its keychain is private to the run, so its
  machine key differs from this app's even when both run on one Mac.

Asserted:
- bringing A's relay pane into the mirror (`debug.surface.bring_here`, the
  Option+Return and drop path) asks the host, which answers `added`. The
  relay pane stays in A. B gains exactly one pane, and B's focused pane and
  the selected workspace do not change;
- the mirror shows the new pane as an origin cell attached to the fixture
  profile. Text typed there shows in the cell, in the host's new pane and in
  A's relay pane;
- closing that cell closes only the host's new pane: A's relay pane and the
  fixture shell stay;
- with the fixture profile hidden from the request handler, the answer is
  `noMatchingHost`; with the Settings toggle off it is `disabled`. Neither
  changes B;
- a pane that runs on this Mac is never sent: the viewer and the host are
  the same Mac here, so the viewer sees that the host owns it.

The host-side `ownerIsHost` answer needs a viewer on another Mac, so this
single-app run cannot reach it. A unit test covers it
(`AddOriginPaneTests.testHostDoesNotAttachAnOriginWithItsOwnKey`).

Run it with the staged remote fixture and its GUI host:

  TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1 TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE=1 \\
  TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET=<host> TERMMESH_E2E_CANDIDATE_SHA=<HEAD> \\
  ./scripts/run-tests-v2.sh tests_v2/test_peer_mirror_add_origin_pane.py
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


def _focused(c, workspace: str) -> str | None:
    return next((sid for _, sid, focused in c.list_surfaces(workspace) if focused), None)


def _origins(c) -> list[dict]:
    return list(c.peer_mirror_status().get("origins") or [])


def _origin(c, panel_id: str) -> dict | None:
    return next((o for o in _origins(c) if o.get("panel_id") == panel_id), None)


def _add_state(c) -> dict:
    return dict(c.peer_mirror_status().get("add_origin_pane") or {})


def _settings(c, **params) -> dict:
    return dict(c._call("debug.peer.add_origin_pane_settings", params) or {})


def _open_relay_pane(c, workspace: str, params: dict, token: str) -> str:
    c.select_workspace(workspace)
    before = _surfaces(c, workspace)
    c._call("debug.peer.open_remote_pane", params)
    result = _wait(lambda: c.peer_pane_status().get("last_open_result") or None, timeout_s=90)
    if not isinstance(result, dict) or not result.get("ok"):
        raise termmeshError(f"opening the relay pane failed: {result!r}")
    added = _wait(lambda: _surfaces(c, workspace) - before, timeout_s=15)
    if not added or len(added) != 1:
        raise termmeshError(f"expected one new relay pane, got {added!r}")
    sid = next(iter(added))
    c.send_surface(sid, f"echo RELAY_{token}\n")
    if not _wait(lambda: f"RELAY_{token}" in _text(c, sid), timeout_s=20):
        raise termmeshError(f"the relay pane's shell never answered: {_text(c, sid)!r}")
    return sid


def _ask(c, source_sid: str, mirror_ws: str) -> str:
    """Bring `source_sid` into the mirror and return the host's answer."""
    before = _add_state(c).get("answers", 0)
    reply = c._call("debug.surface.bring_here", {"surface_id": source_sid, "workspace_id": mirror_ws}) or {}
    if not reply.get("accepted"):
        raise termmeshError(f"the viewer did not send the add request: {reply!r}, {_add_state(c)!r}")
    state = _wait(lambda: (s := _add_state(c)).get("answers", 0) > before and s, timeout_s=120)
    if not state:
        raise termmeshError(f"the host never answered the add request: {_add_state(c)!r}")
    print(f"answer: {state!r}")
    return str(state.get("last"))


def _refused_without_change(c, source_sid: str, mirror_ws: str, host_ws: str, expected: str) -> None:
    before = _surfaces(c, host_ws)
    answer = _ask(c, source_sid, mirror_ws)
    if answer != expected:
        raise termmeshError(f"expected {expected!r}, got {answer!r}")
    time.sleep(1.0)
    if _surfaces(c, host_ws) != before:
        raise termmeshError(f"a refused add changed the host workspace: {before!r} -> {_surfaces(c, host_ws)!r}")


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
        _settings(c, accept=True, hide_host=None)
        try:
            # ── workspace A: a relay pane to the fixture, and a local shell.
            source_ws = c.new_workspace()
            if not _wait(lambda: _surfaces(c, source_ws), timeout_s=15):
                raise termmeshError("workspace A has no surface")
            local_sid = sorted(_surfaces(c, source_ws))[0]
            relay_sid = _open_relay_pane(
                c, source_ws, {"ssh_target": target, "remote_sock_path": remote_sock}, f"A{token}"
            )

            # ── workspace B, hosted here, and this app's mirror of it.
            host_ws = c.new_workspace()
            if not _wait(lambda: _surfaces(c, host_ws), timeout_s=15):
                raise termmeshError("workspace B has no surface")
            host_panes = len(_surfaces(c, host_ws))
            c.select_workspace(host_ws)
            kicked = c._call("debug.peer.open_workspace_mirror", {"live": True})
            if not (kicked or {}).get("started"):
                raise termmeshError(f"live mirror kick failed: {kicked!r}")
            if not _wait(lambda: c.peer_mirror_status().get("leaf_count") == host_panes, timeout_s=90):
                raise termmeshError(f"the mirror never showed B: {c.peer_mirror_status()!r}")
            mirror_ws = c.peer_mirror_status().get("workspace_id")
            if not mirror_ws:
                raise termmeshError(f"the mirror reports no workspace: {c.peer_mirror_status()!r}")
            if not _wait(lambda: _add_state(c).get("accepts"), timeout_s=30):
                raise termmeshError(f"the host never offered pane.origin.add.v1: {_add_state(c)!r}")

            # ── a pane on this Mac is never sent.
            answers = _add_state(c).get("answers", 0)
            reply = c._call("debug.surface.bring_here", {"surface_id": local_sid, "workspace_id": mirror_ws}) or {}
            if reply.get("accepted"):
                raise termmeshError(f"the viewer accepted a pane that runs on this Mac: {reply!r}")
            time.sleep(1.0)
            if _add_state(c).get("answers", 0) != answers or _add_state(c).get("in_flight"):
                raise termmeshError(f"the viewer asked the host about its own pane: {_add_state(c)!r}")

            # ── the add: the host opens a relay pane, the mirror attaches it.
            selected = c.current_workspace()
            host_focus = _focused(c, host_ws)
            known_cells = {o.get("panel_id") for o in _origins(c)}
            before = _surfaces(c, host_ws)
            answer = _ask(c, relay_sid, mirror_ws)
            if answer != "added":
                raise termmeshError(f"the host did not add the pane: {_add_state(c)!r}")
            added = _wait(lambda: _surfaces(c, host_ws) - before, timeout_s=30)
            if not added or len(added) != 1:
                raise termmeshError(f"expected one new pane in B, got {added!r}")
            host_sid = next(iter(added))
            if relay_sid not in _surfaces(c, source_ws):
                raise termmeshError("the source relay pane left workspace A")
            if c.current_workspace() != selected:
                raise termmeshError(f"the add changed the selected workspace: {selected} -> {c.current_workspace()}")
            if _focused(c, host_ws) != host_focus:
                raise termmeshError(f"the add moved B's focus: {host_focus} -> {_focused(c, host_ws)}")

            def _new_cell():
                fresh = [o for o in _origins(c) if o.get("panel_id") not in known_cells]
                return fresh[0] if len(fresh) == 1 and fresh[0].get("state") == "attached" else None

            cell = _wait(_new_cell, timeout_s=90)
            if not cell:
                raise termmeshError(f"the added pane never attached in the mirror: {_origins(c)!r}")
            print(f"added cell: {cell!r}")
            if cell.get("resolved_host") != host_id or not cell.get("has_session") or not cell.get("remote_origin"):
                raise termmeshError(f"the cell must attach to {host_id} itself: {cell!r}")

            # ── one shell, three views.
            c.send_surface(cell["panel_id"], f"echo ADDED_{token}\n")
            for name, sid in (("mirror cell", cell["panel_id"]), ("host pane", host_sid), ("source pane", relay_sid)):
                if not _wait(lambda sid=sid: f"ADDED_{token}" in _text(c, sid), timeout_s=20):
                    raise termmeshError(f"the {name} does not show the shared shell: {_text(c, sid)!r}")

            # ── closing the cell closes only the host's pane.
            if not cell.get("forwards_close"):
                raise termmeshError(f"the cell would not forward its close: {cell!r}")
            c.close_surface(cell["panel_id"])
            if not _wait(lambda: host_sid not in _surfaces(c, host_ws), timeout_s=30):
                raise termmeshError("closing the cell did not close the host's pane")
            if relay_sid not in _surfaces(c, source_ws):
                raise termmeshError("closing the cell closed the source relay pane")
            c.send_surface(relay_sid, f"echo ALIVE_{token}\n")
            if not _wait(lambda: f"ALIVE_{token}" in _text(c, relay_sid), timeout_s=20):
                raise termmeshError("the fixture shell died with the closed cell")

            # ── refusals leave B alone.
            _settings(c, hide_host=host_id)
            _refused_without_change(c, relay_sid, mirror_ws, host_ws, "noMatchingHost")
            _settings(c, hide_host=None)
            _settings(c, accept=False)
            _refused_without_change(c, relay_sid, mirror_ws, host_ws, "disabled")
        finally:
            _settings(c, accept=True, hide_host=None)

    print("PASS: a mirror viewer adds a relay pane through the host's own route")
    return 0


if __name__ == "__main__":
    sys.exit(main())
