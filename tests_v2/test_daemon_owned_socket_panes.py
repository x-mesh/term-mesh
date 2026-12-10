#!/usr/bin/env python3
"""Panes made by socket commands follow terminal.daemonOwnedPanes.enabled.

The menu, Cmd+D and Cmd+T already asked DaemonOwnedPanes.applies; surface.split,
surface.create and pane.create went straight to the app's own shell, so a script
or CLI got an app shell with the setting on.

The v1 text commands new_split, new_pane and new_surface and the v2
tab.action new_terminal_right take the same path, so they are checked too.

With the setting on, a pane from each command must be daemon-owned: the shell
sees the daemon's 32-hex surface id and the app gains one live relay session
for it. With the setting off, each command but pane.create must give an app
shell (UUID surface id) and no new relay session. With the setting on
and the daemon's peer socket path blocked by a plain file (as in
test_daemon_fallback_new_terminal.py), surface.split must fall back to an app
shell with the not_running banner, the same as Cmd+T. Once the blocker is
gone, the daemon must listen on its peer socket again within 15s, or the test
fails.

The shell's id must match the new relay session's surface id, and each command
must move focus with the setting on exactly as it does with the setting off.
"""

import base64
import binascii
import os
import re
import socket
import stat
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
APP_ID = re.compile(r"\bSID=([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\b")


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
    subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true" if on else "false"], check=True)


def defaults_read():
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def defaults_restore(old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    else:
        set_enabled(old == "1")


def is_socket(path: str) -> bool:
    try:
        return stat.S_ISSOCK(os.lstat(path).st_mode)
    except FileNotFoundError:
        return False


def unblock(peer: str) -> bool:
    """Removes the blocker and waits for the daemon to listen on peer again.

    Returns False when nothing accepts a connection on peer within 15s. The
    caller fails the test on that: later tests on this daemon need it.
    """
    try:
        if os.path.exists(peer) and not is_socket(peer):
            os.remove(peer)
    except FileNotFoundError:
        pass
    deadline = time.time() + 15
    while time.time() < deadline:
        if is_socket(peer):
            probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                probe.connect(peer)
                return True
            except OSError:
                pass
            finally:
                probe.close()
        time.sleep(0.2)
    return False


def v1_created(c, line: str) -> str:
    """Sends one v1 text command and returns the surface id from `OK <id>`."""
    c._socket.sendall((line + "\n").encode())
    reply = c._recv_line().strip()
    parts = reply.split()
    if len(parts) < 2 or parts[0] != "OK":
        fail(f"v1 {line!r} answered {reply!r}")
    return parts[1]


def tab_right(c, ws: str) -> str:
    res = c._call("tab.action", {"workspace_id": ws, "action": "new_terminal_right"}) or {}
    sid = res.get("created_surface_id")
    if not sid:
        fail(f"tab.action new_terminal_right gave no surface: {res}")
    return sid


def live_sessions(c) -> set:
    rows = c.peer_pane_status().get("pane_sessions") or []
    return {r.get("surface_id") for r in rows if not r.get("torn_down")}


def session_hex(value: str) -> str:
    """pane_sessions reports a surface id as 16 bytes in base64."""
    try:
        raw = base64.b64decode(value or "", validate=True)
    except (binascii.Error, ValueError):
        return ""
    return raw.hex() if len(raw) == 16 else ""


def focused(c, ws: str):
    return next((s for _i, s, f in c.list_surfaces(ws) if f), None)


def banner(c, sid: str, action: str = "state") -> dict:
    return c._call("debug.daemon_fallback_banner", {"surface_id": sid, "action": action}) or {}


def ask_id(c, sid: str, pattern, timeout_s: float) -> str:
    c.send_surface(sid, "echo SID=$TERMMESH_SURFACE_ID ANSWER=$((40+2))\n")

    def answered():
        text = c.read_terminal_text(sid)
        if "ANSWER=42" not in text:
            return None
        return pattern.search(text)
    return wait_for(answered, timeout_s, f"the shell in {sid} to answer").group(1)


def main() -> int:
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    base = DAEMON_SOCKET[:-len(".sock")] if DAEMON_SOCKET.endswith(".sock") else DAEMON_SOCKET
    peer = base + "-peer.sock"
    blocker = peer + ".blocker-by-socket-panes-test"
    if not os.path.exists(peer):
        fail(f"E2E daemon peer socket missing: {peer!r}")
    old_setting = defaults_read()
    opened = []
    try:
        set_enabled(True)
        with termmesh(SOCKET_PATH) as c:
            c.new_workspace()
            time.sleep(0.5)
            ws = c.current_workspace()
            try:
                c.wait_for_terminal_text(c.list_surfaces(ws)[0][1], timeout_s=15)
                commands = [
                    ("surface.split", lambda: c.new_split("right")),
                    ("surface.create", lambda: c.new_surface(panel_type="terminal")),
                    ("pane.create", lambda: c.new_pane("down")),
                    ("v1 new_split", lambda: v1_created(c, "new_split right")),
                    ("v1 new_pane", lambda: v1_created(c, "new_pane --type=terminal --direction=down")),
                    ("v1 new_surface", lambda: v1_created(c, "new_surface --type=terminal")),
                    ("tab.action new_terminal_right", lambda: tab_right(c, ws)),
                ]
                # Each check closes its pane afterwards. Splits do not move
                # focus, so without that every split would halve the same pane.
                def close_now(sid: str) -> None:
                    try:
                        c.close_surface(sid)
                        opened.remove(sid)
                    except termmeshError:
                        pass

                moved_on = {}
                for name, make in commands:
                    before = live_sessions(c)
                    focus_before = focused(c, ws)
                    sid = make()
                    opened.append(sid)
                    wait_for(lambda: banner(c, sid).get("daemon_owned"), 15, f"{name} to give a daemon-owned pane")
                    new = wait_for(lambda: (live_sessions(c) - before) or None, 15, f"a live relay session for {name}")
                    if len(new) != 1:
                        fail(f"{name} started {len(new)} relay sessions: {new}")
                    daemon_id = ask_id(c, sid, DAEMON_ID, 15)
                    session_id = next(iter(new))
                    if session_hex(session_id) != daemon_id:
                        fail(f"{name}: the pane's shell is {daemon_id} but the new relay session is {session_id}")
                    moved_on[name] = focused(c, ws) != focus_before
                    if banner(c, sid).get("showing"):
                        fail(f"{name}: a pane the daemon took shows the fallback banner")
                    print(f"on: {name} gave a daemon-owned pane, daemon surface id {daemon_id}")
                    close_now(sid)

                set_enabled(False)
                for name, make in [cmd for cmd in commands if cmd[0] != "pane.create"]:
                    before = live_sessions(c)
                    focus_before = focused(c, ws)
                    sid = make()
                    if (focused(c, ws) != focus_before) != moved_on[name]:
                        fail(f"{name}: focus moved={moved_on[name]} with the setting on but not off")
                    opened.append(sid)
                    app_id = ask_id(c, sid, APP_ID, 15)
                    if banner(c, sid).get("daemon_owned"):
                        fail(f"setting off: {name} still gave a daemon-owned pane")
                    time.sleep(1.0)
                    if live_sessions(c) - before:
                        fail(f"setting off: {name} started a relay session: {live_sessions(c) - before}")
                    print(f"off: {name} gave an app shell {app_id}")
                    close_now(sid)
                if moved_on["surface.split"] or moved_on["pane.create"]:
                    fail(f"a socket split moved focus: {moved_on}")

                set_enabled(True)
                with open(blocker, "w") as f:
                    f.write("not a socket\n")
                os.rename(blocker, peer)
                sid = c.new_split("right")
                opened.append(sid)
                state = wait_for(lambda: (s := banner(c, sid)).get("showing") and s, 8, "the fallback banner")
                app_id = ask_id(c, sid, APP_ID, 8)
                if state.get("reason_code") != "not_running":
                    fail(f"fallback: wrong reason {state}")
                print(f"blocked: surface.split fell back to app shell {app_id} with banner {state.get('text')!r}")
            finally:
                rebound = unblock(peer)
                for s in opened:
                    try:
                        c.close_surface(s)
                    except termmeshError:
                        pass
                try:
                    c.close_workspace(ws)
                except termmeshError:
                    pass
    finally:
        if not unblock(peer):
            print(f"the daemon did not rebind {peer} within 15s")
        defaults_restore(old_setting)
    # Reached only when every check above passed; a failure there wins.
    if not rebound:
        fail(f"the daemon did not rebind its peer socket {peer} within 15s after the blocker went")
    print("PASS: socket-made panes follow the daemon-owned setting")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
