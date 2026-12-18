#!/usr/bin/env python3
"""Loopback mirror and adopted pane share one host PTY on a test Mac.

Under the default latest-viewer policy, focus, zoom and restore must
resize the host even with a smaller background view still attached.
Run through scripts/e2e-remote.sh on a test Mac.
"""
from __future__ import annotations

import base64
import os
import subprocess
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

        def check(label, view, matches=lambda grid: True):
            # Focus switches can change the sidebar and settle in several steps.
            previous = None
            stable_since = time.monotonic()

            def settled():
                nonlocal previous, stable_since
                pair = (_grid(c, view), _grid(c, host))
                if previous != pair:
                    previous = pair
                    stable_since = time.monotonic()
                return (pair[0] == pair[1] and matches(pair[0])
                        and time.monotonic() - stable_since >= 1)

            if not _wait(settled, 20):
                print(c.screenshot("grid-failure"))
                raise termmeshError(
                    f"{label}: host={_grid(c, host)} adopted={_grid(c, adopted)} "
                    f"mirror={_grid(c, mirror)}"
                )
            print(f"{label}: view and host={previous[0]}", flush=True)
            return previous[0]

        c._call("debug.app.activate")
        c.focus_surface(adopted)
        original = check("adopted", adopted)
        c.simulate_shortcut("cmd+shift+enter")
        cols, rows = check("zoom", adopted, lambda grid: grid[0] > original[0])
        # Confirm the shell actually sees the new PTY size, independently
        # of the host and viewer render grids. Input follows the passive check.
        c.send_surface(adopted, "printf 'GRID='; stty size\n")
        expected = f"GRID={rows} {cols}"
        if not _wait(lambda: expected in c.read_terminal_text(adopted), 10):
            raise termmeshError(f"zoomed shell did not report {expected}")
        print(f"zoomed shell: {expected}")
        if os.environ.get("TERMMESH_E2E_GRID_SCREENSHOT"):
            subprocess.run(["/usr/sbin/screencapture", "-x", "-m",
                            "/tmp/term-mesh-grid-zoom.png"], check=True)
        c.simulate_shortcut("cmd+shift+enter")
        check("restore", adopted, lambda grid: grid == original)
        c.focus_surface(mirror)
        check("mirror", mirror)
        c.focus_surface(adopted)
        check("return", adopted)

    print("PASS: host follows active view through zoom, restore and focus changes")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
