#!/usr/bin/env python3
"""A daemon pane gets a new shell once the host's daemon restarts, and a mirror settles.

On 2026-12-18 the host's term-meshd exited and the app started a new one. The
host's daemon panes then ended on "restarted — the shell ended" and stayed so
for as long as the app ran: the daemon cannot run a shell whose spec says never
to restart it again, and the app never asked for another. The host also kept
listing those panes in its workspace layout, so a viewer mirroring the
workspace tried to attach each one every second, the new daemon refused every
attach ("surface not found"), and the mirror stayed degraded.

The host now starts a new shell in such a pane, where the old one last was,
and serves the new surface in its place.

Asserted, on a workspace A | (B / D) where A and B are app panes and D's shell
lives in the daemon:
- after the daemon is killed and restarted, D leaves the host's workspace and
  one new daemon-owned surface D' takes its place, with a shell that runs a
  command;
- the live mirror reaches layout_recovery "ready" with no missing pane, and
  maps exactly A, B and D'.

Loopback: the app mirrors its own workspace through the in-app peer server.
"""
from __future__ import annotations

import base64
import os
import signal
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


def defaults_read():
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def set_enabled(on: bool) -> None:
    subprocess.run(
        ["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true" if on else "false"], check=True
    )


def defaults_restore(old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    else:
        set_enabled(old == "1")


def hex_id(panel_id: str) -> str:
    return panel_id.replace("-", "").lower()


def daemon_pids() -> set[int]:
    """Only the term-meshd processes holding this run's daemon socket.

    The socket is also held by its clients (the app among them), so the
    command name decides, never the socket alone.
    """
    out = subprocess.run(
        ["lsof", "-a", "-c", "term-meshd", "-Fp", "--", DAEMON_SOCKET],
        capture_output=True, text=True,
    ).stdout
    return {int(line[1:]) for line in out.splitlines() if line.startswith("p")}


def start_daemon(image: str) -> subprocess.Popen:
    base = DAEMON_SOCKET[:-len(".sock")] if DAEMON_SOCKET.endswith(".sock") else DAEMON_SOCKET
    env = dict(os.environ)
    env.update({
        "TERMMESH_DAEMON_UNIX_PATH": DAEMON_SOCKET,
        "TERMMESH_PEER_SOCKET": base + "-peer.sock",
        "TERM_MESH_HTTP_DISABLED": "1",
    })
    log = open("/tmp/term-mesh-e2e-replacement-daemon.log", "ab")
    return subprocess.Popen([image], env=env, stdout=log, stderr=log, stdin=subprocess.DEVNULL)


def wait_for_new_shell(c, ws: str, ended: str, known: set[str], what: str) -> str:
    """The surface that replaced `ended`, once it runs a daemon shell.

    The host swaps the pane's panel, so the new shell has a new surface id:
    `ended` leaves the workspace and exactly one surface outside `known`
    takes its place.
    """
    def replaced():
        now = {s for _, s, _ in c.list_surfaces(ws)}
        if ended in now:
            return None
        fresh = now - known
        return next(iter(fresh)) if len(fresh) == 1 else None

    new = wait_for(replaced, 60, what)
    state = c._call("debug.daemon_fallback_banner", {"surface_id": new}) or {}
    if not state.get("daemon_owned"):
        fail(f"the replacement pane does not run a daemon shell: {state!r}")
    if state.get("showing"):
        fail(f"the replacement pane fell back to an app shell: {state!r}")
    # Typed as an expression so the echoed command line cannot match.
    c.send_surface(new, "echo tm-e2e-new-shell-$((40+2))\n")
    wait_for(lambda: "tm-e2e-new-shell-42" in c.read_terminal_text(new), 20,
             "the replacement shell to run a command")
    return new


def new_surface(c, ws: str, before: set[str], direction: str, what: str) -> str:
    c.new_split(direction)
    return wait_for(
        lambda: next((s for _, s, _ in c.list_surfaces(ws) if s not in before), None),
        15, what,
    )


def main() -> int:
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    default_daemon = os.path.join(os.environ.get("TMPDIR", "/tmp"), "term-meshd.sock")
    if os.path.realpath(DAEMON_SOCKET) == os.path.realpath(default_daemon):
        fail("refusing to kill the production daemon: TERMMESH_DAEMON_UNIX_PATH is the default socket")
    old_setting = defaults_read()
    try:
        set_enabled(False)
        with termmesh(SOCKET_PATH) as c:
            created: list[str] = []
            replacement: subprocess.Popen | None = None
            try:
                host_ws = c.new_workspace()
                created.append(host_ws)
                time.sleep(1.0)
                surfaces = c.list_surfaces(host_ws)
                if not surfaces:
                    fail("fresh workspace has no seed surface")
                pane_a = surfaces[0][1]
                c.focus_surface(pane_a)
                c.wait_for_terminal_text(pane_a, timeout_s=15)

                pane_b = new_surface(c, host_ws, {pane_a}, "right", "app pane B")
                c.wait_for_terminal_text(pane_b, timeout_s=15)

                set_enabled(True)
                c.focus_surface(pane_b)
                pane_d = new_surface(c, host_ws, {pane_a, pane_b}, "down", "daemon pane D")
                c.wait_for_terminal_text(pane_d, timeout_s=20)
                c.focus_surface(pane_a)
                time.sleep(1.0)

                kicked = c._call("debug.peer.open_workspace_mirror", {"live": True})
                if not (kicked or {}).get("started"):
                    fail(f"live mirror kick failed: {kicked!r}")

                def mapped() -> set[str]:
                    return {
                        base64.b64decode(p["surface_id"]).hex()
                        for p in c.peer_mirror_status().get("panes") or []
                    }

                everything = {hex_id(pane_a), hex_id(pane_b), hex_id(pane_d)}
                wait_for(lambda: mapped() == everything, 90, "the mirror to map A, B and D")

                before = daemon_pids()
                if len(before) != 1:
                    fail(f"expected one daemon on {DAEMON_SOCKET}, found {sorted(before)}")
                old_pid = next(iter(before))
                image = subprocess.run(
                    ["ps", "-o", "comm=", "-p", str(old_pid)], capture_output=True, text=True
                ).stdout.strip()
                if not image or not os.path.exists(image):
                    fail(f"cannot read the image of daemon pid {old_pid}: {image!r}")
                os.kill(old_pid, signal.SIGKILL)
                wait_for(lambda: not daemon_pids(), 15, "the killed daemon to exit")
                # The runner, not the app, owns this daemon, so the app does
                # not start another one; start it the way the runner does.
                replacement = start_daemon(image)
                wait_for(
                    lambda: (lambda now: len(now) == 1 and not (now & before))(daemon_pids()),
                    30, "the replacement daemon to listen",
                )

                pane_d2 = wait_for_new_shell(
                    c, host_ws, pane_d, {pane_a, pane_b, pane_d},
                    "a new daemon shell to take D's place",
                )

                def settled():
                    status = c.peer_mirror_status()
                    recovery = status.get("layout_recovery") or {}
                    if recovery.get("state") != "ready" or recovery.get("missing_pane_count"):
                        return None
                    want = {hex_id(pane_a), hex_id(pane_b), hex_id(pane_d2)}
                    return status if mapped() == want else None

                wait_for(settled, 45, "the mirror to settle ready on A, B and D'")
                print("PASS: the daemon pane got a new shell after the daemon restarted, and the mirror settled")
            finally:
                try:
                    mirror = c.peer_mirror_status().get("workspace_id")
                except termmeshError:
                    mirror = None
                if mirror:
                    created.insert(0, mirror)
                for ws in created:
                    try:
                        c._call("workspace.close", {"workspace_id": ws})
                    except termmeshError as exc:
                        print(f"WARN: closing workspace {ws} failed: {exc}")
                # The runner's cleanup stops the daemon it started by pid;
                # this one is the test's to stop.
                if replacement is not None and replacement.poll() is None:
                    replacement.kill()
                    replacement.wait(timeout=10)
    finally:
        defaults_restore(old_setting)
    return 0


if __name__ == "__main__":
    sys.exit(main())
