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
# A pane at the edge of the window and one beside a divider differ by up to 4 points.
TOLERANCE = 8


def _insets(c: termmesh, expected: list) -> tuple:
    """Where each terminal sits relative to its pane, and the terminals with no place on screen."""
    panels = {p.get("panelId"): p for p in c.layout_debug().get("selectedPanels") or []}
    insets, missing = {}, []
    for index, surface in expected:
        p = panels.get(surface) or {}
        pane, view = p.get("paneFrame"), p.get("viewFrame")
        if p.get("hidden") or not p.get("inWindow") or not pane or not view:
            missing.append(f"terminal {index} is off screen: {p}")
            continue
        insets[index] = {
            "left": view["x"] - pane["x"],
            # Panes count y from the top of the window and terminals from the
            # bottom, so this sum is the same for every terminal in its pane.
            "bottom": view["y"] + pane["y"] + pane["height"],
            "width": pane["width"] - view["width"],
            "height": pane["height"] - view["height"],
        }
    return insets, missing


def _wait_unread(c: termmesh, surface: str) -> None:
    deadline = time.time() + 5
    while time.time() < deadline:
        if any(n.get("surface_id") == surface and not n.get("is_read") for n in c.list_notifications()):
            return
        time.sleep(0.05)
    raise termmeshError(f"No unread notification for {surface}: {c.list_notifications()}")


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
        before, missing = _insets(c, surfaces)
        if missing:
            raise termmeshError(f"Terminals missing before the close: {missing}")
        c.clear_notifications()
        c.notify_surface(surfaces[notified][1], "regression")
        _wait_unread(c, surfaces[notified][1])
        time.sleep(0.5)
        c.close_surface(surfaces[closed][1])
        time.sleep(SETTLE_S)
        after, problems = _insets(c, [s for s in surfaces if s[0] != closed])
        problems += [
            f"terminal {index} moved in its pane: {now}, was {before[index]}"
            for index, now in after.items()
            if any(abs(now[edge] - before[index][edge]) > TOLERANCE for edge in now)
        ]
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
