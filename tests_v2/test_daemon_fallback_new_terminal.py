#!/usr/bin/env python3
"""A new terminal runs in the app when the background service cannot take it.

With `terminal.daemonOwnedPanes.enabled`, Cmd+T asks the E2E daemon for a
shell. The test first checks that it does (the control): the pane is
daemon-owned, shows no banner, and its shell sees the daemon's 32-hex
surface id.

Then it makes the daemon unreachable the way a stopped daemon is: a connect
to its peer socket path fails. A plain file is renamed over that path. The
daemon rebinds a path that disappears, but it does not unlink a path that is
not a socket (`rebind_missing_listener`), so the file keeps new connections
out while the daemon itself keeps running and the app's watchdog leaves it
alone. `finally` removes the file and waits for the daemon to rebind. Cmd+T must now give, within
BOUND_S, a pane that is not daemon-owned, whose shell answers and sees the
app's own UUID surface id, and that shows the banner with reason
`not_running`. Dismiss removes the banner.
"""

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

# The app gives a daemon it still wants 3 s to start listening, then runs the
# shell itself. The rest is the shell starting and answering.
BOUND_S = 8.0
DAEMON_ID = re.compile(r"\bSID=([0-9a-f]{32})\b")
ENDS_WITH_APP = {"Ends when the app quits", "앱 종료 시 함께 종료"}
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


def defaults_read():
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY],
                       capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def defaults_restore(old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    else:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool",
                        "true" if old == "1" else "false"], capture_output=True)


def is_socket(path: str) -> bool:
    try:
        return stat.S_ISSOCK(os.lstat(path).st_mode)
    except FileNotFoundError:
        return False


def unblock(peer: str) -> None:
    """Remove the plain file, if it is there, and wait for the daemon to put
    its socket back, so the next test finds the daemon reachable."""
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
                return
            except OSError:
                pass
            finally:
                probe.close()
        time.sleep(0.2)
    print(f"WARN: the daemon did not rebind {peer} within 15s")


def banner(c, sid: str, action: str = "state") -> dict:
    return c._call("debug.daemon_fallback_banner", {"surface_id": sid, "action": action}) or {}


def new_tab(c, ws: str) -> str:
    before = {s for _i, s, _f in c.list_surfaces(ws)}
    c.activate_app()
    c.simulate_shortcut("cmd+t")
    new = wait_for(
        lambda: [s for _i, s, _f in c.list_surfaces(ws) if s not in before],
        15, "a new pane",
    )
    return new[0]


def ask_id(c, sid: str, pattern, timeout_s: float):
    c.send_surface(sid, "echo SID=$TERMMESH_SURFACE_ID ANSWER=$((40+2))\n")
    def answered():
        text = c.read_terminal_text(sid)
        if "ANSWER=42" not in text:
            return None
        return pattern.search(text)
    return wait_for(answered, timeout_s, "the shell to answer").group(1)


def main() -> int:
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    base = DAEMON_SOCKET[:-len(".sock")] if DAEMON_SOCKET.endswith(".sock") else DAEMON_SOCKET
    peer = base + "-peer.sock"
    blocker = peer + ".blocker-by-test"
    if not os.path.exists(peer):
        fail(f"E2E daemon peer socket missing: {peer!r}")
    old_setting = defaults_read()
    opened = []
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
        with termmesh(SOCKET_PATH) as c:
            c.new_workspace()
            time.sleep(0.5)
            ws = c.current_workspace()
            try:
                # Control: with the daemon reachable the pane is its shell.
                sid = new_tab(c, ws)
                opened.append(sid)
                wait_for(lambda: banner(c, sid).get("daemon_owned"), 15, "a daemon-owned pane")
                daemon_id = ask_id(c, sid, DAEMON_ID, 15)
                state = banner(c, sid)
                if state.get("showing"):
                    fail(f"a pane the daemon took shows the fallback banner: {state}")
                print(f"control: daemon-owned pane, daemon surface id {daemon_id}")

                with open(blocker, "w") as f:
                    f.write("not a socket\n")
                os.rename(blocker, peer)
                started = time.time()
                sid = new_tab(c, ws)
                opened.append(sid)
                try:
                    state = wait_for(lambda: (s := banner(c, sid)).get("showing") and s, BOUND_S,
                                     "the fallback banner")
                except termmeshError:
                    print(f"DIAG peer is a socket: {is_socket(peer)}")
                    print(f"DIAG banner: {banner(c, sid)!r}")
                    try:
                        print("DIAG screen: " + repr(c.read_terminal_text(sid)[-600:]))
                    except termmeshError as exc:
                        print(f"DIAG screen unreadable: {exc}")
                    raise
                app_id = ask_id(c, sid, APP_ID, BOUND_S)
                elapsed = time.time() - started
                if elapsed > BOUND_S:
                    fail(f"the new pane took {elapsed:.1f}s to give a shell (bound {BOUND_S}s)")
                if state.get("reason_code") != "not_running":
                    fail(f"wrong reason: {state}")
                if not state.get("text") or "background service" not in state["text"]:
                    fail(f"banner text does not name the background service: {state}")
                if banner(c, sid).get("daemon_owned"):
                    fail("a pane running the app's shell still claims a daemon shell")
                # It was to be a daemon shell and is not one now: its tab has
                # to say that it ends with the app.
                wait_for(lambda: banner(c, sid).get("tab_badge") in ENDS_WITH_APP, 5,
                         "the fallen-back tab to say it ends with the app")
                print(f"fallback: app shell {app_id} answered after {elapsed:.1f}s, banner {state['text']!r}")
                shot = c.screenshot("daemon-fallback-banner")
                print(f"SCREENSHOT {shot.get('path') or shot}")

                # The app's shell reports its directory like any pane of the
                # app, which is where a split from it starts.
                c.send_surface(sid, "cd /private/tmp && echo CWD_SET\n")
                def reported():
                    res = c._call("workspace.sidebar_state", {"workspace_id": ws}) or {}
                    if res.get("focused_panel", "").lower() != sid.lower():
                        return None
                    return res.get("focused_cwd") in ("/private/tmp", "/tmp") and res
                wait_for(reported, 10, "the app to learn the shell's directory")

                pressed = banner(c, sid, "dismiss")
                if not pressed.get("pressed"):
                    fail(f"Dismiss was not clicked: {pressed}")
                wait_for(lambda: not banner(c, sid).get("showing"), 5, "the banner to go")
            finally:
                unblock(peer)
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
        unblock(peer)
        defaults_restore(old_setting)
    print("PASS: a new terminal runs in the app, with the reason shown, when the background service cannot take it")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
