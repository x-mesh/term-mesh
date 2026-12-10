#!/usr/bin/env python3
"""A workspace's boot seed keeps its shell after the viewer leaves.

Runs an isolated term-meshd (own HOME and sockets) with a 2 s abandoned-surface
grace. Two workspaces are created, then the daemon restarts without a handoff,
so each comes back empty and boot seeds it with one shell.

- alone:   the seed is the workspace's only pane.
- split:   a viewer splits the seed, so it is no longer the last pane.

A viewer attaches to both seeds and leaves. Past the grace, both seeds must
still run with the same PID: a seed lives for the session. Before the fix the
split seed was temporary and was reclaimed here.
"""

from __future__ import annotations

import sys
import time
from contextlib import closing
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import peer_client as pc
from peer_client import PeerClient, PeerClientError, TermMeshDaemon
from termmesh import daemon_call

pb = pc.pb
GRACE_MS = 2000


def require(condition: bool, message: str) -> None:
    if not condition:
        raise PeerClientError(message)


def leaves(layout) -> list[bytes]:
    kind = layout.WhichOneof("node")
    if kind == "pane":
        return [bytes(layout.pane.surface_id)]
    if kind == "split":
        return leaves(layout.split.first) + leaves(layout.split.second)
    return []


def workspace_panes(client: PeerClient) -> dict[str, list[bytes]]:
    seq = client._send(list_workspaces=pb.ListWorkspaces())
    env = client._read_until(
        lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "workspace_list",
        10.0,
    )
    return {
        ws.title: leaves(ws.layout) if ws.HasField("layout") else []
        for ws in env.workspace_list.workspaces
    }


def shell(daemon: TermMeshDaemon, surface_id: bytes) -> dict:
    sock = str(daemon.daemon_socket_path)
    surface_hex = surface_id.hex()
    activity = [
        row
        for row in daemon_call("peer.surfaces.activity", {}, daemon_socket=sock)["surfaces"]
        if row["surface_id"] == surface_hex
    ]
    probe = [
        row
        for row in daemon_call("peer.surface_probe", {}, daemon_socket=sock)["surfaces"]
        if row["surface_id"] == surface_hex
    ]
    if not activity or not probe:
        return {"present": False}
    return {
        "present": True,
        "live": probe[0]["live"],
        "pid": probe[0]["pid"],
        "lifetime": activity[0]["lifetime"],
        "last_pane": activity[0]["last_pane"],
    }


def main() -> int:
    daemon = TermMeshDaemon(extra_env={"TERMMESH_PEER_ABANDONED_GRACE_MS": str(GRACE_MS)})
    try:
        daemon.start()
        with closing(PeerClient(str(daemon.peer_socket_path), display_name="seed-setup")) as client:
            client.connect()
            client.handshake()
            for name in ("seed-alone", "seed-split"):
                client.create_workspace(name)
            client.list_workspaces()
        daemon.restart()

        with closing(PeerClient(str(daemon.peer_socket_path), display_name="seed-viewer")) as viewer:
            viewer.connect()
            viewer.handshake()
            panes = workspace_panes(viewer)
            seeds = {}
            for name in ("seed-alone", "seed-split"):
                require(len(panes.get(name, [])) == 1, f"{name}: expected one seeded pane: {panes}")
                seeds[name] = panes[name][0]
                row = shell(daemon, seeds[name])
                require(row.get("lifetime") == "session", f"{name}: seed lifetime: {row}")

            viewer._send(
                workspace_control=pb.WorkspaceControl(
                    split_pane=pb.SplitPaneRequest(
                        pane_id=seeds["seed-split"], orientation="horizontal"
                    )
                )
            )
            deadline = time.time() + 10
            while len(workspace_panes(viewer).get("seed-split", [])) != 2:
                require(time.time() < deadline, "the split never landed")
                time.sleep(0.2)
            require(
                shell(daemon, seeds["seed-split"]).get("last_pane") is False,
                "the split seed is still the last pane",
            )

            before = {name: shell(daemon, sid) for name, sid in seeds.items()}
            for sid in seeds.values():
                viewer.attach_surface(sid)
            for sid in seeds.values():
                viewer.detach_surface(sid)
            time.sleep(GRACE_MS / 1000 + 3)

            for name, sid in seeds.items():
                after = shell(daemon, sid)
                require(after.get("present") and after.get("live"), f"{name}: seed reclaimed: {after}")
                require(
                    after["pid"] == before[name]["pid"],
                    f"{name}: seed shell changed: {before[name]} -> {after}",
                )
        print("PASS boot seeds outlive a viewer that leaves")
        return 0
    finally:
        daemon.cleanup()


if __name__ == "__main__":
    sys.exit(main())
