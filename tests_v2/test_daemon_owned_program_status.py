#!/usr/bin/env python3
"""A program in a daemon-owned pane learns in time that OSC 7501 is supported.

Claude Code asks `OSC 7501 ; ?` right before `CSI c` when it starts, and never
reports a status when the `CSI c` answer comes first. The daemon answered `CSI c` itself
but left the 7501 query to the app, whose answer had to travel back.

With terminal.daemonOwnedPanes.enabled on, the test writes both queries at once
in a daemon shell: the 7501 answer must come once, first, and end the way the
query did. A `state=` report from the same shell must reach the app.
"""

import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
REPORT_APP = "status-probe"
REPLY_PREFIX = b"\x1b]7501;?"
TERMINATORS = {"BEL": b"\x07", "ST": b"\x1b\\"}

# Reads the tty raw until it is quiet, noting when each chunk arrived.
CAPTURE = r'''
import json, os, select, sys, termios, time, tty
out, query = sys.argv[1], bytes.fromhex(sys.argv[2])
fd = sys.stdin.fileno()
old = termios.tcgetattr(fd)
tty.setraw(fd)
chunks = []
try:
    os.write(1, query)
    start = last = time.monotonic()
    while time.monotonic() - last < 1.5 and time.monotonic() - start < 6:
        if select.select([fd], [], [], 0.05)[0]:
            last = time.monotonic()
            chunks.append([round((last - start) * 1000, 1), os.read(fd, 4096).hex()])
finally:
    termios.tcsetattr(fd, termios.TCSAFLUSH, old)
with open(out + ".tmp", "w") as f:
    json.dump(chunks, f)
os.rename(out + ".tmp", out)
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


def daemon_pane(c, ws: str) -> str:
    first = c.list_surfaces(ws)[0][1]
    c.wait_for_terminal_text(first, timeout_s=15)
    before = {s for _i, s, _f in c.list_surfaces(ws)}
    c._call("surface.create", {"surface_id": first, "type": "terminal", "focus": True})
    sid = wait_for(lambda: [s for _i, s, _f in c.list_surfaces(ws) if s not in before], 15, "the new pane")[0]

    def attached():
        state = c._call("debug.daemon_fallback_banner", {"surface_id": sid}) or {}
        return state.get("daemon_owned") and state.get("pty_delivery")
    wait_for(attached, 30, "the pane to attach to its daemon shell")
    c.wait_for_terminal_text(sid, timeout_s=15)
    return sid


def query_problem(name: str, terminator: bytes, chunks: list) -> str:
    received = b"".join(bytes.fromhex(data) for _ms, data in chunks)
    status_at, da1_at = received.find(REPLY_PREFIX), received.find(b"\x1b[?")
    if status_at < 0:
        return f"{name}: no answer to OSC 7501 ; ?"
    if received.count(REPLY_PREFIX) != 1:
        return f"{name}: more than one answer to OSC 7501 ; ?"
    if da1_at < 0 or status_at > da1_at:
        return f"{name}: the OSC 7501 answer came after the CSI c answer"
    if not received[:da1_at].endswith(terminator):
        return f"{name}: the OSC 7501 answer does not end like the query"
    return ""


def main() -> int:
    old_setting = defaults_read()
    ws = None
    problems = []
    try:
        set_enabled(True)
        with tempfile.TemporaryDirectory(prefix="osc7501-", dir="/tmp") as work, termmesh(SOCKET_PATH) as c:
            script = Path(work, "capture.py")
            script.write_text(CAPTURE)
            ws = c.new_workspace()
            sid = daemon_pane(c, ws)

            for name, terminator in TERMINATORS.items():
                out = Path(work, name)
                query = b"\x1b]7501;?" + terminator + b"\x1b[c"
                c.send_surface(sid, f"python3 {script} {out} {query.hex()}\n")
                wait_for(out.exists, 20, f"the {name} capture")
                chunks = json.loads(out.read_text())
                print(f"{name}: " + "; ".join(f"{ms} ms {bytes.fromhex(data)!r}" for ms, data in chunks))
                problems.append(query_problem(name, terminator, chunks))

            c.send_surface(sid, f"printf '\\033]7501;state=working:app={REPORT_APP}\\033\\\\'\n")
            try:
                wait_for(
                    lambda: any(
                        str(entry.get("surface_id", "")).upper() == sid.upper()
                        and entry.get("app") == REPORT_APP
                        and entry.get("state") == "working"
                        for entry in c.program_statuses(ws)
                    ),
                    10,
                    "the app to hold the reported status",
                )
                print("report: reached the app")
            except termmeshError as exc:
                problems.append(f"report: {exc}; statuses={c.program_statuses(ws)}")

            c.close_workspace(ws)
            ws = None
    finally:
        if ws is not None:
            try:
                with termmesh(SOCKET_PATH) as c:
                    c.close_workspace(ws)
            except termmeshError:
                pass
        defaults_restore(old_setting)
    problems = [p for p in problems if p]
    if problems:
        fail(" | ".join(problems))
    print("PASS: a daemon shell gets the OSC 7501 answer first and its status reaches the app")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
