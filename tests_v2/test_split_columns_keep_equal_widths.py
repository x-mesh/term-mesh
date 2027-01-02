#!/usr/bin/env python3
"""v2 regression: panes split off a nested column get the width the layout gives them.

A split evens out every column, which moves the divider of an enclosing split
and of the one inside it together. The inner one was skipped, so two columns
shared the space of one and the last stayed twice as wide.
"""

import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
SETTLE_S = 1.5
# Dividers and the window's edge take a few points from some columns.
TOLERANCE = 16


def _widths(c: termmesh, count: int) -> list:
    views = [p["viewFrame"] for p in c.layout_debug().get("selectedPanels") or []
             if p.get("viewFrame") and p.get("inWindow") and not p.get("hidden")]
    if len(views) != count:
        raise termmeshError(f"Expected {count} terminals on screen, got {views}")
    return [round(v["width"]) for v in sorted(views, key=lambda v: v["x"])]


def _split(c: termmesh, workspace: str, surface: str, direction: str) -> str:
    known = {s[1] for s in c.list_surfaces(workspace)}
    c._call("surface.split", {"surface_id": surface, "workspace_id": workspace, "direction": direction})
    time.sleep(SETTLE_S)
    return next(s[1] for s in c.list_surfaces(workspace) if s[1] not in known)


def main() -> int:
    with termmesh(SOCKET_PATH) as c:
        c.activate_app()
        workspace = c.new_workspace()
        try:
            c.select_workspace(workspace)
            time.sleep(SETTLE_S)
            first = c.list_surfaces(workspace)[0][1]
            second = _split(c, workspace, first, "right")
            failures = []
            for count, direction in ((3, "right"), (4, "left")):
                _split(c, workspace, second, direction)
                widths = _widths(c, count)
                if max(widths) - min(widths) > TOLERANCE:
                    failures.append(f"{count} columns are {widths} wide")
        finally:
            c.close_workspace(workspace)
    if failures:
        raise termmeshError("Columns are not equal: " + "; ".join(failures))
    print("PASS: columns keep equal widths when a nested column splits")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
