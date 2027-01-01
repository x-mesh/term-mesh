#!/usr/bin/env python3
"""v2 regression: a split workspace moved to another window keeps each terminal inside its pane.

The moved terminals were laid out at the sizes the new window's splits pass
through while they mount, and some stayed there: a left pane as wide as the
whole workspace, drawn over the pane beside it.

Each terminal's distance from its pane's edges is read before the move and must
be the same after it, in a new window and back in the first one.
"""

import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
ROUNDS = int(os.environ.get("TERMMESH_E2E_MOVE_ROUNDS", "4"))
SETTLE_S = 2.0


def _insets(c: termmesh, count: int) -> dict:
    found = {}
    for p in c.layout_debug().get("selectedPanels") or []:
        pane, view = p.get("paneFrame"), p.get("viewFrame")
        if p.get("panelType") != "terminal" or not pane or not view or p.get("hidden"):
            continue
        found[p["panelId"]] = (
            round(pane["width"] - view["width"]),
            round(pane["height"] - view["height"]),
            f'{view["width"]:.0f}x{view["height"]:.0f} in {pane["width"]:.0f}x{pane["height"]:.0f}',
        )
    if len(found) != count:
        raise termmeshError(f"Expected {count} visible terminals, got {found}")
    return found


def _check(c: termmesh, before: dict, where: str) -> list:
    time.sleep(SETTLE_S)
    after = _insets(c, len(before))
    return [
        f"{where}: {panel[:5]} is {now[2]}, was {before[panel][2]}"
        for panel, now in after.items()
        if max(abs(now[0] - before[panel][0]), abs(now[1] - before[panel][1])) > 2
    ]


def _mirror(c: termmesh) -> dict:
    status = (c._call("debug.peer.mirror_status", {}) or {}).get("status") or {}
    return (status.get("mirrors") or [{}])[0]


def _open_mirror(c: termmesh, panes: int) -> str:
    """Open the selected workspace again as a live peer view of this app."""
    c._call("debug.peer.open_workspace_mirror", {"live": True})
    deadline = time.time() + 90
    while time.time() < deadline:
        mirror = _mirror(c)
        if mirror.get("leaf_count") == panes and mirror.get("subscription_alive"):
            return mirror["workspace_id"]
        time.sleep(0.3)
    raise termmeshError(f"the peer view never showed {panes} panes: {_mirror(c)}")


def _split_in_four(c: termmesh, workspace: str) -> None:
    first = c.list_surfaces(workspace)[0][1]
    for direction in ("right", "down"):
        time.sleep(0.5)
        c.new_split(direction)
    time.sleep(0.5)
    c.focus_surface(first)
    c.new_split("down")


def _move_out_and_back(c: termmesh, workspace: str, home: str, label: str, behind: str = "") -> list:
    """Move `workspace` to a new window and back; return what left its pane.

    With `behind`, that workspace is the selected one when the move starts."""
    c.select_workspace(workspace)
    time.sleep(SETTLE_S)
    before = _insets(c, 4)
    if behind:
        c.select_workspace(behind)
        time.sleep(1)
    result = c._call("debug.workspace.tear_off", {"workspace_id": workspace})
    if result.get("outcome") != "moved_workspace":
        raise termmeshError(f"Expected moved_workspace, got {result}")
    window = result["window_id"]
    try:
        c.focus_window(window)
        failures = _check(c, before, f"{label} torn off")
        if behind:
            c.select_workspace(c.new_workspace(window_id=window))
            time.sleep(1)
        c.move_workspace_to_window(workspace, home)
        c.focus_window(home)
        c.select_workspace(workspace)
        return failures + _check(c, before, f"{label} moved back")
    finally:
        c.close_window(window)
        c.focus_window(home)


def main() -> int:
    failures = []
    with termmesh(SOCKET_PATH) as c:
        home = c.current_window()
        other = c.current_workspace()
        local = c.new_workspace()
        _split_in_four(c, local)
        for index in range(ROUNDS):
            failures += _move_out_and_back(c, local, home, f"local {index}")
        for index in range(ROUNDS):
            failures += _move_out_and_back(c, local, home, f"hidden local {index}", other)
        c.select_workspace(local)
        mirror = _open_mirror(c, 4)
        for index in range(ROUNDS):
            failures += _move_out_and_back(c, mirror, home, f"peer view {index}")
        for index in range(ROUNDS):
            failures += _move_out_and_back(c, mirror, home, f"hidden peer view {index}", other)
        c.close_workspace(mirror)
        c.close_workspace(local)
    if failures:
        raise termmeshError("Terminals left their panes:\n  " + "\n  ".join(failures))
    print(f"PASS: terminals stay inside their panes across {ROUNDS * 8} window moves")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
