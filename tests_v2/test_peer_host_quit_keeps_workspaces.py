#!/usr/bin/env python3
"""A host app that quits does not tell its viewers their workspaces were deleted.

On 2026-12-23 the app on one Mac was updated while another Mac mirrored three
of its workspaces. Quitting closed the host's window, the host announced each
workspace as removed, and the viewer closed all three mirrors ("Host deleted
the workspace") instead of reconnecting to the relaunched app.

A peer client plays the viewer, so what the host sends is seen directly:
- closing a workspace, and closing a window, announce the removal (a viewer
  must still drop those);
- quitting announces no removal and no emptied layout, only the end of the
  connection;
- every roster the relaunched app answers holds every workspace it saved,
  including one in a second window. A viewer that reconnects and does not find
  its workspace treats it as deleted.
"""
import os
import sys
import threading
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from peer_client import PeerClient, PeerClientError, _count_panes
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
APP_PEER_SOCKET = os.environ.get("TERMMESH_PEER_SERVER_PATH", "")


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wire_id(workspace_id: str) -> bytes:
    return uuid.UUID(workspace_id).bytes


def wait_removed(viewer: PeerClient, workspace_id: str, what: str) -> None:
    try:
        viewer._read_until(lambda _: wire_id(workspace_id) in viewer.workspace_removed_ids, 15)
    except PeerClientError as exc:
        fail(f"{what} was not announced to the viewer: {exc}")


def drain_until_closed(viewer: PeerClient, timeout_s: float, layouts: list) -> None:
    """Read every message the host sent before the connection ended."""

    def record_layout(env) -> bool:
        if env.WhichOneof("payload") == "workspace_update":
            update = env.workspace_update
            if update.WhichOneof("kind") == "workspace_layout_changed":
                changed = update.workspace_layout_changed
                layouts.append((bytes(changed.workspace_id), _count_panes(changed.layout)))
        return False

    try:
        viewer._read_until(record_layout, timeout_s)
    except (PeerClientError, OSError) as exc:
        if "timed out" in str(exc):
            fail("the host app quit but the viewer's connection stayed open")


def record_rosters(stop: threading.Event, rosters: list) -> None:
    while not stop.is_set():
        viewer = PeerClient(APP_PEER_SOCKET)
        try:
            viewer.connect(timeout_s=0.2)
            viewer.handshake(timeout_s=5)
            while not stop.is_set():
                rosters.append((time.time(), {bytes(ws.id) for ws in viewer.list_workspaces(timeout_s=5)}))
                time.sleep(0.02)
        except (PeerClientError, OSError):
            time.sleep(0.02)
        finally:
            viewer.close()


def main() -> int:
    if not APP_PEER_SOCKET:
        print("SKIP: needs TERMMESH_PEER_SERVER_PATH; run through scripts/run-tests-v2.sh")
        return 0

    created: list[str] = []
    with termmesh(SOCKET_PATH) as client:
        viewer = PeerClient(APP_PEER_SOCKET)
        stop = threading.Event()
        rosters: list = []
        recorder = threading.Thread(target=record_rosters, args=(stop, rosters), daemon=True)
        try:
            viewer.connect()
            viewer.handshake()

            closed = client.new_workspace()
            client.close_workspace(closed)
            wait_removed(viewer, closed, "a closed workspace")
            print("OK: closing a workspace announces it as removed")

            doomed_window = client.new_window()
            doomed = client.new_workspace(window_id=doomed_window)
            client.close_window(doomed_window)
            wait_removed(viewer, doomed, "a workspace whose window closed")
            print("OK: closing a window announces its workspaces as removed")

            kept = client.new_workspace()
            created.append(kept)
            second_window = client.new_window()
            in_second_window = client.new_workspace(window_id=second_window)
            created.append(in_second_window)
            time.sleep(1.0)
            expected = {wire_id(kept), wire_id(in_second_window)}
            if not expected <= {bytes(ws.id) for ws in viewer.list_workspaces()}:
                fail("the host does not list the new workspaces before the quit")
            viewer.workspace_removed_ids.clear()

            layouts: list = []

            def while_stopped() -> None:
                drain_until_closed(viewer, 10, layouts)
                recorder.start()

            client.relaunch(while_stopped=while_stopped)
            deadline = time.time() + 20
            while time.time() < deadline and not (rosters and expected <= rosters[-1][1]):
                time.sleep(0.2)
            time.sleep(1.0)
            stop.set()
            recorder.join(timeout=10)

            problems = []
            announced = expected & {bytes(i) for i in viewer.workspace_removed_ids}
            if announced:
                problems.append(f"quitting announced {len(announced)} of 2 workspaces as removed")
            emptied = {ws for ws, panes in layouts if ws in expected and panes == 0}
            if emptied:
                problems.append(f"quitting announced {len(emptied)} of 2 workspaces as empty")
            if not rosters:
                fail("the relaunched app answered no roster")
            if not expected <= rosters[-1][1]:
                fail("the relaunched app did not restore both workspaces")
            partial = [r for r in rosters if not expected <= r[1]]
            if partial:
                problems.append(
                    f"{len(partial)} of {len(rosters)} rosters after the relaunch missed a saved workspace, "
                    f"for {partial[-1][0] - partial[0][0]:.2f}s (sizes {sorted({len(r[1]) for r in partial})}, "
                    f"complete {len(rosters[-1][1])})"
                )
            if problems:
                fail("; ".join(problems))
            print(f"OK: quitting announced no removal; all {len(rosters)} rosters after the relaunch were complete")
        finally:
            stop.set()
            viewer.close()
            for workspace in created:
                try:
                    client.close_workspace(workspace)
                except termmeshError as exc:
                    print(f"WARN: closing workspace {workspace} failed: {exc}")
    print("PASS: viewers keep the workspaces of a host app that quits and starts again")
    return 0


if __name__ == "__main__":
    sys.exit(main())
