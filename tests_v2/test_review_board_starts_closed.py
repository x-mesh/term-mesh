#!/usr/bin/env python3
"""A new window shows no Review Board, even with an old open state saved.

Until #1379 the app saved whether the board was closed in
`reviewBoard.isClosed` and opened it in every new window when that key said
false. Now every window starts with the board closed and nothing is saved, so
a user who left `false` there must still get a closed board.

The test writes `reviewBoard.isClosed = false`, opens a window, and checks with
`debug.reviewboard.state` that no new board panel mounted. It then checks the
readout itself: the first `debug.reviewboard.tab` call must open the board in
every window, and the second must select the requested tab in every panel.
Last, `debug.reviewboard.close` closes the boards it opened.
"""

import os
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
CLOSED_KEY = "reviewBoard.isClosed"
ENABLED_KEY = "reviewBoard.enabled"


def fail(msg: str) -> None:
    raise termmeshError(msg)


def defaults_read(key: str):
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, key], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def defaults_restore(key: str, old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, key], capture_output=True)
    else:
        value = "true" if old in ("1", "true", "YES") else "false"
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, key, "-bool", value], check=True)


def board(c) -> dict:
    state = c._call("debug.reviewboard.state") or {}
    return {"panels": int(state.get("panels", -1)), "tabs": list(state.get("tabs") or [])}


def wait_for(pred, timeout_s: float, what: str, read):
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        last = read()
        if pred(last):
            return last
        time.sleep(0.1)
    fail(f"timed out waiting for {what}; last={last}")


def check(c, before: dict) -> None:
    # Give the new window time to mount a board it should not have.
    time.sleep(2)
    after = board(c)
    if after["panels"] != before["panels"]:
        fail(f"a new window opened the Review Board: before={before} after={after}")

    windows = len(c.list_windows())
    c._call("debug.reviewboard.tab", {"tab": "background"})
    wait_for(lambda s: s["panels"] >= windows, 10,
             f"the board to open in all {windows} windows", lambda: board(c))
    c._call("debug.reviewboard.tab", {"tab": "background"})
    wait_for(lambda s: s["tabs"] and all(t == "background" for t in s["tabs"]), 10,
             "every panel to show the Background tab", lambda: board(c))
    c._call("debug.reviewboard.tab", {"tab": "review"})
    wait_for(lambda s: s["tabs"] and all(t == "review" for t in s["tabs"]), 10,
             "every panel to show the Review tab", lambda: board(c))


def main() -> int:
    old_closed = defaults_read(CLOSED_KEY)
    old_enabled = defaults_read(ENABLED_KEY)
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, CLOSED_KEY, "-bool", "false"], check=True)
        with termmesh(SOCKET_PATH) as c:
            before = board(c)
            if before["panels"] < 0:
                fail(f"debug.reviewboard.state returned no panel count: {before}")
            created = c.new_window()
            try:
                check(c, before)
            finally:
                c.close_window(created)
                # check() opened the board in every window. Later tests in this
                # app run expect the closed board a window starts with.
                if before["panels"] == 0:
                    c._call("debug.reviewboard.close")
                    wait_for(lambda s: s["panels"] == 0, 10,
                             "the board to close in every window", lambda: board(c))
    finally:
        defaults_restore(CLOSED_KEY, old_closed)
        defaults_restore(ENABLED_KEY, old_enabled)
    print("PASS: a new window starts with the Review Board closed despite a saved open state")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
