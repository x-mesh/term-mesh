#!/usr/bin/env python3
"""Daemon-owned panes draw on the right rows after any short grid change.

A relay pane's own terminal could shrink and grow back during a zoom, a slide
or a layout pass. Its rows moved up, but the program behind it was never told,
or found the size it already had. A program that draws by absolute row (Claude
Code) then drew below its earlier output until the pane was really resized.

Every pane runs a program that draws that way and redraws in full only when
SIGWINCH finds a different size, as Node does. The test zooms each pane and
back at several speeds, and resizes the window and back, then checks that each
pane shows each full-width row once, on the rows the program draws them on.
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
APP_DEBUG_LOG = Path("/tmp/cmux-debug-com.termmesh.app.debug.log")
PAINTER_PATH = f"/tmp/term-mesh-e2e-box-painter-{os.getpid()}.py"
PAINTER = r'''
import os, signal, sys, time
size = None
changed = True
def winch(*_):
    global changed
    changed = True
signal.signal(signal.SIGWINCH, winch)
n = 0
while True:
    n += 1
    if changed:
        changed = False
        now = os.get_terminal_size()
        if now != size:
            size = now
            sys.stdout.write("\x1b[2J")
    c, r = size
    sys.stdout.write(
        "\x1b[%d;1H%s\x1b[%d;1H> \x1b[%d;1H%s\x1b[%d;1HSTATUS n=%06d\x1b[1;1HBOX rows=%d cols=%d \x1b[%d;3H"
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


def problem(c, sid: str):
    """What is wrong with the pane's screen, or None."""
    grid = c.read_grid(sid)
    if not grid.get("ok"):
        return f"read_grid failed: {grid}"
    rows = int(grid["rows"])
    lines = grid["grid_text"].split("\n")[:rows]
    box = re.search(r"BOX rows=(\d+) cols=(\d+)", lines[0])
    borders = [i + 1 for i, line in enumerate(lines) if line.startswith("=====")]
    size = (int(box.group(1)), int(box.group(2))) if box else None
    if size != (rows, int(grid["cols"])):
        return f"grid {rows}x{grid['cols']}, program drew for {size}, borders on {borders}"
    if borders != [rows - 3, rows - 1]:
        return f"borders on {borders}, expected {[rows - 3, rows - 1]}"
    return None


def log_size() -> int:
    return APP_DEBUG_LOG.stat().st_size if APP_DEBUG_LOG.exists() else 0


def print_log(since: int) -> None:
    if not APP_DEBUG_LOG.exists():
        return
    with APP_DEBUG_LOG.open("rb") as f:
        f.seek(since)
        text = f.read().decode("utf-8", "replace")
    keep = [l for l in text.split("\n") if re.search(r"zoom\.|relay\.resize|portal\.sync\.result|portal\.hidden", l)]
    for line in keep[:80]:
        print("    log " + line[:330])


def main() -> int:
    old_setting = defaults_read()
    ws = None
    failures = []
    try:
        Path(PAINTER_PATH).write_text(PAINTER)
        set_enabled(True)
        with termmesh(SOCKET_PATH) as c:
            c._call("debug.app.activate")
            ws = c.new_workspace()
            first = c.list_surfaces(ws)[0][1]
            c.wait_for_terminal_text(first, timeout_s=15)

            def split(of: str, direction: str) -> str:
                res = c._call("surface.split", {"surface_id": of, "direction": direction, "focus": True}) or {}
                sid = res.get("surface_id")
                if not sid:
                    fail(f"surface.split returned no surface: {res}")
                c.send_surface(sid, "echo SID=$TERMMESH_SURFACE_ID\n")
                wait_for(lambda: DAEMON_ID.search(c.read_terminal_text(sid)), 20, "a daemon-owned shell")
                return sid

            # The layout the bug was seen in: two panes side by side below a
            # row that is itself split both ways.
            low_left = split(first, "down")
            low_right = split(low_left, "right")
            high_right = split(first, "right")
            high_low = split(first, "down")
            panes = [low_left, low_right, high_right, high_low]
            for sid in panes:
                c.send_surface(sid, f"python3 {PAINTER_PATH}\n")
            for sid in panes:
                wait_for(lambda sid=sid: problem(c, sid) is None, 15, "the box to be drawn")

            def check(label: str, act) -> None:
                since = log_size()
                act()
                deadline = time.time() + 4
                time.sleep(1.0)
                bad = {}
                while time.time() < deadline:
                    bad = {sid: p for sid in panes if (p := problem(c, sid))}
                    if not bad:
                        break
                    time.sleep(0.3)
                print(f"{label}: {'ok' if not bad else bad}", flush=True)
                if not bad:
                    return
                print_log(since)
                failures.extend(f"{label}: {panes.index(sid)} {p}" for sid, p in bad.items())
                for sid in bad:
                    c.send_surface(sid, "\x03")
                    time.sleep(0.3)
                    c.send_surface(sid, f"clear; python3 {PAINTER_PATH}\n")
                    wait_for(lambda sid=sid: problem(c, sid) is None, 10, "the box to be drawn again")

            def zoom_and_back(sid: str, stay: float) -> None:
                c.focus_surface(sid)
                time.sleep(0.2)
                c.simulate_shortcut("cmd+shift+enter")
                time.sleep(stay)
                c.simulate_shortcut("cmd+shift+enter")

            for index, sid in enumerate(panes):
                for stay in (1.0, 0.3, 0.1, 0.03, 0.0):
                    check(f"zoom pane {index} for {stay}s", lambda: zoom_and_back(sid, stay))

            for interval in (0, 10, 30, 60):
                check(
                    f"window resize and back, {interval}ms a step",
                    lambda: c._call("debug.window.drag_resize", {"delta": -300, "steps": 2, "interval_ms": interval}),
                )

            for sid in panes:
                c.send_surface(sid, "\x03")
            c.close_workspace(ws)
            ws = None
            if failures:
                fail("a pane's screen moved and its program was not told:\n" + "\n".join(failures))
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

    print("PASS: daemon-owned panes draw on the same rows after a zoom or a short resize")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
