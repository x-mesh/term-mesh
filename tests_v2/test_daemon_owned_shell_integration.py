#!/usr/bin/env python3
"""A shell the daemon runs gets this app's CLIs first and the shell integration.

Before, a daemon-owned pane's shell started without the variables the app
gives its own shells: the login files left another install's `tm-agent` and
`term-mesh` first on PATH, and neither term-mesh's nor Ghostty's shell
integration loaded. An older `term-mesh` from PATH then failed with "Invalid
surface handle" on the daemon's surface id.

With terminal.daemonOwnedPanes.enabled on, the test opens a daemon-owned pane
and asks its shell where `tm-agent` and `term-mesh` resolve: both must be in
$TERMMESH_APP_BIN, the integration must be loaded, and `term-mesh identify`
must succeed. It then changes the shell's directory and splits that pane: the
new pane's shell must start there. After a relaunch the same shell (same
daemon surface id) must answer the same way.
"""

import os
import re
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
DAEMON_ID = re.compile(r"^[0-9a-f]{32}$")
TARGET_DIR = "/private/tmp"


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wait_for(pred, timeout_s: float, what: str, step_s: float = 0.3):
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


def ask(c, ws: str, sid: str, command: str, timeout_s: float = 30) -> dict:
    """Run `command` in the shell, which prints KEY=value lines, and return
    them once its end marker shows."""
    token = uuid.uuid4().hex[:8]
    target = {"workspace_id": ws, "surface_id": sid}
    # The marker shows only once expanded, so the echoed command never ends
    # the wait; the last value of each key is the output, after the command.
    c._call_surface("surface.send_text", dict(target, text=f"{command}; echo END{token}=$((40+2))\n"))
    end = re.compile(rf"^END{token}=42$", re.MULTILINE)

    def answered():
        text = c.read_terminal_text(sid)
        match = end.search(text)
        if not match:
            return None
        return dict(re.findall(r"^(\w+)=(.*)$", text[:match.start()], re.MULTILINE)) or None
    return wait_for(answered, timeout_s, f"the shell in {sid} to answer")


def check_shell(c, ws: str, sid: str, label: str) -> str:
    answer = ask(c, ws, sid, (
        'echo SID=$TERMMESH_SURFACE_ID; echo BIN=$TERMMESH_APP_BIN; '
        'echo AGENT=$(command -v tm-agent); echo CLI=$(command -v term-mesh); '
        'echo HOOK=$(type _termmesh_send >/dev/null 2>&1 && echo loaded); '
        'term-mesh identify >/dev/null 2>&1; echo IDENTIFY=$?'
    ))
    print(f"{label}: {answer}")
    if not DAEMON_ID.match(answer.get("SID", "")):
        fail(f"{label}: the shell does not run in the daemon: {answer}")
    bin_dir = answer.get("BIN", "")
    if not bin_dir:
        fail(f"{label}: TERMMESH_APP_BIN is not set: {answer}")
    for key in ("AGENT", "CLI"):
        if os.path.dirname(answer.get(key, "")) != bin_dir:
            fail(f"{label}: {key} resolves to {answer.get(key)!r}, not this app's {bin_dir}")
    if answer.get("HOOK") != "loaded":
        fail(f"{label}: term-mesh's shell integration is not loaded: {answer}")
    if answer.get("IDENTIFY") != "0":
        fail(f"{label}: term-mesh identify failed in the daemon shell: {answer}")
    return answer["SID"]


def check_split_starts_in_directory(c, ws: str, sid: str) -> None:
    ask(c, ws, sid, f"cd {TARGET_DIR}")
    before = {s for _i, s, _f in c.list_surfaces(ws)}
    c._call("surface.split", {"surface_id": sid, "direction": "right", "focus": False})
    new = wait_for(lambda: [s for _i, s, _f in c.list_surfaces(ws) if s not in before], 15, "the split pane")[0]
    wait_for(lambda: pane_state(c, new).get("daemon_owned"), 30, "the split pane to be daemon-owned")
    answer = ask(c, ws, new, "echo DIR=$(pwd -P)", timeout_s=45)
    c._call("surface.close", {"surface_id": new, "force": True})
    if answer.get("DIR") != TARGET_DIR:
        fail(f"the split pane started in {answer.get('DIR')!r}, not {TARGET_DIR}")


def daemon_pane(c, ws: str, key: str) -> str:
    def found():
        for _i, sid, _f in c.list_surfaces(ws):
            state = pane_state(c, sid)
            if state.get("daemon_owned") and state.get("pty_delivery"):
                answer = ask(c, ws, sid, "echo SID=$TERMMESH_SURFACE_ID")
                if answer.get("SID") == key:
                    return sid
        return None
    return wait_for(found, 60, f"the pane of daemon shell {key}", step_s=1)


def main() -> int:
    old_setting = defaults_read()
    ws = None
    try:
        set_enabled(True)
        with termmesh(SOCKET_PATH) as c:
            ws = c.new_workspace()
            first = c.list_surfaces(ws)[0][1]
            c.wait_for_terminal_text(first, timeout_s=15)
            before = {s for _i, s, _f in c.list_surfaces(ws)}
            c._call("surface.create", {"surface_id": first, "type": "terminal", "focus": True})
            sid = wait_for(lambda: [s for _i, s, _f in c.list_surfaces(ws) if s not in before], 15, "the new pane")[0]
            wait_for(lambda: pane_state(c, sid).get("pty_delivery"), 30, "the pane to attach to its daemon shell")

            key = check_shell(c, ws, sid, "before relaunch")
            check_split_starts_in_directory(c, ws, sid)

            c.relaunch()
            c.select_workspace(ws)
            again = daemon_pane(c, ws, key)
            if check_shell(c, ws, again, "after relaunch") != key:
                fail("the relaunch did not reattach the same shell")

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
    print("PASS: a daemon shell finds this app's CLIs, loads the shell integration and keeps both across a relaunch")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
