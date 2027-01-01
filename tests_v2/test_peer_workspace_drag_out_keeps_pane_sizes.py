#!/usr/bin/env python3
"""A split peer workspace dragged out of the sidebar into a new window keeps each terminal inside its pane.

Real mouse events drag the row, because the socket cannot start an AppKit drag
session. SKIP without permission to post mouse events, or without `ssh localhost`.
"""
from __future__ import annotations

import os
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from peer_client import PeerClient, TermMeshDaemon
from termmesh import termmesh, termmeshError
from test_peer_workspace_reorder_drag import DOWN, HOST, MOVED, QUARTZ, UP, drag, mouse, wait
from test_workspace_move_keeps_pane_sizes import _check, _insets

ROUNDS = int(os.environ.get("TERMMESH_E2E_MOVE_ROUNDS", "4"))


def run(c: termmesh, peer: PeerClient) -> list[str]:
    def rows(window: str, **params) -> list[dict]:
        return c._call("debug.sidebar.peer_rows", {"window_id": window, "host": HOST, **params})["rows"]

    def row(window: str) -> dict:
        return wait("the workspace row", lambda: next(
            (r for r in rows(window) if r["title"] == "grid" and "x" in r), None))

    def windows() -> set[str]:
        return {w["id"] for w in c.list_windows()}

    def panes() -> int:
        return int(c.peer_mirror_status().get("leaf_count") or 0)

    c._call("debug.peer.profile.set", {
        "ssh_target": "localhost", "display_name": "dragout", "remote_socket": peer.socket_path,
    })
    c.peer_host_connect(HOST)
    home = c.current_window()
    other = c.current_workspace()
    c.activate_app()
    wait("the host's rows", lambda: any(r["title"] == "grid" for r in rows(home)), 60)
    rows(home, left=0)
    time.sleep(1)
    spot = row(home)
    for kind in (MOVED, DOWN, UP):
        mouse(kind, spot["x"], spot["y"])
    mirror = wait("the peer view", lambda: c.peer_mirror_status().get("workspace_id"), 60)
    c.select_workspace(mirror)
    wait("its first pane", lambda: panes() == 1)
    # Two rows of two: split down, then each row to the right.
    top = None
    for count, direction in ((2, "down"), (3, "right"), (4, "right")):
        time.sleep(1)
        if count == 2:
            top = c.list_surfaces(mirror)[0][1]
        if count == 4:
            c.focus_surface(top)
            time.sleep(0.5)
        try:
            c.new_split(direction)
        except termmeshError as exc:
            # The request goes to the host, so nothing is created here yet.
            if "Failed to create split" not in str(exc):
                raise
        wait(f"{count} panes", lambda: panes() == count)
    time.sleep(2)
    before = _insets(c, 4)

    failures: list[str] = []
    for index in range(ROUNDS):
        hidden = index % 2 == 1
        c.select_workspace(other if hidden else mirror)
        time.sleep(1)
        if index >= ROUNDS // 2:
            # Close a fifth pane right before the drag, so the move starts
            # from a split tree that has just collapsed.
            c.select_workspace(mirror)
            c.focus_surface(c.list_surfaces(mirror)[-1][1])
            time.sleep(0.5)
            try:
                c.new_split("right")
            except termmeshError as exc:
                if "Failed to create split" not in str(exc):
                    raise
            wait("the fifth pane", lambda: panes() == 5)
            time.sleep(1)
            c.close_surface(c.list_surfaces(mirror)[-1][1])
            wait("four panes again", lambda: panes() == 4)
            time.sleep(1.5)
            before = _insets(c, 4)
            if hidden:
                c.select_workspace(other)
                time.sleep(0.5)
        known = windows()
        spot = row(home)
        header = spot["y"] - spot["height"] / 2 + 14
        bottom = float(QUARTZ.CGDisplayPixelsHigh(QUARTZ.CGMainDisplayID()))
        right = float(QUARTZ.CGDisplayPixelsWide(QUARTZ.CGMainDisplayID()))
        drag((spot["x"], header), (right - 60, bottom / 2))
        torn = wait("the new window", lambda: next(iter(windows() - known), None), 8)
        c.focus_window(torn)
        label = f"drag {index}{' hidden' if hidden else ''}"
        try:
            found = _check(c, before, label)
        except termmeshError as exc:
            found = [f"{label}: {exc}"]
        # Agents notify all the time, and each notification lays the
        # workspace out again in its new window.
        c.notify_surface(c.list_surfaces(mirror)[0][1], "drag-out")
        try:
            found += _check(c, before, f"{label} after a notification")
        except termmeshError as exc:
            found.append(f"{label} after a notification: {exc}")
        if found:
            c.screenshot(f"drag-out-{index}")
        failures += found
        c.move_workspace_to_window(mirror, home)
        c.focus_window(home)
        c.select_workspace(mirror)
        c.close_window(torn)
        time.sleep(1)
    return failures


def main() -> int:
    if not QUARTZ.CGPreflightPostEventAccess():
        print("SKIP: this process may not post mouse events")
        return 0
    if subprocess.run(["ssh", "-o", "BatchMode=yes", "localhost", "true"], capture_output=True).returncode:
        print("SKIP: needs `ssh localhost` with a key")
        return 0
    daemon = TermMeshDaemon()
    try:
        daemon.start()
        peer = PeerClient(str(daemon.peer_socket_path), display_name="dragout-e2e")
        peer.connect()
        peer.handshake()
        peer.create_workspace("grid")
        with termmesh() as c:
            try:
                failures = run(c, peer)
            finally:
                c._call("peer.host.force_disconnect", {"host": HOST, "confirm": True})
                c._call("debug.peer.profile.set", {"ssh_target": "localhost", "delete": True})
        peer.close()
    finally:
        daemon.cleanup()
    if failures:
        raise termmeshError("Terminals left their panes:\n  " + "\n  ".join(failures))
    print(f"PASS: terminals stay inside their panes across {ROUNDS} drags out of the window")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
