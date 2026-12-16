#!/usr/bin/env python3
"""A daemon-owned pane's shell may use the app socket in termMeshOnly mode.

In termMeshOnly mode the app socket admits only processes descended from the
app or from the daemon it trusts. Every daemon pane's shell is a child of
term-meshd, so it passes only while the trusted daemon pid is the daemon the
app is connected to. That pid used to be set only when the app spawned the
daemon or adopted an orphan; an app that found a running daemon (this runner
starts one before the app) left it unset, and Claude's Stop hook in every
daemon pane was refused.

The test runs the CLI from a daemon pane while the socket is in termMeshOnly
mode, and checks that the app answered it. It also checks from this test
process, which is not a descendant, that the mode really changed.
"""

import os
import re
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
CLI = os.environ.get("TERMMESH_CLI_BIN") or os.environ.get("TERMMESH_CLI")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
MODE_KEY = "socketControlMode"
DAEMON_ID = re.compile(r"\bSID=([0-9a-f]{32})\b")
RESULT_PATH = f"/tmp/term-mesh-e2e-pane-socket-{os.getpid()}.txt"
GO_PATH = f"/tmp/term-mesh-e2e-pane-socket-{os.getpid()}.go"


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


def defaults_read(key: str):
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, key], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def defaults_restore(key: str, old, kind: str) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, key], capture_output=True)
    elif kind == "bool":
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, key, "-bool", "true" if old == "1" else "false"])
    else:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, key, "-string", old])


def set_mode(mode: str) -> None:
    subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, MODE_KEY, "-string", mode], check=True)


def cli_ping() -> subprocess.CompletedProcess:
    return subprocess.run([CLI, "--socket", SOCKET_PATH, "ping"], capture_output=True, text=True, timeout=10)


def main() -> int:
    if not CLI or not os.path.exists(CLI):
        fail(f"term-mesh CLI not found (TERMMESH_CLI_BIN={CLI!r})")
    old_enabled = defaults_read(ENABLED_KEY)
    old_mode = defaults_read(MODE_KEY)
    ws = None
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
        with termmesh(SOCKET_PATH) as c:
            ws = c.new_workspace()
            first = c.list_surfaces(ws)[0][1]
            c.wait_for_terminal_text(first, timeout_s=15)
            res = c._call("surface.split", {"surface_id": first, "direction": "right", "focus": True}) or {}
            sid = res.get("surface_id")
            if not sid:
                fail(f"surface.split returned no surface: {res}")
            c.send_surface(sid, "echo SID=$TERMMESH_SURFACE_ID\n")
            wait_for(lambda: DAEMON_ID.search(c.read_terminal_text(sid)), 20, "a daemon-owned shell")
            # The pane asks the app only once this test has seen the socket
            # refuse an outsider, so its answer comes from termMeshOnly mode.
            c.send_surface(
                sid,
                f"while [ ! -e {GO_PATH} ]; do sleep 0.2; done; "
                f"'{CLI}' --socket '{SOCKET_PATH}' ping > {RESULT_PATH} 2>&1; echo RC=$? >> {RESULT_PATH}\n",
            )

        set_mode("termMeshOnly")
        # This process is not a descendant of the app or the daemon.
        refused = wait_for(lambda: cli_ping().stdout.strip() != "PONG", 5, "the socket to leave allowAll")
        print(f"outsider refused in termMeshOnly: {bool(refused)}")
        Path(GO_PATH).touch()
        result = wait_for(
            lambda: Path(RESULT_PATH).exists() and "RC=" in Path(RESULT_PATH).read_text() and Path(RESULT_PATH).read_text(),
            20,
            "the daemon pane's CLI call to finish",
        )
        set_mode("full")
        wait_for(lambda: cli_ping().stdout.strip() == "PONG", 10, "the socket to accept this process again")
        print(f"daemon pane's call in termMeshOnly: {result.strip()!r}")
        if "PONG" not in result or "RC=0" not in result:
            fail(f"the app refused a daemon pane's shell in termMeshOnly mode: {result.strip()!r}")

        with termmesh(SOCKET_PATH) as c:
            c.close_workspace(ws)
            ws = None
    finally:
        set_mode("full")
        if ws is not None:
            try:
                wait_for(lambda: cli_ping().stdout.strip() == "PONG", 10, "the socket to accept this process again")
                with termmesh(SOCKET_PATH) as c:
                    c.close_workspace(ws)
            except termmeshError:
                pass
        defaults_restore(ENABLED_KEY, old_enabled, "bool")
        defaults_restore(MODE_KEY, old_mode, "string")
        for path in (RESULT_PATH, GO_PATH):
            try:
                os.unlink(path)
            except OSError:
                pass

    print("PASS: a daemon-owned pane's shell reaches the app socket in termMeshOnly mode")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
