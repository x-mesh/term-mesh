#!/usr/bin/env python3
"""v2 regression: a pane split while another one is zoomed gets its width.

A split that gets its size from the layout of the split around it was not put
back at its own ratio. When the zoom began during the split's slide, a pane
split off the hidden side ended with no width.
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


def widths(c: termmesh) -> list:
    """Width of every terminal on screen, left to right."""
    views = [p["viewFrame"] for p in c.layout_debug().get("selectedPanels") or []
             if p.get("viewFrame") and p.get("inWindow") and not p.get("hidden")]
    return [round(v["width"]) for v in sorted(views, key=lambda v: v["x"])]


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
    if len(widths(c)) != 1:
        return [f"the pane is not zoomed: {widths(c)}"]
    split(c, workspace, second, "left")
    time.sleep(SETTLE_S)
    columns = widths(c)
    if len(columns) != 3 or max(columns) - min(columns) > TOLERANCE:
        return [f"3 columns are {columns} wide"]
    return []


def main() -> int:
    failures = []
    with termmesh(SOCKET_PATH) as c:
        c.activate_app()
        for attempt in range(3):
            workspace = c.new_workspace()
            try:
                c.select_workspace(workspace)
                time.sleep(SETTLE_S)
                found = split_while_zoomed(c, workspace, c.list_surfaces(workspace)[0][1])
                print(f"attempt {attempt}: {found or 'ok'}", flush=True)
                failures += found
            finally:
                c.close_workspace(workspace)
    if failures:
        raise termmeshError("Columns are not equal: " + "; ".join(failures))
    print("PASS: columns keep equal widths when a pane splits during a zoom")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
