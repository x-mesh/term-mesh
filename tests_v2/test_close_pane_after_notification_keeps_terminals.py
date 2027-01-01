#!/usr/bin/env python3
"""v2 regression: closing a pane keeps the terminals of the panes that stay on screen.

A notification for a terminal changes its unread ring. When another pane closed
after that, the view about to be removed took the terminal back from the view
that replaced it, and the terminal left the window together with it.
"""

import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
SETTLE_S = 1.5


def _off_screen(c: termmesh, expected: list) -> list:
    """What keeps each expected terminal from filling its pane, empty when nothing does."""
    panels = {p.get("panelId"): p for p in c.layout_debug().get("selectedPanels") or []}
    problems = []
    for index, surface in expected:
        p = panels.get(surface) or {}
        pane, view = p.get("paneFrame"), p.get("viewFrame")
        if p.get("hidden") or not p.get("inWindow") or not pane or not view:
            problems.append(f"terminal {index} is off screen: {p}")
        elif pane["width"] - view["width"] > 20 or view["width"] - pane["width"] > 2:
            problems.append(f"terminal {index} is {view['width']:.0f} wide in a {pane['width']:.0f} pane")
    return problems


def _close_after_notification(c: termmesh, notified: int, closed: int) -> list:
    workspace = c.new_workspace()
    try:
        c.select_workspace(workspace)
        for direction in ("right", "down"):
            time.sleep(0.5)
            c.new_split(direction)
        time.sleep(SETTLE_S)
        surfaces = list(enumerate(s[1] for s in c.list_surfaces(workspace)))
        if len(surfaces) != 3:
            raise termmeshError(f"Expected 3 terminals, got {surfaces}")
        before = _off_screen(c, surfaces)
        if before:
            raise termmeshError(f"Terminals missing before the close: {before}")
        c.notify_surface(surfaces[notified][1], "regression")
        time.sleep(0.5)
        c.close_surface(surfaces[closed][1])
        time.sleep(SETTLE_S)
        problems = _off_screen(c, [s for s in surfaces if s[0] != closed])
        return [f"notified {notified}, closed {closed}: {problem}" for problem in problems]
    finally:
        c.close_workspace(workspace)
        time.sleep(0.3)


def main() -> int:
    failures = []
    with termmesh(SOCKET_PATH) as c:
        c.activate_app()
        for closed in range(3):
            for notified in range(3):
                if notified != closed:
                    failures += _close_after_notification(c, notified, closed)
    if failures:
        raise termmeshError("Terminals left the screen:\n  " + "\n  ".join(failures))
    print("PASS: terminals stay on screen when another pane closes after a notification")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
