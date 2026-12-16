#!/usr/bin/env python3
"""Regression: surface.send_key on a surface that has not started yet.

The socket queues the key until the surface starts. It used to queue it as a
paste, and Ghostty replaces control bytes in a paste with spaces, so an early
ctrl+d reached the shell as " " and every later ctrl+d was taken as
delete-char instead of EOF. The pane never closed.

Each trial splits, sends ctrl+d at once, and checks that the pane closes. Only
some trials hit the queued path, so the test keeps going until it has seen
QUEUED_TARGET of them.
"""

import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
MAX_TRIALS = 80
QUEUED_TARGET = 3
CLOSE_TIMEOUT_S = 4.0


def surface_ids(c, ws):
    return {s[1] for s in c.list_surfaces(ws)}


def main() -> int:
    queued_seen = 0
    with termmesh(SOCKET_PATH) as c:
        ws = c.new_workspace()
        c.select_workspace(ws)
        first = c.list_surfaces(ws)[0][1]
        c.wait_for_terminal_text(first, timeout_s=15)
        time.sleep(1.0)
        try:
            for trial in range(MAX_TRIALS):
                sid = c.new_split("right")
                res = c._call_surface("surface.send_key", {"surface_id": sid, "key": "ctrl-d"}) or {}
                queued = bool(res.get("queued"))
                deadline = time.time() + CLOSE_TIMEOUT_S
                while time.time() < deadline and sid in surface_ids(c, ws):
                    time.sleep(0.05)
                if sid in surface_ids(c, ws):
                    screen = c.read_terminal_text(sid)
                    tail = [l for l in screen.splitlines() if l.strip()][-2:]
                    raise termmeshError(
                        f"pane did not close after an early ctrl+d "
                        f"(trial={trial}, queued={queued}, screen_tail={tail!r})"
                    )
                if queued:
                    queued_seen += 1
                    if queued_seen >= QUEUED_TARGET:
                        break
        finally:
            c.close_workspace(ws)
    if queued_seen < QUEUED_TARGET:
        raise termmeshError(
            f"only {queued_seen} of {MAX_TRIALS} trials hit the queued path; need {QUEUED_TARGET}"
        )
    print(f"PASS: early ctrl+d closes the pane (queued trials={queued_seen})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
