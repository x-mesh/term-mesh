#!/usr/bin/env python3
"""The pane a workspace opens when its last tab leaves follows terminal.daemonOwnedPanes.enabled.

A workspace never stays empty: when its last tab is closed with the tab bar's
close button, or moved to another workspace, it opens a terminal in its place
(Workspace.createReplacementTerminalPanel). That terminal was a shell of the
app's own whatever the setting said, so it ended with the app.

With the setting on, the only tab of one workspace is moved to another. The
pane the first workspace opens to replace it must be daemon-owned. With the
setting off it must be a shell of the app's own that answers.
"""
from __future__ import annotations

import os
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wait_for(pred, timeout_s: float, what: str):
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        try:
            last = pred()
            if last:
                return last
        except termmeshError as exc:
            last = exc
        time.sleep(0.2)
    fail(f"timed out after {timeout_s}s waiting for {what} (last={last!r})")


def surfaces(c, ws: str) -> set:
    return {s for _i, s, _f in c.list_surfaces(ws)}


def daemon_owned(c, surface: str) -> bool:
    return bool((c._call("debug.daemon_fallback_banner", {"surface_id": surface}) or {}).get("daemon_owned"))


def replacement_after_move(c, made: list) -> str:
    source = c.new_workspace()
    made.append(source)
    only = wait_for(lambda: sorted(surfaces(c, source)) or None, 15, "the source workspace's pane")[0]
    c.wait_for_terminal_text(only, timeout_s=15)
    target = c.new_workspace()
    made.append(target)
    wait_for(lambda: surfaces(c, target) or None, 15, "the target workspace's pane")

    c.move_surface(only, workspace=target, focus=False)
    wait_for(lambda: only in surfaces(c, target), 15, "the tab to arrive in the target workspace")
    replaced = wait_for(lambda: (surfaces(c, source) - {only}) or None, 15, "a pane to replace the moved tab")
    if len(replaced) != 1:
        fail(f"the source workspace shows {len(replaced)} panes after its only tab left")
    return next(iter(replaced))


def main() -> int:
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    old = r.stdout.strip() if r.returncode == 0 else None
    made = []
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
        with termmesh(SOCKET_PATH) as c:
            pane = replacement_after_move(c, made)
            wait_for(lambda: daemon_owned(c, pane), 20, "the replacement pane to be daemon-owned")

            subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "false"], check=True)
            pane = replacement_after_move(c, made)
            c.wait_for_terminal_text(pane, timeout_s=15)
            time.sleep(3)
            if daemon_owned(c, pane):
                fail("with the setting off the replacement pane is daemon-owned")
    finally:
        try:
            with termmesh(SOCKET_PATH) as c:
                for ws in made:
                    try:
                        c.close_workspace(ws)
                    except termmeshError:
                        pass
        except termmeshError:
            pass
        if old is None:
            subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
        else:
            subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool",
                            "true" if old == "1" else "false"], check=True)
    print("PASS: the pane that replaces a workspace's last tab follows the setting")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
