#!/usr/bin/env python3
"""Dragging a mirror tab to a pane edge moves the host surface.

An edge drop in a mirror workspace used to forward as a plain split: the host
kept the dragged tab where it was and opened a new shell in the new pane.

Asserted, with the host's first pane holding two tabs and its second one:
- dragging the second tab of the first mirror pane to that pane's upper edge
  gives the host one more pane and no new surface; the moved surface sits
  alone in a pane, and the mirror converges to the host's tabs;
- dragging the only tab of a pane to its own edge has nothing to move it
  beside: the host keeps its panes and surfaces.

Loopback: the app mirrors its own workspace through the in-app peer server,
so this covers the app host. The daemon host's move is covered by
daemon/term-meshd/src/peer/layout.rs tests.
"""
import base64
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


def _wait(predicate, timeout_s: float = 30.0, interval_s: float = 0.3):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(interval_s)
    return None


def _panes(c, workspace_id: str) -> list:
    """[(pane_id, [panel_id, ...])] in the order pane.list reports."""
    res = c._call("pane.list", {"workspace_id": workspace_id}) or {}
    out = []
    for pane in res.get("panes") or []:
        tabs = c._call(
            "pane.surfaces", {"workspace_id": workspace_id, "pane_id": pane["id"]}
        ) or {}
        out.append((pane["id"], [s["id"] for s in tabs.get("surfaces") or []]))
    return out


def _hex(panel_id: str) -> str:
    # A host terminal's wire surface id is its panel UUID's bytes.
    return panel_id.replace("-", "").lower()


def _mirror_rows(c) -> dict:
    """host surface hex → mirror panel id."""
    return {
        base64.b64decode(p["surface_id"]).hex(): p["panel_id"]
        for p in c.peer_mirror_status().get("panes") or []
    }


def _shape(c, host_ws: str, mirror_ws: str):
    host = [[_hex(t) for t in tabs] for _, tabs in _panes(c, host_ws)]
    panel_to_surface = {v: k for k, v in _mirror_rows(c).items()}
    mirror = [[panel_to_surface.get(t, "?") for t in tabs] for _, tabs in _panes(c, mirror_ws)]
    return host, mirror


def _converged(c, host_ws: str, mirror_ws: str, label: str) -> list:
    def check():
        host, mirror = _shape(c, host_ws, mirror_ws)
        return host if host == mirror else None

    host = _wait(check, timeout_s=30)
    if not host:
        host, mirror = _shape(c, host_ws, mirror_ws)
        raise termmeshError(f"{label}: mirror differs from host:\n host={host}\nmirror={mirror}")
    return host


def _all_live(c, expected: int) -> bool:
    panes = c.peer_mirror_status().get("panes") or []
    return len(panes) == expected and all(p.get("relay_liveness") == "live" for p in panes)


def _drag(c, workspace_id: str, panel_id: str, direction: str) -> None:
    try:
        c._call("surface.drag_to_split", {
            "workspace_id": workspace_id, "surface_id": panel_id, "direction": direction,
        })
    except termmeshError:
        pass  # forwarded or refused: the mirror changes nothing locally


def main() -> int:
    with termmesh() as c:
        host_ws = c.new_workspace()
        time.sleep(1.0)
        surfaces = c.list_surfaces(host_ws)
        seed = next((s for _, s, focused in surfaces if focused), None)
        seed = seed or (surfaces[0][1] if surfaces else None)
        if not seed:
            raise termmeshError("fresh workspace has no seed surface")
        c.focus_surface(seed)
        if not _wait(lambda: c.read_terminal_text(seed).strip() != "", timeout_s=15):
            raise termmeshError("seed surface never rendered")
        c.new_split("right")
        time.sleep(1.0)
        first_pane = _panes(c, host_ws)[0][0]
        c._call("surface.create", {"workspace_id": host_ws, "pane_id": first_pane, "type": "terminal"})
        time.sleep(1.0)
        layout = _panes(c, host_ws)
        if len(layout) != 2 or len(layout[0][1]) != 2 or len(layout[1][1]) != 1:
            raise termmeshError(f"expected panes of 2 and 1 tabs: {layout}")
        moving = layout[0][1][1]
        lone = layout[1][1][0]
        c.select_workspace(host_ws)
        time.sleep(0.5)

        kicked = c._call("debug.peer.open_workspace_mirror", {"live": True})
        if not (kicked or {}).get("started"):
            raise termmeshError(f"live mirror kick failed: {kicked!r}")
        if not _wait(lambda: _all_live(c, 3), timeout_s=90):
            raise termmeshError(f"mirror never reached 3 live tabs: {c.peer_mirror_status()!r}")
        mirror_ws = c.peer_mirror_status().get("workspace_id")
        if not mirror_ws:
            raise termmeshError("mirror reports no workspace id")
        _converged(c, host_ws, mirror_ws, "open")
        host_surfaces = sorted(_hex(t) for _, tabs in _panes(c, host_ws) for t in tabs)

        # ── the only tab of a pane, dropped on its own edge: nothing to move beside
        rows = _mirror_rows(c)
        _drag(c, mirror_ws, rows[_hex(lone)], "up")
        time.sleep(4.0)
        after = _panes(c, host_ws)
        if len(after) != 2 or sorted(_hex(t) for _, tabs in after for t in tabs) != host_surfaces:
            raise termmeshError(f"a lone-tab edge drop changed the host: {after}")
        print("PASS 1: a lone tab dropped on its own edge leaves the host unchanged")

        # ── the second tab of a two-tab pane, dropped on that pane's upper edge
        _drag(c, mirror_ws, rows[_hex(moving)], "up")

        def moved():
            panes = _panes(c, host_ws)
            return panes if len(panes) == 3 else None

        panes = _wait(moved, timeout_s=30)
        if not panes:
            raise termmeshError(f"host never gained the moved pane: {_panes(c, host_ws)}")
        now = sorted(_hex(t) for _, tabs in panes for t in tabs)
        if now != host_surfaces:
            raise termmeshError(f"the move opened or lost a surface: before={host_surfaces} after={now}")
        if [moving] not in [tabs for _, tabs in panes]:
            raise termmeshError(f"the moved surface does not sit alone in a pane: {panes}")
        _converged(c, host_ws, mirror_ws, "after move")
        print("PASS 2: an edge drop moved the host surface without a new shell")

        c.close_workspace(mirror_ws)
        print("OK test_peer_mirror_edge_drop_moves_surface")
        return 0


if __name__ == "__main__":
    sys.exit(main())
