#!/usr/bin/env python3
"""An update keeps an unselected, peer-created workspace attachable on the wire."""
import os
import re
import signal
import time
import uuid

from peer_client import PeerClient, pb
from termmesh import termmesh
from test_daemon_owned_peer_split import wait_for
from test_daemon_restore_during_app_replace import (
    SPOOFED_VERSION, daemon_status, defaults_read, defaults_restore, end_on_signal,
    hold_file, info_plist, read_version, set_enabled, write_version,
)


def viewer():
    client = PeerClient(os.environ["TERMMESH_PEER_SERVER_PATH"])
    client.capabilities.append("workspace.session-owner-panes.v1")
    return client


def leaves(node):
    if node.WhichOneof("node") == "pane":
        yield node.pane
    elif node.WhichOneof("node") == "split":
        yield from leaves(node.split.first)
        yield from leaves(node.split.second)


def roster(client, wid, count):
    seq = client._send(list_workspaces=pb.ListWorkspaces())
    reply = client._read_until(lambda e: e.correlation_id == seq and e.HasField("workspace_list"), 10)
    for ws in reply.workspace_list.workspaces:
        if ws.workspace_id == wid and ws.title == "Monitoring":
            panes = list(leaves(ws.layout))
            if len(panes) == count and all(p.session_owner_surface_id for p in panes):
                return panes
    return None


def shell_pids(owner_socket, ids):
    result = {}
    for sid in ids:
        nonce = uuid.uuid4().hex[:8]
        marker = re.compile(rb"PROBE_" + nonce.encode() + rb"=([0-9]+)!")
        with PeerClient(owner_socket) as conn:
            conn.handshake()
            conn.attach_surface(sid)
            keys = f"printf 'PROBE_{nonce}=%s!' $$".encode() + bytes([13])
            conn._send(input=pb.Input(surface_id=sid, keys=keys))
            output = bytearray()
            deadline = time.monotonic() + 10
            while not (answer := marker.search(output)):
                frame = conn._recv_envelope(max(0, deadline - time.monotonic()))
                if frame.HasField("pty_data") and frame.pty_data.surface_id == sid:
                    output.extend(frame.pty_data.payload)
            result[sid] = int(answer[1])
    return result


def main():
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, end_on_signal)
    hold_file()  # Require the runner's isolated state directory before changing anything.
    plist = info_plist()
    old_version, old_setting = read_version(plist), defaults_read()
    wid = None
    try:
        set_enabled(True)
        with termmesh() as host:
            background = host.current_workspace()
            with viewer() as peer:
                peer.handshake()
                wid = peer.create_workspace("Monitoring")
                panes = wait_for(lambda: roster(peer, wid, 1), 20, "peer-created daemon pane")
                for count in (2, 3, 4):
                    peer._send(workspace_control=pb.WorkspaceControl(split_pane=pb.SplitPaneRequest(
                        pane_id=panes[0].surface_id, orientation="vertical" if count == 3 else "horizontal")))
                    panes = wait_for(lambda: roster(peer, wid, count), 20, f"{count} advertised daemon panes")
                before = shell_pids(peer.host_session_host_socket, [p.session_owner_surface_id for p in panes])
                assert len(before) == 4 and len(set(before.values())) == 4, before
            host.select_workspace(background)
            assert uuid.UUID(background).bytes != wid
            old = daemon_status()
            assert old.get("pid") and old.get("image_started_at_ms"), old
            host.relaunch(while_stopped=lambda: write_version(plist, SPOOFED_VERSION))
            new = wait_for(lambda: (s if (s := daemon_status()).get("image_started_at_ms") not in
                                    (None, old["image_started_at_ms"]) else None), 60, "daemon replacement")
            assert old["pid"] == new["pid"], (old, new)
            assert host.current_workspace() == background
            print(f"Restored with another workspace selected; same daemon pid={new['pid']}, new image; "
                  f"workspace={uuid.UUID(bytes=wid)}, shell PIDs={sorted(before.values())}", flush=True)
            with viewer() as peer:
                peer.handshake()
                panes = wait_for(lambda: roster(peer, wid, 4), 20, "background Monitoring with four daemon panes after update")
                after = shell_pids(peer.host_session_host_socket, [p.session_owner_surface_id for p in panes])
            assert after == before and host.current_workspace() == background, (before, after)
    finally:
        write_version(plist, old_version)
        defaults_restore(old_setting)
        if wid:
            with termmesh() as host:
                host.close_workspace(str(uuid.UUID(bytes=wid)))
    print("PASS: the peer lists all four background panes after update and each original shell answers")


if __name__ == "__main__":
    main()
