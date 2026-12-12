#!/usr/bin/env python3
"""A new daemon-owned pane that waits with manual IO falls back with its keys.

With `terminal.daemonOwnedPanes.enabled` and the daemon listening, Cmd+T
gives a pane whose Ghostty surface runs in manual IO mode: no relay helper,
no PTY. The control checks that pane: it is daemon-owned, its session uses
`manualSurface` (`debug.daemon_fallback_banner` reports `pty_delivery`), and
its shell answers what is typed into it.

Then the test stops the E2E daemon with SIGSTOP. Its peer socket still
accepts connections, so the app still picks manual IO for the next pane, but
nothing answers. That is the one case where such a pane falls back: it has
no PTY to turn into the app's shell, so a new pane replaces it in the same
tab. The test types a command into the waiting pane at once. Within BOUND_S
the waiting pane must be gone, a new pane in the workspace must show the
banner with reason `no_answer`, and the typed command must have run there,
in the app's own shell. `finally` resumes the daemon.

With TERMMESH_PEER_RELAY_MANUAL_IO=0 a new pane always waits with the
helper's script, which falls back in place; that path is
test_daemon_fallback_new_terminal.py, so this test skips.
"""

import os
import re
import signal
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError, daemon_call

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"

# The app waits 3 s for an answer, then runs the shell itself. The rest is
# the shell starting and running what was typed.
BOUND_S = 10.0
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


def banner(c, sid: str, action: str = "state") -> dict:
    return c._call("debug.daemon_fallback_banner", {"surface_id": sid, "action": action}) or {}


def surfaces(c, ws: str) -> set:
    return {s for _i, s, _f in c.list_surfaces(ws)}


def new_tab(c, ws: str) -> str:
    before = surfaces(c, ws)
    c.activate_app()
    c.simulate_shortcut("cmd+t")
    new = wait_for(lambda: [s for s in surfaces(c, ws) if s not in before], 15, "a new pane")
    return new[0]


def text_of(c, sid: str) -> str:
    try:
        return c.read_terminal_text(sid)
    except termmeshError:
        return ""


def ask_id(c, sid: str, pattern, timeout_s: float):
    c.send_surface(sid, "echo SID=$TERMMESH_SURFACE_ID ANSWER=$((40+2))\n")
    def answered():
        text = text_of(c, sid)
        if "ANSWER=42" not in text:
            return None
        return pattern.search(text)
    return wait_for(answered, timeout_s, "the shell to answer").group(1)


def resume(pid) -> None:
    if pid is None:
        return
    try:
        os.kill(pid, signal.SIGCONT)
    except ProcessLookupError:
        return
    deadline = time.time() + 15
    while time.time() < deadline:
        try:
            daemon_call("daemon.status", {}, timeout=2, daemon_socket=DAEMON_SOCKET)
            return
        except Exception:
            time.sleep(0.2)
    print("WARN: the daemon did not answer within 15s of SIGCONT")


def main() -> int:
    if os.environ.get("TERMMESH_PEER_RELAY_MANUAL_IO") == "0":
        print("SKIP: covers manual IO panes; the helper's in-place fallback is test_daemon_fallback_new_terminal.py")
        return 0
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    daemon_pid = int(daemon_call("daemon.status", {}, timeout=5, daemon_socket=DAEMON_SOCKET)["pid"])
    old_setting = defaults_read()
    stopped = None
    opened = []
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
        with termmesh(SOCKET_PATH) as c:
            c.new_workspace()
            time.sleep(0.5)
            ws = c.current_workspace()
            try:
                # Control: a manual IO pane the daemon took, input and output
                # both through the app.
                sid = new_tab(c, ws)
                opened.append(sid)
                wait_for(lambda: banner(c, sid).get("daemon_owned"), 15, "a daemon-owned pane")
                delivery = wait_for(lambda: banner(c, sid).get("pty_delivery"), 15, "the pane's session")
                if delivery != "manualSurface":
                    fail(f"the daemon-owned pane uses {delivery!r}, expected manualSurface")
                daemon_id = ask_id(c, sid, DAEMON_ID, 15)
                print(f"control: manual IO daemon-owned pane, daemon surface id {daemon_id}")

                os.kill(daemon_pid, signal.SIGSTOP)
                stopped = daemon_pid
                started = time.time()
                before = surfaces(c, ws)
                waiting = new_tab(c, ws)
                c.simulate_type("echo TYPED=$((6*7))\n")

                def replaced():
                    now = surfaces(c, ws)
                    if waiting in now:
                        return None
                    fresh = [s for s in now if s not in before]
                    if len(fresh) != 1:
                        return None
                    return fresh[0] if banner(c, fresh[0]).get("showing") else None
                try:
                    app_sid = wait_for(replaced, BOUND_S, "a new pane in place of the waiting one")
                except termmeshError:
                    print(f"DIAG surfaces: {sorted(surfaces(c, ws))!r} waiting={waiting}")
                    raise
                opened.append(app_sid)
                state = banner(c, app_sid)
                if state.get("reason_code") != "no_answer":
                    fail(f"wrong reason: {state}")
                if state.get("daemon_owned"):
                    fail("the pane running the app's shell still claims a daemon shell")
                wait_for(lambda: "TYPED=42" in text_of(c, app_sid), BOUND_S,
                         "the command typed while the pane waited to run in the app's shell")
                elapsed = time.time() - started
                app_id = ask_id(c, app_sid, APP_ID, BOUND_S)
                if app_id.lower() != app_sid.lower():
                    fail(f"the app shell reports surface {app_id}, the pane is {app_sid}")
                print(f"fallback: waiting pane replaced, typed command ran after {elapsed:.1f}s, banner {state.get('text')!r}")
                shot = c.screenshot("daemon-manual-fallback")
                print(f"SCREENSHOT {shot.get('path') or shot}")
            finally:
                resume(stopped)
                stopped = None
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
        resume(stopped)
        defaults_restore(old_setting)
    print("PASS: a manual IO pane the daemon does not answer is replaced by the app's shell, which runs what was typed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
