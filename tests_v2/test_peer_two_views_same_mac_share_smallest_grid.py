#!/usr/bin/env python3
"""Two views of one host surface on the same Mac ask the host for the
smaller grid, whichever of them has focus.

One Mac can show a host pane twice: as a pane brought into a local
workspace and in a workspace mirror. Each view relays on its own connection.
Before the fix each asked for its own size, so the host followed whichever
was used last, and the other view drew output laid out for a grid it did not
have (wrapped lines, a TUI's status row glued onto another line).

Loopback, like `test_peer_remote_pane.py`: this app is both host and viewer.
`debug.peer.open_remote_pane` attaches one of this app's own surfaces as a
remote pane, then `debug.peer.open_workspace_mirror` mirrors the workspace
that holds the host surface, so the host surface has two relay views. The
test focuses each view in turn and requires the host grid to equal the
per-axis minimum of the two views' grids both times. Before the fix the
host grid followed the focused view, so one of the two checks failed. It
SKIPs when the two views already have the same grid.

Runner-only: run through `scripts/e2e-remote.sh` on mac-sub, never on a
development host.
"""
from __future__ import annotations

import base64
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


def _wait(predicate, timeout_s: float = 30.0, interval_s: float = 0.3) -> bool:
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        try:
            if predicate():
                return True
        except termmeshError:
            pass
        time.sleep(interval_s)
    return False


def _grid(c, surface_id: str) -> tuple[int, int]:
    g = c.read_grid(surface_id)
    if not g.get("ok"):
        raise termmeshError(f"read_grid failed for {surface_id}: {g!r}")
    return int(g["cols"]), int(g["rows"])


def _host_uuid(b64: str) -> str:
    return str(uuid.UUID(bytes=base64.b64decode(b64))).upper()


def main() -> int:
    with termmesh() as c:
        source = c.new_surface(panel_type="terminal")
        c.focus_surface(source)
        if not _wait(lambda: c.read_terminal_text(source).strip() != "", 15):
            raise termmeshError(f"surface {source} shell prompt never rendered")

        # 1. A pane brought into this workspace from this app's own peer server.
        kicked = c.peer_open_remote_pane()
        if not kicked.get("started"):
            raise termmeshError(f"open_remote_pane did not start: {kicked!r}")

        def open_result():
            result = c.peer_pane_status().get("last_open_result")
            return result if isinstance(result, dict) else None

        # The in-app Swift peer server's first ListSurfaces can take tens of
        # seconds; see test_peer_remote_pane.py.
        if not _wait(lambda: open_result() is not None, 90):
            raise termmeshError("open_remote_pane never reported a result")
        result = open_result()
        if not result.get("ok"):
            raise termmeshError(f"open_remote_pane failed: {result!r}")
        adopted = str(result["panel_id"]).upper()
        sessions = c.peer_pane_status().get("pane_sessions") or []
        if len(sessions) != 1:
            raise termmeshError(f"expected one pane session, got {sessions!r}")
        host_b64 = sessions[0]["surface_id"]
        host = _host_uuid(host_b64)

        # 2. The same host surface again, through a live mirror of this workspace.
        kicked = c._call("debug.peer.open_workspace_mirror", {"live": True}) or {}
        if not kicked.get("started"):
            raise termmeshError(f"live mirror kick failed: {kicked!r}")

        def mirror_view():
            panes = c.peer_mirror_status().get("panes") or []
            return next((p for p in panes if p.get("surface_id") == host_b64
                         and p.get("pane_health") == "live"), None)

        if not _wait(lambda: mirror_view() is not None, 90):
            raise termmeshError(
                f"no live mirror pane of host surface {host}: {c.peer_mirror_status()!r}"
            )
        mirror = str(mirror_view()["panel_id"]).upper()

        adopted_size = _grid(c, adopted)
        mirror_size = _grid(c, mirror)
        if adopted_size == mirror_size:
            print(f"SKIP: both views have the grid {adopted_size}; a missing minimum is not visible")
            return 0
        expected = (min(adopted_size[0], mirror_size[0]), min(adopted_size[1], mirror_size[1]))
        print(f"views: adopted={adopted_size} mirror={mirror_size} -> expected host grid {expected}")

        # 3. Whichever view has focus, the host grid is the smaller one.
        for name, view in (("adopted", adopted), ("mirror", mirror), ("adopted", adopted)):
            c._call("debug.app.activate")
            c.focus_surface(view)
            if not _wait(lambda: _grid(c, host) == expected, 20):
                raise termmeshError(
                    f"with the {name} view focused the host grid is {_grid(c, host)}, "
                    f"expected the smaller of the two views {expected} "
                    f"(adopted={_grid(c, adopted)} mirror={_grid(c, mirror)})"
                )
            print(f"{name} focused: host grid {expected}")

    print(f"PASS: two views of one host surface on this Mac keep the host at the smaller grid {expected}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
