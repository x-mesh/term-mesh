#!/usr/bin/env python3
"""Turning terminal.daemonOwnedPanes.enabled on reaches the terminals already open.

Before, a restore rebuilt every terminal whose shell ran in the app as a shell
of the app's own again, so with the setting on only panes opened afterwards
outlived a quit: the user turned it on, restarted, and every tab they had still
ended with the app.

The test opens, with the setting off, a workspace with two panes: the first
holds two terminals and a browser, the second one terminal. It turns the
setting on and relaunches. Each restored terminal must then be daemon-owned
with no fallback banner, and its shell must see the daemon's 32-hex surface
id. The browser must not have become a shell: the restored workspace holds
exactly the three terminals. A second relaunch must reattach the same three
shells, not start new ones, each in a pane that uses manual IO (or the relay
helper when TERMMESH_PEER_RELAY_MANUAL_IO=0): a reattach never becomes an app
shell, so it waits with manual IO even before the daemon is up.
"""

import base64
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
TERMINAL_COUNT = 3
EXPECTED_DELIVERY = "relaySocket" if os.environ.get("TERMMESH_PEER_RELAY_MANUAL_IO") == "0" else "manualSurface"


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


def pane_state(c, sid: str) -> dict:
    return c._call("debug.daemon_fallback_banner", {"surface_id": sid}) or {}


def terminals(c, ws: str) -> list:
    """The workspace's terminal surfaces; a browser has no terminal pane state."""
    found = []
    for _index, sid, _focused in c.list_surfaces(ws):
        try:
            pane_state(c, sid)
        except termmeshError:
            continue
        found.append(sid)
    return found


def all_daemon_owned(c, ws: str):
    sids = terminals(c, ws)
    if len(sids) != TERMINAL_COUNT:
        return None
    states = {sid: pane_state(c, sid) for sid in sids}
    if any(s.get("showing") for s in states.values()):
        fail(f"a restored terminal fell back to an app shell: {states}")
    return sids if all(s.get("daemon_owned") for s in states.values()) else None


def daemon_shell_ids(c, ws: str, timeout_s: float) -> list:
    """The daemon surface id each terminal's shell reports, once every
    terminal answers with one.

    A restoring pane is marked daemon-owned before its shell is attached, and
    attaching replaces the placeholder pane with one under a new id, so the
    terminals are listed again on every attempt. Calls name the workspace:
    right after a relaunch, one without it can resolve to no workspace.
    """
    asked = set()

    def answered():
        sids = all_daemon_owned(c, ws)
        if not sids:
            return None
        ids = []
        for sid in sids:
            target = {"workspace_id": ws, "surface_id": sid}
            if sid not in asked:
                c._call_surface("surface.send_text", dict(target, text="echo SID=$TERMMESH_SURFACE_ID ANSWER=$((40+2))\n"))
                asked.add(sid)
            res = c._call_surface("surface.read_text", dict(target)) or {}
            text = str(res.get("text") or "") or base64.b64decode(res.get("base64") or "").decode("utf-8", "replace")
            match = DAEMON_ID.search(text) if "ANSWER=42" in text else None
            if not match:
                return None
            ids.append(match.group(1))
        return sorted(ids)
    return wait_for(answered, timeout_s, "every restored terminal to answer from a daemon shell", step_s=0.5)


def main() -> int:
    old_setting = defaults_read()
    ws = None
    try:
        set_enabled(False)
        with termmesh(SOCKET_PATH) as c:
            ws = c.new_workspace()
            first = c.list_surfaces(ws)[0][1]
            c.wait_for_terminal_text(first, timeout_s=15)
            c._call("surface.split", {"surface_id": first, "direction": "right", "focus": False})
            c._call("surface.create", {"surface_id": first, "type": "browser", "url": "about:blank", "focus": False})
            c._call("surface.create", {"surface_id": first, "type": "terminal", "focus": False})
            before = terminals(c, ws)
            if len(before) != TERMINAL_COUNT:
                fail(f"expected {TERMINAL_COUNT} terminals before the relaunch, found {before}")
            owned = [sid for sid in before if pane_state(c, sid).get("daemon_owned")]
            if owned:
                fail(f"terminals opened with the setting off are daemon-owned: {owned}")

            set_enabled(True)
            c.relaunch()
            c.select_workspace(ws)

            ids = daemon_shell_ids(c, ws, 60)
            if len(set(ids)) != TERMINAL_COUNT:
                fail(f"restored terminals share shells: {ids}")

            c.relaunch()
            c.select_workspace(ws)
            again = daemon_shell_ids(c, ws, 60)
            if again != ids:
                fail(f"a second relaunch started new shells instead of reattaching: {ids} -> {again}")
            delivery = {sid: pane_state(c, sid).get("pty_delivery") for sid in terminals(c, ws)}
            if set(delivery.values()) != {EXPECTED_DELIVERY}:
                fail(f"reattached terminals use {delivery}, expected {EXPECTED_DELIVERY} for all")
            print(f"reattached terminals use {EXPECTED_DELIVERY}")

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

    print(f"PASS: {TERMINAL_COUNT} app-shell terminals restore as daemon-owned shells and reattach on the next launch")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
