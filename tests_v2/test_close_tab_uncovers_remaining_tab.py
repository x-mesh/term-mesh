#!/usr/bin/env python3
"""Closing a tab shows the tab left in its pane, not the closed tab's last frame.

Reported on 0.316.0-preview.10 with claude running in a daemon-owned tab: a
tab opened next to it and closed again left its own last frame on screen, and
keys typed there reached the hidden claude. The closed tab's portal view stayed
above the remaining tab until some later portal sync dropped it; selection,
focus and the remaining tab's own rendering were already right.

Each case opens a pane with tab A, adds tab B to the same pane, fills B with
red cells, closes B and reads the window screenshot. The case fails when the
top of the pane is still red. Before the close the same check must see B's
red, or the pixel check could not tell a stale frame from a good one.

Cases: app shell next to app shell, daemon shell next to daemon shell, and an
app shell next to a daemon shell, with A on its primary screen and on its
alternate screen (claude draws there), closed by surface.close and by Cmd+W.
Typed text must also reach A after the close.
"""

import os
import re
import struct
import subprocess
import sys
import time
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
DAEMON_ID = re.compile(r"\bSID=([0-9a-f]{32})\b")
APP_ID = re.compile(r"\bSID=([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\b")

# (name, A is daemon-owned, B is daemon-owned, A on its alternate screen, how B closes)
CASES = [
    ("app-app", False, False, False, "socket"),
    ("daemon-daemon", True, True, False, "socket"),
    ("daemon-app", True, False, False, "socket"),
    ("daemon-app-alt-cmdw", True, False, True, "cmd-w"),
]
# The share of red pixels at which B's frame counts as shown or as still there.
SHOWN_RED = 0.5
STALE_RED = 0.05


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wait_for(pred, timeout_s: float, what: str, step_s: float = 0.1):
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
    subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool",
                    "true" if on else "false"], check=True)


def defaults_read():
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY],
                       capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def defaults_restore(old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    else:
        set_enabled(old == "1")


def png_rows(path: str, last_row: int):
    """Rows 0..last_row of an 8-bit RGB/RGBA non-interlaced PNG, and the image's
    width, height and bytes per pixel. Standard library only: the test Macs
    have no imaging package."""
    data = Path(path).read_bytes()
    pos, idat, width, height, bpp = 8, b"", 0, 0, 0
    while pos < len(data):
        length, kind = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + length]
        if kind == b"IHDR":
            width, height, depth, color, _c, _f, interlace = struct.unpack(">IIBBBBB", body)
            if depth != 8 or color not in (2, 6) or interlace:
                fail(f"unsupported PNG {path}: depth={depth} color={color} interlace={interlace}")
            bpp = 4 if color == 6 else 3
        elif kind == b"IDAT":
            idat += body
        elif kind == b"IEND":
            break
        pos += 12 + length
    raw = zlib.decompress(idat)
    stride = width * bpp
    rows, prev = [], bytearray(stride)
    for y in range(min(last_row + 1, height)):
        f = raw[y * (stride + 1)]
        cur = bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for i in range(stride):
            a = cur[i - bpp] if i >= bpp else 0
            b = prev[i]
            if f == 1:
                cur[i] = (cur[i] + a) & 255
            elif f == 2:
                cur[i] = (cur[i] + b) & 255
            elif f == 3:
                cur[i] = (cur[i] + ((a + b) >> 1)) & 255
            elif f == 4:
                c = prev[i - bpp] if i >= bpp else 0
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                cur[i] = (cur[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        rows.append(bytes(cur))
        prev = cur
    return rows, width, height, bpp


def red_share(shot_path: str, frame: dict) -> float:
    """Share of red pixels in the top of the pane drawn at `frame` (window
    coordinates, origin bottom-left) in a window screenshot."""
    _rows, _w, height, _b = png_rows(shot_path, 0)
    top = height - int(frame["y"] + frame["height"])
    y0, y1 = top + 10, min(top + 400, height - 1)
    x0, x1 = int(frame["x"]) + 20, int(frame["x"] + frame["width"]) - 20
    rows, width, _h, bpp = png_rows(shot_path, y1)
    red = total = 0
    for y in range(y0, y1, 4):
        row = rows[y]
        for x in range(x0, min(x1, width), 4):
            r, g, b = row[x * bpp], row[x * bpp + 1], row[x * bpp + 2]
            total += 1
            red += r > g + 60 and r > b + 40
    return red / total if total else 0.0


def ask_id(c, sid: str, pattern, timeout_s: float = 20.0) -> str:
    c.send_surface(sid, "echo SID=$TERMMESH_SURFACE_ID ANSWER=$((40+2))\n")

    def answered():
        text = c.read_terminal_text(sid)
        return pattern.search(text) if "ANSWER=42" in text else None
    return wait_for(answered, timeout_s, f"the shell in {sid} to answer").group(1)


def has_line(text: str, line: str) -> bool:
    return any(l.strip() == line for l in text.splitlines())


def pane_of(c, sid: str) -> str:
    for _i, pane_id, _n, _f in c.list_panes():
        if any(s == sid for _j, s, _t, _sel in c.list_pane_surfaces(pane_id)):
            return pane_id
    fail(f"no pane holds {sid}")


def selected_panel(c, pane_id: str) -> dict:
    for p in c.layout_debug().get("selectedPanels") or []:
        if str(p.get("paneId", "")).lower() == pane_id.lower():
            return p
    fail(f"debug.layout has no pane {pane_id}")


def run_case(c, ws: str, name: str, a_daemon: bool, b_daemon: bool, alt: bool, close: str) -> list:
    problems = []
    tag = name.upper().replace("-", "_")

    set_enabled(a_daemon)
    tab_a = c.new_pane("right")
    ask_id(c, tab_a, DAEMON_ID if a_daemon else APP_ID)
    pane_id = pane_of(c, tab_a)
    c.send_surface(tab_a, f"clear; echo A_{tag}\n")
    wait_for(lambda: has_line(c.read_terminal_text(tab_a), f"A_{tag}"), 10, f"{name}: A's line")
    if alt:
        # cat keeps the alternate screen up, the way claude does.
        c.send_surface(tab_a, f"printf '\\033[?1049h\\033[H\\033[2JALT_%s\\n' {tag}; cat\n")
        wait_for(lambda: has_line(c.read_terminal_text(tab_a), f"ALT_{tag}"), 10,
                 f"{name}: A on its alternate screen")

    set_enabled(b_daemon)
    tab_b = c.new_surface(pane=pane_id)
    ask_id(c, tab_b, DAEMON_ID if b_daemon else APP_ID)
    c.send_surface(tab_b, "clear; for i in $(seq 40); do printf '\\033[41m%*s\\033[0m\\n' $COLUMNS ''; done\n")
    c.focus_surface(tab_b)
    time.sleep(0.8)
    before = c.screenshot(label=f"before-{name}")
    shown = red_share(before["path"], selected_panel(c, pane_id)["viewFrame"])
    if shown < SHOWN_RED:
        problems.append(f"{name}: B's red cells are not on screen before the close "
                        f"({shown:.2f}, {before['path']}), so the check cannot judge this case")

    if close == "socket":
        c.close_surface(tab_b)
    else:
        c.activate_app()
        c.focus_surface(tab_b)
        time.sleep(0.3)
        c.simulate_shortcut("cmd+w")
    wait_for(lambda: tab_b not in {s for _i, s, _f in c.list_surfaces(ws)}, 10, f"{name}: B to close")
    time.sleep(1.0)

    sel = selected_panel(c, pane_id)
    if str(sel.get("panelId", "")).lower() != tab_a.lower():
        problems.append(f"{name}: the pane selects {sel.get('panelId')}, not A {tab_a}")
    after = c.screenshot(label=f"after-{name}")
    stale = red_share(after["path"], sel["viewFrame"])
    print(f"{name}: red share before the close {shown:.2f}, after {stale:.2f}")
    if stale > STALE_RED:
        problems.append(f"{name}: the closed tab's frame still covers A "
                        f"(red share {stale:.2f}, {after['path']})")

    typed = f"TYPED_{tag}"
    c.activate_app()
    c.simulate_type(f"{typed}\n")
    try:
        wait_for(lambda: typed in c.read_terminal_text(tab_a), 5, f"{name}: typed text in A")
    except termmeshError as exc:
        problems.append(str(exc))

    try:
        c.close_surface(tab_a)
    except termmeshError:
        pass
    return problems


def main() -> int:
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    old_setting = defaults_read()
    problems = []
    try:
        with termmesh(SOCKET_PATH) as c:
            ws = c.new_workspace()
            time.sleep(0.5)
            try:
                c.wait_for_terminal_text(c.list_surfaces(ws)[0][1], timeout_s=15)
                for case in CASES:
                    problems += run_case(c, ws, *case)
            finally:
                try:
                    c.close_workspace(ws)
                except termmeshError:
                    pass
    finally:
        defaults_restore(old_setting)
    if problems:
        fail("; ".join(problems))
    print("PASS: closing a tab shows the tab left in its pane and sends keys there")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
