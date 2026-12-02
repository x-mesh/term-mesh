#!/usr/bin/env python3
"""v2 regression: surface.tear_off moves a tab (or its whole workspace) into a new window.

Covers the moves a pane-tab drop outside every window performs:
- a surface with siblings moves alone; the live terminal keeps its scrollback and shell state
- the only surface of a workspace takes its workspace along
- the only surface of the only workspace in a window moves the window itself to the
  drop point, and stays put when no drop point is given
- the source window keeps its selected workspace and focused surface
"""

import os
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")


def _wait_for(predicate, timeout_s: float, what: str):
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        try:
            last = predicate()
        except termmeshError as exc:
            # A terminal that is still mounting answers with a retryable error.
            if not (getattr(exc, "data", None) or {}).get("retryable"):
                raise
            last = None
        if last:
            return last
        time.sleep(0.1)
    raise termmeshError(f"Timed out waiting for {what} (last={last!r})")


def _window_ids(c: termmesh) -> set[str]:
    return {str(w.get("id") or w.get("window_id")) for w in c.list_windows()}


def _surface_ids(c: termmesh, workspace_id: str) -> list[str]:
    return [sid for _idx, sid, _focused in c.list_surfaces(workspace_id)]


def _focused_surface(c: termmesh, workspace_id: str):
    return next((sid for _idx, sid, focused in c.list_surfaces(workspace_id) if focused), None)


def _plant_state(c: termmesh, surface_id: str) -> tuple[str, str]:
    marker = f"TEAROFF_MARK_{uuid.uuid4().hex[:8]}"
    value = f"tearoff_{uuid.uuid4().hex[:8]}"
    c.send_surface(surface_id, f"export TEAROFF_VAR={value}; echo {marker}\n")
    _wait_for(lambda: marker in c.read_terminal_text(surface_id), 10, f"marker {marker}")
    return marker, value


def _assert_state_survived(c: termmesh, surface_id: str, marker: str, value: str) -> None:
    if marker not in c.read_terminal_text(surface_id):
        raise termmeshError(f"Scrollback lost after tear-off: {marker} missing in {surface_id}")
    c.send_surface(surface_id, "echo VAR=$TEAROFF_VAR\n")
    _wait_for(lambda: f"VAR={value}" in c.read_terminal_text(surface_id), 10, "shell variable after tear-off")


def _expect_new_window(c: termmesh, before: set[str], result: dict) -> str:
    window_id = str(result.get("window_id") or "")
    if not window_id or window_id in before:
        raise termmeshError(f"Expected a new window id, got {result}")
    _wait_for(lambda: window_id in _window_ids(c), 5, "new window in window.list")
    return window_id


def main() -> int:
    created_windows: list[str] = []
    created_workspaces: list[str] = []
    with termmesh(SOCKET_PATH) as c:
        try:
            source_window = c.current_window()

            # Case 1: a surface with a sibling moves alone.
            ws_a = c.new_workspace()
            created_workspaces.append(ws_a)
            keep = _wait_for(lambda: (_surface_ids(c, ws_a) or [None])[0], 5, "first surface of ws_a")
            moving = c.new_surface(panel_type="terminal")
            _wait_for(lambda: moving in _surface_ids(c, ws_a), 5, "second surface in ws_a")
            marker, value = _plant_state(c, moving)

            selected_before = c.current_workspace()
            focused_before = _focused_surface(c, selected_before)
            windows_before = _window_ids(c)

            result = c.tear_off_surface(moving)
            if result.get("outcome") != "moved_surface":
                raise termmeshError(f"Expected moved_surface, got {result}")
            new_window = _expect_new_window(c, windows_before, result)
            created_windows.append(new_window)

            new_workspaces = [wid for _i, wid, _t, _s in c.list_workspaces(window_id=new_window)]
            if len(new_workspaces) != 1:
                raise termmeshError(f"New window should hold one workspace, got {new_workspaces}")
            _wait_for(lambda: _surface_ids(c, new_workspaces[0]) == [moving], 5,
                      "the moved surface alone in the new workspace")
            if _surface_ids(c, ws_a) != [keep]:
                raise termmeshError(f"Source workspace should keep only {keep}, got {_surface_ids(c, ws_a)}")
            _assert_state_survived(c, moving, marker, value)

            # Case 4: the source window's selection and focus did not move.
            if c.current_window() != source_window:
                raise termmeshError("tear_off changed the current window")
            if c.current_workspace() != selected_before:
                raise termmeshError("tear_off changed the source window's selected workspace")
            focused_after = _focused_surface(c, selected_before)
            if focused_before != moving and focused_after != focused_before:
                raise termmeshError(f"Focused surface changed: {focused_before} -> {focused_after}")

            # Case 2: the only surface of a workspace takes the workspace along.
            # Selected while planting, so its terminal mounts; ws_a is selected again before the tear-off.
            ws_b = c.new_workspace()
            created_workspaces.append(ws_b)
            only = _wait_for(lambda: (_surface_ids(c, ws_b) or [None])[0], 5, "surface of ws_b")
            marker_b, value_b = _plant_state(c, only)
            c.select_workspace(ws_a)
            windows_before = _window_ids(c)

            result = c.tear_off_surface(only)
            if result.get("outcome") != "moved_workspace" or result.get("workspace_id") != ws_b:
                raise termmeshError(f"Expected moved_workspace for {ws_b}, got {result}")
            new_window_b = _expect_new_window(c, windows_before, result)
            created_windows.append(new_window_b)
            _wait_for(lambda: [wid for _i, wid, _t, _s in c.list_workspaces(window_id=new_window_b)] == [ws_b],
                      5, "ws_b alone in the new window")
            if ws_b in [wid for _i, wid, _t, _s in c.list_workspaces(window_id=source_window)]:
                raise termmeshError("ws_b is still listed under the source window")
            _assert_state_survived(c, only, marker_b, value_b)

            # Case 3: the only surface of the only workspace stays put without a drop
            # point, and moves its own window (no new window) with one.
            lonely_surface = _surface_ids(c, ws_b)[0]
            windows_before = _window_ids(c)
            result = c.tear_off_surface(lonely_surface)
            if result.get("outcome") != "noop":
                raise termmeshError(f"Expected noop, got {result}")
            if _window_ids(c) != windows_before:
                raise termmeshError("noop tear-off changed the window list")
            result = c.tear_off_surface(lonely_surface, x=200, y=700)
            if result.get("outcome") != "moved_window" or str(result.get("window_id")) != new_window_b:
                raise termmeshError(f"Expected moved_window for {new_window_b}, got {result}")
            if _window_ids(c) != windows_before:
                raise termmeshError("moving the window changed the window list")
            if _surface_ids(c, ws_b) != [lonely_surface]:
                raise termmeshError("moving the window changed its surfaces")
        finally:
            for window_id in created_windows:
                try:
                    c.close_window(window_id)
                except termmeshError:
                    pass
            for workspace_id in created_workspaces:
                try:
                    c.close_workspace(workspace_id)
                except termmeshError:
                    pass

    print("PASS: surface.tear_off moves a surface or its workspace into a new window and keeps the terminal alive")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
