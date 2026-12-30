#!/usr/bin/env python3
"""Peer workspaces change places in the sidebar when dragged with the mouse.

Real mouse events drag the rows, because the socket cannot start an AppKit drag
session. An isolated daemon with three workspaces is the peer host.

Asserted:
- a row with no open mirror moves down and up;
- the order outlives a roster update from the host, and a workspace the host
  adds comes last;
- a click still opens the row, and a row with an open mirror moves too;
- a mirror open in another window still moves to this window when its row is
  dropped on this window's peer rows;
- Escape stops the scrolling that a drag at the edge of a long list started,
  even while the mouse button stays down.

SKIP without permission to post mouse events, or without `ssh localhost`.
"""
from __future__ import annotations

import ctypes
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from peer_client import PeerClient, TermMeshDaemon
from termmesh import termmesh, termmeshError

HOST = "ssh:localhost"
QUARTZ = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
FOUNDATION = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
DOWN, UP, MOVED, DRAGGED = 1, 2, 5, 6
EVENT_NUMBER_FIELD = 0
ESCAPE_KEY = 53
press_number = 0


class Point(ctypes.Structure):
    _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]


QUARTZ.CGPreflightPostEventAccess.restype = ctypes.c_bool
QUARTZ.CGEventCreateMouseEvent.restype = ctypes.c_void_p
QUARTZ.CGEventCreateMouseEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint32, Point, ctypes.c_uint32]
QUARTZ.CGEventCreateKeyboardEvent.restype = ctypes.c_void_p
QUARTZ.CGEventCreateKeyboardEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint16, ctypes.c_bool]
QUARTZ.CGEventSetIntegerValueField.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int64]
QUARTZ.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
FOUNDATION.CFRelease.argtypes = [ctypes.c_void_p]


def mouse(kind: int, x: float, y: float) -> None:
    # A mouse numbers its presses; the app tells one press from the next by it.
    global press_number
    press_number += kind == DOWN
    event = QUARTZ.CGEventCreateMouseEvent(None, kind, Point(x, y), 0)
    QUARTZ.CGEventSetIntegerValueField(event, EVENT_NUMBER_FIELD, press_number)
    QUARTZ.CGEventPost(0, event)
    FOUNDATION.CFRelease(event)
    time.sleep(0.03)


def press_escape() -> None:
    for down in (True, False):
        event = QUARTZ.CGEventCreateKeyboardEvent(None, ESCAPE_KEY, down)
        QUARTZ.CGEventPost(0, event)
        FOUNDATION.CFRelease(event)
        time.sleep(0.03)


def drag(start: tuple[float, float], end: tuple[float, float]) -> None:
    mouse(MOVED, *start)
    mouse(DOWN, *start)
    try:
        for step in range(1, 21):
            mouse(DRAGGED, *(a + (b - a) * step / 20 for a, b in zip(start, end)))
        for _ in range(10):
            mouse(DRAGGED, *end)
    finally:
        mouse(UP, *end)


def wait(what: str, predicate, timeout_s: float = 20.0):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        found = predicate()
        if found:
            return found
        time.sleep(0.2)
    raise termmeshError(f"timed out: {what}")


def run(c: termmesh, peer: PeerClient) -> None:
    def rows(window: str, **params) -> list[dict]:
        return c._call("debug.sidebar.peer_rows", {"window_id": window, "host": HOST, **params})["rows"]

    def order(window: str) -> list[str]:
        return [row["title"] for row in rows(window)]

    def drop(source: str, name: str, window: str, target: str, edge: int) -> None:
        """Drag `name` onto the upper (-1) or lower (1) half of `target`."""
        start = next(r for r in rows(source) if r["title"] == name)
        end = next(r for r in rows(window) if r["title"] == target)
        # The header line of the row: an open row also lists its panes.
        header = start["y"] - start["height"] / 2 + 14
        drag((start["x"], header), (end["x"], end["y"] + edge * (end["height"] / 2 - 4)))

    def expect(window: str, wanted: list[str], what: str) -> None:
        try:
            wait(what, lambda: order(window) == wanted, 5)
        except termmeshError:
            c.screenshot("peer-reorder")
            raise termmeshError(f"{what}: {order(window)}, wanted {wanted}")
        print(f"  ok: {what} ({wanted})")

    c._call("debug.peer.profile.set", {
        "ssh_target": "localhost", "display_name": "reorder", "remote_socket": peer.socket_path,
    })
    c.peer_host_connect(HOST)
    first = c.current_window()
    c.activate_app()
    base = wait("the host's rows", lambda: len(order(first)) == 4 and order(first), 60)
    wait("the rows to be drawn", lambda: all("x" in row for row in rows(first)))
    time.sleep(1)
    # The daemon sends its built-in workspace first and the rest by title.
    built_in = base[0]
    if base[1:] != ["one", "three", "two"]:
        raise termmeshError(f"unexpected host order: {base}")

    drop(first, "one", first, "two", 1)
    expect(first, [built_in, "three", "two", "one"], "a row with no mirror moves down")
    drop(first, "one", first, built_in, -1)
    expect(first, ["one", built_in, "three", "two"], "and up")

    peer.create_workspace("four")
    expect(first, ["one", built_in, "three", "two", "four"], "a roster update keeps the order")

    row = next(r for r in rows(first) if r["title"] == "two")
    mouse(MOVED, row["x"], row["y"])
    mouse(DOWN, row["x"], row["y"])
    mouse(UP, row["x"], row["y"])
    mirror = wait("a click opens the mirror", lambda: c.peer_mirror_status().get("workspace_id"), 60)
    time.sleep(2)
    drop(first, "two", first, "one", -1)
    expect(first, ["two", "one", built_in, "three", "four"], "a row with an open mirror moves")

    second = c.new_window()
    try:
        c.move_workspace_to_window(mirror, second, focus=True)
        rows(first, left=0)
        rows(second, left=700)
        wait("the second window's rows", lambda: all("x" in row for row in rows(second)))
        time.sleep(1)
        before = order(first)

        def home() -> str | None:
            return next((
                w["id"] for w in c.list_windows()
                if any(ws[1] == mirror for ws in c.list_workspaces(w["id"]))
            ), None)

        if home() != second:
            raise termmeshError(f"the mirror did not move to the second window: {home()}")
        drop(second, "two", first, "three", 1)
        wait("the mirror to move to the first window", lambda: home() == first, 5)
        if order(first) != before:
            raise termmeshError(f"a move between windows changed the order: {order(first)}")
        print("  ok: a drop from another window moves the mirror, not the row")
    finally:
        c.close_window(second)

    for index in range(60):
        peer.create_workspace(f"z{index:02}")
    wait("the long list", lambda: len(order(first)) == 65)
    c.focus_window(first)
    time.sleep(1)

    def places() -> dict[str, float]:
        return {r["title"]: r["y"] for r in rows(first) if "y" in r}

    row = next(r for r in rows(first) if r["title"] == "three")
    x, y = row["x"], row["y"]
    still = places()
    mouse(MOVED, x, y)
    mouse(DOWN, x, y)
    try:
        while places() == still:
            y += 6
            if y > row["y"] + 1500:
                c.screenshot("peer-reorder-scroll")
                raise termmeshError("a drag to the bottom edge did not scroll the list")
            mouse(DRAGGED, x, y)
        scrolling = places()
        time.sleep(0.2)
        if places() == scrolling:
            raise termmeshError("the list did not keep scrolling at the edge")
        press_escape()
        time.sleep(0.5)
        stopped = places()
        time.sleep(0.5)
        if places() != stopped:
            raise termmeshError("the list still scrolls after Escape cancelled the drag")
    finally:
        mouse(UP, x, y)
    print("  ok: Escape stops the scrolling of a cancelled drag")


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
        peer = PeerClient(str(daemon.peer_socket_path), display_name="reorder-e2e")
        peer.connect()
        peer.handshake()
        for title in ("one", "two", "three"):
            peer.create_workspace(title)
        with termmesh() as c:
            try:
                run(c, peer)
            finally:
                c._call("peer.host.force_disconnect", {"host": HOST, "confirm": True})
                c._call("debug.peer.profile.set", {"ssh_target": "localhost", "delete": True})
        peer.close()
    finally:
        daemon.cleanup()
    print("PASS: peer workspaces change places when dragged")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
