#!/usr/bin/env python3
"""v2 regression: panes have the size the layout gives them after a zoom.

A split that gets its size from the layout of the split around it was not put
back at its own ratio. A pane split while another one was zoomed could end with
no width, and a divider moved by hand came back somewhere else.
"""

import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
SETTLE_S = 1.5
# Dividers and the window's edge take a few points from some panes.
TOLERANCE = 16


def sizes(c: termmesh, axis: str) -> list:
    """Size of every terminal on screen, left to right or top to bottom."""
    views = [p["viewFrame"] for p in c.layout_debug().get("selectedPanels") or []
             if p.get("viewFrame") and p.get("inWindow") and not p.get("hidden")]
    place, size = ("x", "width") if axis == "width" else ("y", "height")
    return [round(v[size]) for v in sorted(views, key=lambda v: v[place])]


def split(c: termmesh, workspace: str, surface: str, direction: str) -> str:
    known = {s[1] for s in c.list_surfaces(workspace)}
    c._call("surface.split", {"surface_id": surface, "workspace_id": workspace, "direction": direction})
    return next(s[1] for s in c.list_surfaces(workspace) if s[1] not in known)


def zoom(c: termmesh, surface: str) -> None:
    c.focus_surface(surface)
    c.simulate_shortcut("cmd+shift+enter")


def split_while_zoomed(c: termmesh, workspace: str, first: str) -> list:
    second = split(c, workspace, first, "right")
    # The split still slides in.
    zoom(c, first)
    time.sleep(SETTLE_S)
    if len(sizes(c, "width")) != 1:
        return [f"the pane is not zoomed: {sizes(c, 'width')}"]
    split(c, workspace, second, "left")
    time.sleep(SETTLE_S)
    widths = sizes(c, "width")
    if len(widths) != 3 or max(widths) - min(widths) > TOLERANCE:
        return [f"3 columns are {widths} wide"]
    return []


def zoom_with_a_moved_divider(c: termmesh, workspace: str, first: str) -> list:
    third = split(c, workspace, first, "down")
    time.sleep(SETTLE_S)
    split(c, workspace, third, "down")
    time.sleep(SETTLE_S)
    second = split(c, workspace, first, "down")
    time.sleep(SETTLE_S)
    even = sizes(c, "height")
    c.focus_surface(third)
    c._call("pane.resize", {"workspace_id": workspace, "direction": "down", "amount": 60})
    time.sleep(SETTLE_S)
    before = sizes(c, "height")
    if len(before) != 4 or max(before) - min(before) < 2 * TOLERANCE:
        return [f"the divider did not move: {even} -> {before}"]
    zoom(c, second)
    time.sleep(SETTLE_S)
    zoom(c, second)
    time.sleep(SETTLE_S)
    after = sizes(c, "height")
    print(f"rows {before} -> {after}", flush=True)
    if len(after) != 4 or any(abs(a - b) > 4 for a, b in zip(before, after)):
        return [f"4 rows were {before} high before the zoom and {after} after it"]
    return []


def main() -> int:
    failures = []
    with termmesh(SOCKET_PATH) as c:
        c.activate_app()
        for check in (split_while_zoomed, split_while_zoomed, split_while_zoomed, zoom_with_a_moved_divider):
            workspace = c.new_workspace()
            try:
                c.select_workspace(workspace)
                time.sleep(SETTLE_S)
                found = check(c, workspace, c.list_surfaces(workspace)[0][1])
                print(f"{check.__name__}: {found or 'ok'}", flush=True)
                failures += found
            finally:
                c.close_workspace(workspace)
    if failures:
        raise termmeshError("Panes lost their sizes: " + "; ".join(failures))
    print("PASS: panes keep the sizes of the layout across a zoom")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
