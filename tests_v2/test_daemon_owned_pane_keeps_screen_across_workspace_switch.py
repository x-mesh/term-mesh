#!/usr/bin/env python3
"""A daemon-owned pane draws on the right rows after its workspace was away.

Claude Code draws its input box and status rows once, by absolute position,
and afterwards rewrites only what changed. It also redraws the box when the
pane loses or gains focus. Leaving a workspace and coming back moved what the
pane's own terminal showed up by two rows while the daemon's PTY kept its
size, so the program was never told. Its next drawing landed two rows below
its earlier one: the old borders stayed, and the status row showed only the
digits that had changed since.

The test runs a program that draws the same way (two full-width rows and a
status row near the bottom, cursor parked above them, no redraw without
SIGWINCH), leaves the workspace and returns, and checks that the pane shows
each full-width row once, on the rows the program draws them on.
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
PAINTER_PATH = f"/tmp/term-mesh-e2e-box-painter-{os.getpid()}.py"
# Rewrites the box about ten times a second, the way a TUI answers a focus
# change: absolute rows, no clear, the cursor left on the input row.
PAINTER = r'''
import shutil, sys, time
c, r = shutil.get_terminal_size()
sys.stdout.write("\x1b[2J")
n = 0
while True:
    n += 1
    sys.stdout.write(
        "\x1b[%d;1H%s\x1b[%d;1H> \x1b[%d;1H%s\x1b[%d;1HSTATUS n=%06d\x1b[1;1HBOX rows=%d cols=%d\x1b[%d;3H"
        % (r - 3, "=" * c, r - 2, r - 1, "=" * c, r, n, r, c, r - 2)
    )
    sys.stdout.flush()
    time.sleep(0.1)
'''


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


def grid_rows(c, sid: str) -> list:
    grid = c.read_grid(sid)
    if not grid.get("ok"):
        fail(f"read_grid failed: {grid}")
    return grid["grid_text"].split("\n")[: int(grid["rows"])]


def border_rows(c, sid: str) -> list:
    return [i + 1 for i, line in enumerate(grid_rows(c, sid)) if line.startswith("=====")]


def main() -> int:
    old_setting = defaults_read()
    ws = None
    try:
        Path(PAINTER_PATH).write_text(PAINTER)
        set_enabled(True)
        with termmesh(SOCKET_PATH) as c:
            home = c.current_workspace()
            ws = c.new_workspace()
            first = c.list_surfaces(ws)[0][1]
            c.wait_for_terminal_text(first, timeout_s=15)
            res = c._call("surface.split", {"surface_id": first, "direction": "right", "focus": True}) or {}
            sid = res.get("surface_id")
            if not sid:
                fail(f"surface.split returned no surface: {res}")
            c.send_surface(sid, "echo SID=$TERMMESH_SURFACE_ID\n")
            wait_for(lambda: DAEMON_ID.search(c.read_terminal_text(sid)), 20, "a daemon-owned shell")

            c.send_surface(sid, f"python3 {PAINTER_PATH}\n")
            box = wait_for(
                lambda: re.search(r"BOX rows=(\d+) cols=(\d+)", grid_rows(c, sid)[0]), 15, "the box to be drawn"
            )
            rows = int(box.group(1))
            expected = [rows - 3, rows - 1]
            wait_for(lambda: border_rows(c, sid) == expected, 10, f"the borders on rows {expected}")

            failures = []
            for trip in (1, 2, 3):
                c.select_workspace(home)
                time.sleep(1.0)
                c.select_workspace(ws)
                time.sleep(1.5)
                got = border_rows(c, sid)
                print(f"trip {trip}: pty rows={rows}, borders drawn on {expected}, pane shows them on {got}")
                if got != expected:
                    failures.append(f"trip {trip}: borders on {got}, expected {expected}")

            c.send_surface(sid, "\x03")

            # A layout change made while the workspace is away still reaches
            # the pane once it is back.
            c.select_workspace(home)
            time.sleep(0.5)
            res = c._call("surface.split", {"surface_id": sid, "direction": "down", "focus": False}) or {}
            sibling = res.get("surface_id")
            if not sibling or sibling == sid:
                fail(f"surface.split while away returned no new surface: {res}")
            time.sleep(0.5)
            c.select_workspace(ws)

            def sizes(surface):
                grid = c.read_grid(surface)
                c.send_surface(surface, "clear; echo PTY=$(stty size | tr ' ' x)=\n")
                time.sleep(0.6)
                pty = re.search(r"PTY=(\d+)x(\d+)=", c.read_terminal_text(surface))
                return (int(grid["rows"]), int(grid["cols"])), pty and (int(pty.group(1)), int(pty.group(2)))

            # The pane that was split, and the pane made while nobody could
            # see it, which had no frame of its own until it was shown.
            for label, surface in (("split pane", sid), ("pane made while away", sibling)):
                def settled(surface=surface):
                    grid, pty = sizes(surface)
                    return (grid, pty) if pty == grid and 1 < grid[0] < rows - 5 else None

                try:
                    grid, pty = wait_for(settled, 10, f"the {label} to take its size")
                    print(f"split while away, {label}: pane grid {grid}, pty {pty}")
                except termmeshError:
                    grid, pty = sizes(surface)
                    failures.append(f"split while away, {label}: pane grid {grid}, pty {pty}, rows before {rows}")

            c.close_workspace(ws)
            ws = None
            if failures:
                fail(
                    "the pane's screen moved while its workspace was away, and the program was not told:\n"
                    + "\n".join(failures)
                )
    finally:
        if ws is not None:
            try:
                with termmesh(SOCKET_PATH) as c:
                    c.close_workspace(ws)
            except termmeshError:
                pass
        defaults_restore(old_setting)
        try:
            os.unlink(PAINTER_PATH)
        except OSError:
            pass

    print("PASS: a daemon-owned pane draws on the same rows after its workspace was away")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
