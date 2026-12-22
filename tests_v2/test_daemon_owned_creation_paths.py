#!/usr/bin/env python3
"""A new workspace's first pane follows terminal.daemonOwnedPanes.enabled.

With the setting on, Cmd+N, Cmd+D and Cmd+T open shells the daemon keeps. Two
other ways to get a workspace went straight to the app's own shell, which ends
when the app quits or updates:

- a peer viewer creating a workspace on this host (performCreateWorkspace),
- the socket's workspace.create with no command.

One that starts in a command still runs it in the app, and so does every
workspace while the setting is off.

Each is checked on its own, so one run names every path that still makes an
app shell.
"""

from __future__ import annotations

import os
import subprocess
import sys
import time
import uuid
from contextlib import closing
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import peer_client as pc
from peer_client import PeerClient
from termmesh import termmesh, termmeshError

pb = pc.pb
SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
APP_PEER_SOCKET = os.environ.get("TERMMESH_PEER_SERVER_PATH", "")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"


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
        except (termmeshError, pc.PeerClientError) as exc:
            last = exc
        time.sleep(step_s)
    fail(f"timed out after {timeout_s}s waiting for {what} (last={last!r})")


def defaults_read():
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def defaults_restore(old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    else:
        subprocess.run(
            ["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true" if old == "1" else "false"],
            check=True,
        )


def leaves(layout) -> list[bytes]:
    kind = layout.WhichOneof("node")
    if kind == "pane":
        return [bytes(layout.pane.surface_id)] + [bytes(t.surface_id) for t in layout.pane.tabs]
    if kind == "split":
        return leaves(layout.split.first) + leaves(layout.split.second)
    return []


def workspace_surfaces(client: PeerClient, workspace_id: bytes) -> set[bytes]:
    seq = client._send(list_workspaces=pb.ListWorkspaces())
    env = client._read_until(
        lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "workspace_list",
        10.0,
    )
    for ws in env.workspace_list.workspaces:
        if bytes(ws.workspace_id) == workspace_id and ws.HasField("layout"):
            return {s for s in leaves(ws.layout) if s}
    return set()


def pane_state(c, surface: str) -> dict:
    return c._call("debug.daemon_fallback_banner", {"surface_id": surface}) or {}


def require_daemon_owned(c, surface: bytes, what: str) -> None:
    sid = str(uuid.UUID(bytes=surface)).upper()
    state = wait_for(lambda: pane_state(c, sid) or None, 15, f"{what} to exist in the app")
    if not state.get("daemon_owned"):
        # A shell the daemon owns attaches within seconds; give it that long
        # before calling the pane an app shell.
        state = wait_for(
            lambda: (lambda s: s if s.get("daemon_owned") else None)(pane_state(c, sid)),
            10, f"{what} to be daemon-owned",
        )
    print(f"OK: {what} {sid} is daemon-owned")


def new_one(c, ws: str, before: set[str], what: str) -> bytes:
    # The app's own pane list: a viewer's roster can rename a pane once its
    # daemon shell attaches, which reads there as one more new pane.
    created = wait_for(
        lambda: ({s for _i, s, _f in c.list_surfaces(ws)} - before) or None, 15, what
    )
    if len(created) != 1:
        fail(f"{what} made {len(created)} panes: {sorted(created)}")
    return uuid.UUID(next(iter(created))).bytes


def is_daemon_owned(c, surface: str, what: str) -> bool:
    try:
        require_daemon_owned(c, uuid.UUID(surface).bytes, what)
        return True
    except termmeshError as exc:
        print(f"FAIL: {what}: {exc}")
        return False


def first_pane(c, ws: str) -> str:
    return wait_for(lambda: [s for _i, s, _f in c.list_surfaces(ws)] or None, 15, "the workspace's first pane")[0]


def main() -> int:
    if not APP_PEER_SOCKET:
        print("SKIP: needs TERMMESH_PEER_SERVER_PATH; run through scripts/run-tests-v2.sh")
        return 0
    old_setting = defaults_read()
    made: list[str] = []
    failed: list[str] = []
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
        with termmesh(SOCKET_PATH) as c:
            with closing(PeerClient(APP_PEER_SOCKET, display_name="e2e-creation-paths")) as client:
                client.connect()
                client.handshake()
                viewer_ws = str(uuid.UUID(bytes=client.create_workspace("e2e viewer workspace"))).upper()
                made.append(viewer_ws)
                if not is_daemon_owned(c, first_pane(c, viewer_ws), "the first pane of a viewer's workspace"):
                    failed.append("viewer workspace")

            ws = c.new_workspace()
            made.append(ws)
            first = first_pane(c, ws)
            if not is_daemon_owned(c, first, "the first pane of a socket workspace"):
                failed.append("socket workspace")

            def app_shell(params: dict, what: str) -> None:
                made_ws = str((c._call("workspace.create", params) or {}).get("workspace_id") or "")
                made.append(made_ws)
                pane = first_pane(c, made_ws)
                # A daemon shell attaches within seconds; watch that long.
                deadline = time.time() + 5
                while time.time() < deadline:
                    if pane_state(c, pane).get("daemon_owned"):
                        print(f"FAIL: {what} is daemon-owned")
                        failed.append(what)
                        return
                    time.sleep(0.25)
                print(f"OK: {what} runs in the app")

            app_shell({"command": "/bin/cat"}, "a workspace that starts in a command")
            subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "false"], check=True)
            app_shell({}, "a socket workspace with the setting off")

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
        defaults_restore(old_setting)
    if failed:
        fail("wrong shell owner: " + ", ".join(failed))
    print("PASS: a viewer's workspace and a socket workspace start in a daemon-owned shell")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
