#!/usr/bin/env python3
"""Experiment, not a regression test: which layout operation makes a
daemon-owned pane running Claude Code differ from the daemon's screen."""

import os
import re
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
DAEMON_ID = re.compile(r"\bSID=([0-9a-f]{32})\b")
TRUSTED_DIR = os.path.expanduser("~/work")



PAINTER = r"""
import os, signal, sys, time
stop = sys.argv[1]; split = len(sys.argv) > 2 and sys.argv[2] == "split"
def size():
    r, c = os.popen("stty size < /dev/tty").read().split(); return int(r), int(c)
state = {"n": 0, "redraw": True}
signal.signal(signal.SIGWINCH, lambda *_: state.__setitem__("redraw", True))
def w(b): os.write(1, b)
while not os.path.exists(stop):
    if state["redraw"]:
        state["redraw"] = False
        R, C = size()
        out = "\x1b[?2026h\x1b[2J\x1b[H"
        for i in range(1, R - 5):
            out += "\x1b[%d;1Hline %06d %s" % (i, state["n"] + i, "x" * (C - 20))
        out += "\x1b[%d;1H%s" % (R - 4, "-" * C)
        out += "\x1b[%d;1H> " % (R - 3)
        out += "\x1b[%d;1H%s" % (R - 2, "-" * C)
        out += "\x1b[%d;3HSTATUS-ROW-KEEP n=000000" % (R - 1)
        out += "\x1b[%d;3HMODE-ROW-KEEP" % R
        out += "\x1b[%d;3H\x1b[?2026l" % (R - 3)
        w(out.encode())
    k = 1 + state["n"] % 3
    head = "\x1b[?2026h\x1b[2;%dr" % (R - 6)
    body = "\x1b[%dS" % k
    for j in range(k):
        state["n"] += 1
        body += "\x1b[%d;1Hline %06d %s" % (R - 6 - k + 1 + j, state["n"] + R - 6, "y" * (C - 20))
    body += "\x1b[r\x1b[%d;22H%06d\x1b[%d;1H\x1b[%d;3H\x1b[?2026l" % (R - 1, state["n"], R, R - 3)
    if split:
        w(head.encode()); time.sleep(0.002); w(body.encode())
    else:
        w((head + body).encode())
    time.sleep(0.01)
w(b"\x1b[r")
time.sleep(600)
"""


def tm_agent() -> str:
    cli = os.environ.get("TERMMESH_CLI", "")
    for cand in (Path(cli).parent / "tm-agent", Path(cli).parent.parent / "Resources/bin/tm-agent"):
        if cand.exists():
            return str(cand)
    found = subprocess.run(["/usr/bin/find", str(Path(cli).parents[2]), "-name", "tm-agent"], capture_output=True, text=True)
    path = found.stdout.splitlines()[0] if found.stdout else ""
    if not path:
        raise termmeshError(f"tm-agent not found near {cli!r}")
    return path


def rows(text: str) -> list:
    out = [line.rstrip() for line in text.split("\n")]
    while out and not out[-1]:
        out.pop()
    return out


def daemon_rows(agent: str, peer: str, daemon_sid: str) -> list:
    r = subprocess.run(
        [agent, "peer", "snapshot", "--socket", peer, "--surface-id", daemon_sid],
        capture_output=True, text=True, timeout=20,
    )
    if r.returncode != 0:
        raise termmeshError(f"peer snapshot failed: {r.stderr[:200]}")
    return rows(r.stdout)


def app_rows(c, sid: str) -> list:
    res = c.read_grid(sid)
    if not res.get("ok"):
        raise termmeshError(f"read_grid failed: {res}")
    return rows(str(res.get("grid_text") or ""))


def differences(c, sid, agent, peer, daemon_sid) -> list:
    """Rows where the app and the daemon differ, compared from the bottom."""
    best = None
    for _ in range(4):
        a, d = app_rows(c, sid), daemon_rows(agent, peer, daemon_sid)
        n = min(len(a), len(d), 90)
        diff = [(i, a[len(a) - n + i], d[len(d) - n + i]) for i in range(n) if a[len(a) - n + i] != d[len(d) - n + i]]
        if best is None or len(diff) < len(best):
            best = diff
        if not diff:
            break
        time.sleep(0.7)
    return best


def main() -> int:
    base = DAEMON_SOCKET[:-len(".sock")] if DAEMON_SOCKET.endswith(".sock") else DAEMON_SOCKET
    peer = base + "-peer.sock"
    agent = tm_agent()
    old = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
    broken = []
    try:
        with termmesh(SOCKET_PATH) as c:
            ws = c.new_workspace()
            first = c.list_surfaces(ws)[0][1]
            c.wait_for_terminal_text(first, timeout_s=15)
            res = c._call("surface.split", {"surface_id": first, "direction": "right", "focus": True}) or {}
            sid = res["surface_id"]
            c.send_surface(sid, "echo SID=$TERMMESH_SURFACE_ID\n")
            deadline = time.time() + 20
            daemon_sid = None
            while time.time() < deadline and not daemon_sid:
                m = DAEMON_ID.search(c.read_terminal_text(sid))
                daemon_sid = m.group(1) if m else None
                time.sleep(0.2)
            if not daemon_sid:
                raise termmeshError("no daemon-owned shell")
            pane = [p for p in c.list_panes() if p[3]][0][1]
            mode = os.environ.get("PROBE_PAINTER", "")
            stop = f"/tmp/probe-painter-stop-{os.getpid()}"
            script = f"/tmp/probe-painter-{os.getpid()}.py"
            Path(script).write_text(PAINTER)

            def start_painter():
                if os.path.exists(stop):
                    os.remove(stop)
                c.send_surface(sid, f"clear; python3 {script} {stop} {mode}\n")
                time.sleep(2.5)

            def stop_painter():
                Path(stop).write_text("x")
                time.sleep(1.5)

            def restart_painter():
                c.send_surface(sid, "\x03")
                time.sleep(0.5)
                start_painter()

            start_painter()
            grid = c.read_grid(sid)
            print(f"painter up ({mode or 'whole frames'}): grid {grid.get('rows')}x{grid.get('cols')}")

            def split_close(direction, hold):
                r = c._call("surface.split", {"surface_id": sid, "direction": direction, "focus": False}) or {}
                time.sleep(hold)
                c.close_surface(r["surface_id"])

            def tab_in_pane(hold):
                other = c.new_surface(pane=pane)
                time.sleep(hold)
                c.close_surface(other)
                c.focus_surface(sid)

            def other_workspace(hold):
                ws2 = c.new_workspace()
                time.sleep(hold)
                c.select_workspace(ws)
                c.close_workspace(ws2)

            def resize_back(direction, back, amount):
                c.resize_pane(pane, direction, amount)
                c.resize_pane(pane, back, amount)

            def burst(fn, times, gap):
                for _ in range(times):
                    fn(); time.sleep(gap)

            ops = [
                ("no operation, 5 s of frames", lambda: time.sleep(5)),
                ("split down/right + close x10, hold 0", lambda: burst(lambda: (split_close("down", 0.0), split_close("right", 0.0)), 10, 0.1)),
                ("split down + close x6, hold 0.3", lambda: burst(lambda: split_close("down", 0.3), 6, 0.2)),
                ("split right + close x6, hold 0.3", lambda: burst(lambda: split_close("right", 0.3), 6, 0.2)),
                ("tab in the pane + close x5", lambda: burst(lambda: tab_in_pane(0.3), 5, 0.2)),
                ("other workspace + back x5", lambda: burst(lambda: other_workspace(0.4), 5, 0.2)),
                ("focus the first pane + back x10", lambda: burst(lambda: (c.focus_surface(first), c.focus_surface(sid)), 10, 0.1)),
            ]

            stop_painter()
            base_diff = differences(c, sid, agent, peer, daemon_sid)
            print(f"baseline differing rows: {len(base_diff)}")
            for i, a, d in base_diff:
                print(f"  row {i}: app={a[:90]!r}\n          dmn={d[:90]!r}")
            restart_painter()

            for name, op in ops:
                try:
                    op()
                except termmeshError as exc:
                    print(f"OP {name}: could not run: {exc}")
                    continue
                stop_painter()
                diff = differences(c, sid, agent, peer, daemon_sid)
                grid = c.read_grid(sid)
                print(f"OP {name}: differing rows {len(diff)} (grid {grid.get('rows')}x{grid.get('cols')})")
                if diff:
                    broken.append(name)
                    for i, a, d in diff[:6]:
                        print(f"  row {i}: app={a[:90]!r}\n          dmn={d[:90]!r}")
                restart_painter()

            c.send_surface(sid, "\x03")
            time.sleep(1)
            c.close_workspace(ws)
    finally:
        if old.returncode != 0:
            subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
        else:
            subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true" if old.stdout.strip() == "1" else "false"])
    print(f"PROBE RESULT: broken by {broken or 'nothing'}")
    return 1 if broken else 0


if __name__ == "__main__":
    raise SystemExit(main())
