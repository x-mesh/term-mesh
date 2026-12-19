#!/usr/bin/env python3
"""A mirror settles once the host's daemon restarts and a daemon pane's shell is gone.

On 2026-12-18 the host's term-meshd exited and the app started a new one. The
host's daemon panes then ended on "restarted — the shell ended", but the host
kept listing them in its workspace layout with session_owner_surface_id. A
viewer mirroring that workspace tried to attach each one every second, the new
daemon refused every attach ("surface not found"), and the mirror stayed
degraded with a split tree it could not take a divider drag in.

The host now leaves such a pane out of the layout it serves and re-announces
the layout when the pane ends.

Asserted, on a workspace A | (B / D) where A and B are app panes and D's shell
lives in the daemon:
- after the daemon is killed and restarted, the host's D shows the restart
  banner and stays in the host's own workspace;
- the live mirror reaches layout_recovery "ready" with no missing pane, and
  maps exactly A and B.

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
RESTART_BANNER = "restarted — the shell ended"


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


def restart_banner_on(c, panel_id: str) -> bool:
    """Whether this panel's own relay session shows the restart banner.

    Other rows can end on the same banner: a viewer's mirror of the pane
    attaches the same daemon surface. Only the panel's own row is proof.
    """
    rows = c.peer_pane_status().get("pane_sessions") or []
    return any(
        (r.get("panel_id") or "").lower() == panel_id.lower()
        and RESTART_BANNER in ((r.get("banner") or {}).get("text") or "")
        for r in rows
    )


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

                wait_for(lambda: restart_banner_on(c, pane_d), 60,
                         "the host's daemon pane to end on the restart banner")

                if pane_d not in {s for _, s, _ in c.list_surfaces(host_ws)}:
                    fail("the host closed its own ended daemon pane; it must stay on its banner")

                def settled():
                    status = c.peer_mirror_status()
                    recovery = status.get("layout_recovery") or {}
                    if recovery.get("state") != "ready" or recovery.get("missing_pane_count"):
                        return None
                    return status if mapped() == {hex_id(pane_a), hex_id(pane_b)} else None

                wait_for(settled, 45, "the mirror to settle ready on A and B")
                print("PASS: the mirror dropped the daemon pane whose shell ended with the old daemon")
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
