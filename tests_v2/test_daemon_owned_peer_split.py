#!/usr/bin/env python3
"""A pane a peer viewer opens on this host follows terminal.daemonOwnedPanes.enabled.

On 2026-12-22 an update ended five shells in one workspace, and the Claude
sessions in three of them. The setting was on, the daemon was replaced in place
and kept every shell it ran, but those five were app shells. Nothing recorded
how they were made; a split from a relay viewer on another Mac makes such a
shell. The host handles a viewer's split and
new tab in GhosttyPaneSurfaceProvider (performSplit, performNewTab), which went
straight to Workspace.newTerminalSplit / newTerminalSurface and never asked
DaemonOwnedPanes.applies, the way Cmd+D, the menu and socket commands do.

With the setting on, a peer client on the app's peer server splits the seed of a
workspace and opens a tab next to it. Each new pane must be daemon-owned.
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


def main() -> int:
    if not APP_PEER_SOCKET:
        print("SKIP: needs TERMMESH_PEER_SERVER_PATH; run through scripts/run-tests-v2.sh")
        return 0
    old_setting = defaults_read()
    ws = None
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
        with termmesh(SOCKET_PATH) as c:
            ws = c.new_workspace()
            first = c.list_surfaces(ws)[0][1]
            c.wait_for_terminal_text(first, timeout_s=15)
            known = {s for _i, s, _f in c.list_surfaces(ws)}
            c._call("surface.create", {"surface_id": first, "type": "terminal", "focus": True})
            seed = wait_for(
                lambda: [s for _i, s, _f in c.list_surfaces(ws) if s not in known], 15, "a pane from this Mac"
            )[0]
            workspace_id = uuid.UUID(ws).bytes
            seed_bytes = uuid.UUID(seed).bytes
            # Control: a pane opened on this Mac is daemon-owned, so a failure
            # below is the viewer's path and not the setting being off.
            require_daemon_owned(c, seed_bytes, "a pane from this Mac")

            with closing(PeerClient(APP_PEER_SOCKET, display_name="e2e-peer-split")) as client:
                # The host lists a daemon pane only to a viewer that can attach
                # it on the daemon.
                client.capabilities.append("workspace.session-owner-panes.v1")
                client.connect()
                client.handshake()
                wait_for(lambda: seed_bytes in workspace_surfaces(client, workspace_id), 15,
                         "the viewer to see the seed pane")

                before = {s for _i, s, _f in c.list_surfaces(ws)}
                client._send(workspace_control=pb.WorkspaceControl(
                    split_pane=pb.SplitPaneRequest(pane_id=seed_bytes, orientation="horizontal")
                ))
                split = new_one(c, ws, before, "the viewer's split")
                require_daemon_owned(c, split, "the viewer's split")

                before = {s for _i, s, _f in c.list_surfaces(ws)}
                client._send(workspace_control=pb.WorkspaceControl(
                    new_tab=pb.NewTabRequest(pane_id=seed_bytes, workspace_id=workspace_id)
                ))
                tab = new_one(c, ws, before, "the viewer's new tab")
                require_daemon_owned(c, tab, "the viewer's new tab")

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
    print("PASS: a peer viewer's split and new tab are daemon-owned with the setting on")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
