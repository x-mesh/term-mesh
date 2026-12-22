#!/usr/bin/env python3
"""A terminal opened in a workspace whose team switch is on is daemon-owned.

terminal.daemonOwnedPanes.enabled makes new terminals run in the daemon, so
they outlive the app. Turning a workspace's team switch on registers a `ws-…`
team for it, and every team workspace was left out: from then on Cmd+D and
Cmd+T there opened shells of the app's own, with nothing in the tab to say so,
and they stayed app shells after the switch went off.

With the setting on, a workspace gets a daemon-owned pane (the control), its
team switch is turned on, and a terminal opened afterwards must be daemon-owned
as well.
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


def open_terminal(c, ws: str, next_to: str, what: str) -> str:
    before = surfaces(c, ws)
    c._call("surface.create", {"surface_id": next_to, "type": "terminal", "focus": False})
    made = wait_for(lambda: (surfaces(c, ws) - before) or None, 15, what)
    if len(made) != 1:
        fail(f"{what} made {len(made)} panes")
    return next(iter(made))


def require_daemon_owned(c, surface: str, what: str) -> None:
    def owned():
        state = c._call("debug.daemon_fallback_banner", {"surface_id": surface}) or {}
        return state if state.get("daemon_owned") else None

    wait_for(owned, 20, f"{what} to be daemon-owned")
    print(f"OK: {what} is daemon-owned")


def main() -> int:
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    old = r.stdout.strip() if r.returncode == 0 else None
    ws = None
    switched = False
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
        with termmesh(SOCKET_PATH) as c:
            ws = c.new_workspace()
            leader = wait_for(lambda: sorted(surfaces(c, ws)) or None, 15, "the first pane")[0]
            c.wait_for_terminal_text(leader, timeout_s=15)
            member = open_terminal(c, ws, leader, "a terminal before the switch")
            require_daemon_owned(c, member, "a terminal opened before the switch")

            on = c._call("debug.workspace_team_switch", {
                "workspace_id": ws, "action": "on", "leader_panel_id": leader,
                "members": [{"panel_id": member, "name": "local-1"}],
            }) or {}
            if on.get("state") != "on":
                fail(f"the team switch did not turn on: {on!r}")
            switched = True

            later = open_terminal(c, ws, leader, "a terminal while the switch is on")
            require_daemon_owned(c, later, "a terminal opened while the switch is on")
    finally:
        try:
            with termmesh(SOCKET_PATH) as c:
                if switched:
                    try:
                        c._call("debug.workspace_team_switch", {"workspace_id": ws, "action": "off", "force": True})
                    except termmeshError:
                        pass
                if ws is not None:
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
    print("PASS: terminals opened in a team-switch workspace are daemon-owned")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
