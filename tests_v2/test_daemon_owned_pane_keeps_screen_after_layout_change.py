#!/usr/bin/env python3
"""A daemon-owned pane still shows its screen after the layout changes back.

A program that draws once and then only rewrites what changed (Claude Code's
status line) depends on the terminal keeping what it drew. A daemon-owned pane
draws through a relay: when a layout change resizes the pane and then returns
it to the size it had, the daemon's PTY ends at the size it started with, so
the program gets no SIGWINCH and never redraws. Any rows the pane's own
terminal dropped while it was smaller stayed blank: the status line showed only
the digits that had changed since.

The test draws four marker rows at the bottom of a daemon-owned pane with a
program that never redraws, then changes the layout and brings it back
(a sibling split opened and closed, in both directions). It checks after each
change that the pane still shows every marker row.
"""

import os
import re
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
DAEMON_ID = re.compile(r"\bSID=([0-9a-f]{32})\b")
MARKERS = [f"MARK-{i}-KEEP-THIS-ROW" for i in range(4)]
# Draws the markers on the last four rows by absolute position, then waits.
# No WINCH handler: like a TUI that was not told its screen changed.
PAINT = (
    "clear; r=$(tput lines); i=0; "
    "while [ $i -lt 4 ]; do printf '\\033[%d;3HMARK-%d-KEEP-THIS-ROW' $((r-i)) $i; i=$((i+1)); done; "
    "printf '\\033[1;1HPAINTED rows=%d cols=%d' $r $(tput cols); "
    # Leave the cursor on the row above the markers, as a TUI's input line
    # sits above its status rows.
    "printf '\\033[%d;3H> ' $((r-4)); sleep 600\n"
)


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wait_for(pred, timeout_s: float, what: str, step_s: float = 0.2):
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        try:
            last = pred()
            if last:
                return last
        except termmeshError as exc:
            last = exc
        time.sleep(step_s)
    fail(f"timed out after {timeout_s}s waiting for {what} (last={last!r})")


def set_enabled(on: bool) -> None:
    subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true" if on else "false"], check=True)


def defaults_read():
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def defaults_restore(old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    else:
        set_enabled(old == "1")


def missing_markers(c, sid: str) -> list:
    text = c.read_terminal_text(sid)
    return [m for m in MARKERS if m not in text]


def paint(c, sid: str) -> str:
    c.send_surface(sid, "\x03")
    time.sleep(0.3)
    c.send_surface(sid, PAINT)
    wait_for(lambda: not missing_markers(c, sid), 15, "the marker rows to be drawn")
    match = re.search(r"PAINTED rows=(\d+) cols=(\d+)", c.read_terminal_text(sid))
    return f"{match.group(1)}x{match.group(2)}" if match else "?"


def split_and_close(c, sid: str, direction: str, hold_s: float) -> None:
    res = c._call("surface.split", {"surface_id": sid, "direction": direction, "focus": False}) or {}
    sibling = res.get("surface_id")
    if not sibling:
        fail(f"surface.split {direction} returned no surface: {res}")
    time.sleep(hold_s)
    c.close_surface(sibling)
    time.sleep(1.5)


def main() -> int:
    old_setting = defaults_read()
    ws = None
    try:
        set_enabled(True)
        with termmesh(SOCKET_PATH) as c:
            ws = c.new_workspace()
            first = c.list_surfaces(ws)[0][1]
            c.wait_for_terminal_text(first, timeout_s=15)
            res = c._call("surface.split", {"surface_id": first, "direction": "right", "focus": True}) or {}
            sid = res.get("surface_id")
            if not sid:
                fail(f"surface.split returned no surface: {res}")
            c.send_surface(sid, "echo SID=$TERMMESH_SURFACE_ID\n")
            wait_for(lambda: DAEMON_ID.search(c.read_terminal_text(sid)), 20, "a daemon-owned shell")

            failures = []
            # 1.0 s lets each size reach the PTY; 0 s returns the pane to its
            # size before the relay sends the smaller one.
            for hold_s in (1.0, 0.0):
                for direction in ("down", "right", "up", "left"):
                    size = paint(c, sid)
                    split_and_close(c, sid, direction, hold_s)
                    missing = missing_markers(c, sid)
                    print(f"{direction} hold={hold_s}: painted at {size}, missing after the change: {missing or 'none'}")
                    if missing:
                        tail = "\n".join(c.read_terminal_text(sid).splitlines()[-8:])
                        failures.append(f"{direction} hold={hold_s} (painted at {size}): lost {missing}\n{tail}")

            c.send_surface(sid, "\x03")
            c.close_workspace(ws)
            ws = None
            if failures:
                fail("the pane lost rows a layout change brought back:\n" + "\n---\n".join(failures))
    finally:
        if ws is not None:
            try:
                with termmesh(SOCKET_PATH) as c:
                    c.close_workspace(ws)
            except termmeshError:
                pass
        defaults_restore(old_setting)

    print("PASS: a daemon-owned pane keeps its screen when a layout change returns it to the same size")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
