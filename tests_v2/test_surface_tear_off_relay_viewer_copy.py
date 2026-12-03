#!/usr/bin/env python3
"""v2 regression: tearing off a relay viewer opens one more viewer in a new window.

A relay viewer shows a host-owned surface, so surface.tear_off on it must leave
the original viewer in place and attach a second viewer of the same surface in a
new window. Driven loopback through `debug.peer.open_remote_pane`, as in
test_peer_remote_pane.py. This is the first test that attaches a second viewer
to one loopback surface.

The mirror-workspace refusal is covered by TabTearOffPolicyTests: the loopback
fixture opens a remote pane in a local workspace, not a mirror workspace.
"""

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


def _wait_for(predicate, timeout_s: float, what: str):
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        try:
            last = predicate()
        except termmeshError:
            last = None
        if last:
            return last
        time.sleep(0.2)
    raise termmeshError(f"Timed out waiting for {what} (last={last!r})")


def _window_ids(c: termmesh) -> set[str]:
    return {str(w.get("id")) for w in c.list_windows()}


def _surface_ids(c: termmesh, workspace_id: str) -> list[str]:
    return [sid for _idx, sid, _focused in c.list_surfaces(workspace_id)]


def main() -> int:
    with termmesh() as c:
        sid = c.new_surface(panel_type="terminal")
        c.focus_surface(sid)
        _wait_for(lambda: c.read_terminal_text(sid).strip(), 10, "local shell prompt")

        status = c.peer_pane_status()
        if status.get("pane_sessions") or status.get("lease_count", 0) != 0:
            raise termmeshError(f"expected no pane sessions at baseline, got {status!r}")

        kicked = c.peer_open_remote_pane()
        if not kicked.get("started"):
            raise termmeshError(f"open_remote_pane did not start: {kicked!r}")
        result = _wait_for(
            lambda: c.peer_pane_status().get("last_open_result"), 60, "open_remote_pane result"
        )
        if not result.get("ok"):
            raise termmeshError(f"open_remote_pane failed: {result!r}")
        viewer = result["panel_id"]
        _wait_for(lambda: c.read_terminal_text(viewer).strip(), 20, "first viewer output")

        source_workspace = c.current_workspace()
        if viewer not in _surface_ids(c, source_workspace):
            raise termmeshError(f"viewer {viewer} not in the current workspace")
        windows_before = _window_ids(c)
        new_window = None
        copy = None
        try:
            torn = c.tear_off_surface(viewer)
            if torn.get("outcome") != "viewer_copy_started":
                raise termmeshError(f"Expected viewer_copy_started, got {torn}")

            _wait_for(lambda: len(c.peer_pane_status().get("pane_sessions") or []) == 2, 60,
                      "a second pane session")
            new_windows = _wait_for(lambda: _window_ids(c) - windows_before, 10, "the new window")
            if len(new_windows) != 1:
                raise termmeshError(f"Expected exactly one new window, got {new_windows}")
            new_window = next(iter(new_windows))

            workspaces = [wid for _i, wid, _t, _s in c.list_workspaces(window_id=new_window)]
            if len(workspaces) != 1:
                raise termmeshError(f"New window should hold one workspace, got {workspaces}")
            copies = _wait_for(lambda: (lambda ids: ids if len(ids) == 1 else None)(_surface_ids(c, workspaces[0])),
                               10, "a single viewer in the new window")
            copy = copies[0]
            if copy == viewer:
                raise termmeshError("The original viewer moved instead of being copied")
            _wait_for(lambda: c.read_terminal_text(copy).strip(), 20, "second viewer output")

            if viewer not in _surface_ids(c, source_workspace):
                raise termmeshError("The original viewer left its workspace")
            if c.peer_pane_status().get("lease_count") != 1:
                raise termmeshError(f"Both viewers should share one host lease: {c.peer_pane_status()!r}")
        finally:
            # Close the copy through its workspace: closing a window that holds a relay
            # viewer does not release the viewer's session (measured with plain
            # surface.move too, so it is not specific to tear-off).
            if new_window and new_window in _window_ids(c):
                for _i, wid, _t, _s in c.list_workspaces(window_id=new_window):
                    c.close_workspace(wid)
                if copy:
                    try:
                        _wait_for(lambda: len(c.peer_pane_status().get("pane_sessions") or []) == 1, 15,
                                  "the copy's session release after closing its workspace")
                    finally:
                        print("status_after_copy_close=" + repr(c.peer_pane_status()))
                c.close_window(new_window)
            c.close_surface(viewer)

        def _cleaned_up():
            s = c.peer_pane_status()
            return not (s.get("pane_sessions") or []) and s.get("lease_count", 1) == 0

        try:
            _wait_for(_cleaned_up, 15, "session and lease release after closing both viewers")
        finally:
            print("status_after_viewer_close=" + repr(c.peer_pane_status()))

    print("PASS: tearing off a relay viewer opens a second viewer in a new window and keeps the first")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
