#!/usr/bin/env python3
"""An app update keeps the shells a daemon made from splits and workspace seeds.

On 2026-12-20 an update from 0.316.0-preview.14 to preview.21 stopped the
daemon and ended its 27 shells. Before an update the app reads how many shells
the daemon runs; that count took in only Project shells and shells ensured
under `local-pane-`, and every one of the 27 came from a workspace seed or a
split. The daemon answered 0, and the app stopped it instead of replacing it in
place (`daemon.replace`), which keeps every shell.

The test makes only such shells: app terminals stay in the app (daemon-owned
panes off), and a peer client creates a durable workspace on the app's daemon,
splits its seed and opens a tab. With the daemon's origin count at 0, the app
relaunches with a different CFBundleShortVersionString, as an update does. It
checks:

- the daemon kept its pid and started a new image (replaced, not stopped);
- each of the three shells answers with the same pid as before.
"""

from __future__ import annotations

import os
import signal
import subprocess
import sys
import time
from contextlib import closing
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import peer_client as pc
from peer_client import PeerClient
from termmesh import termmesh, termmeshError, daemon_call

pb = pc.pb
SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
SPOOFED_VERSION = "0.0.0-e2e-update-splits"
WORKSPACE_TITLE = "e2e-update-keeps-splits"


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
        except (termmeshError, OSError) as exc:
            if "stopped instead of replaced" in str(exc):
                raise
            last = exc
        time.sleep(step_s)
    fail(f"timed out after {timeout_s}s waiting for {what} (last={last!r})")


def dcall(method: str, params=None, timeout: float = 10.0):
    if not DAEMON_SOCKET:
        fail("needs TERMMESH_DAEMON_UNIX_PATH; run through scripts/run-tests-v2.sh")
    return daemon_call(method, params or {}, timeout=timeout, daemon_socket=DAEMON_SOCKET)


def peer_socket() -> str:
    # scripts/run-tests-v2.sh starts the daemon with this peer socket.
    return DAEMON_SOCKET[: -len(".sock")] + "-peer.sock"


def info_plist() -> Path:
    app_bin = os.environ.get("TERMMESH_APP_BIN")
    if not app_bin:
        fail("needs TERMMESH_APP_BIN; run through scripts/run-tests-v2.sh")
    return Path(app_bin).parent.parent / "Info.plist"


def read_version(plist: Path) -> str:
    return subprocess.run(
        ["plutil", "-extract", "CFBundleShortVersionString", "raw", "-o", "-", str(plist)],
        capture_output=True, text=True, check=True,
    ).stdout.strip()


def write_version(plist: Path, version: str) -> None:
    subprocess.run(
        ["plutil", "-replace", "CFBundleShortVersionString", "-string", version, str(plist)],
        check=True,
    )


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


def workspace_surfaces(client: PeerClient, workspace_id: bytes) -> list[bytes]:
    seq = client._send(list_workspaces=pb.ListWorkspaces())
    env = client._read_until(
        lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "workspace_list",
        10.0,
    )
    for ws in env.workspace_list.workspaces:
        if bytes(ws.workspace_id) == workspace_id and ws.HasField("layout"):
            return sorted(set(leaves(ws.layout)))
    return []


def pids(surfaces: list[bytes]) -> dict[str, object]:
    rows = {row["surface_id"]: row for row in dcall("peer.surface_probe")["surfaces"]}
    found = {}
    for surface in surfaces:
        row = rows.get(surface.hex())
        found[surface.hex()] = row["pid"] if row and row.get("live") else None
    return found


def make_split_shells() -> tuple[bytes, list[bytes]]:
    with closing(PeerClient(peer_socket(), display_name="e2e-update-splits")) as client:
        client.connect()
        client.handshake()
        workspace_id = client.create_workspace(WORKSPACE_TITLE)
        seed = wait_for(lambda: workspace_surfaces(client, workspace_id), 10, "the workspace seed")
        client._send(
            workspace_control=pb.WorkspaceControl(
                split_pane=pb.SplitPaneRequest(pane_id=seed[0], orientation="horizontal")
            )
        )
        wait_for(lambda: len(workspace_surfaces(client, workspace_id)) == 2, 10, "the split")
        client._send(
            workspace_control=pb.WorkspaceControl(
                new_tab=pb.NewTabRequest(pane_id=seed[0], workspace_id=workspace_id)
            )
        )
        surfaces = wait_for(
            lambda: (lambda s: s if len(s) == 3 else None)(workspace_surfaces(client, workspace_id)),
            10, "the new tab",
        )
        return workspace_id, surfaces


def delete_workspace(workspace_id: bytes) -> None:
    with closing(PeerClient(peer_socket(), display_name="e2e-update-splits-cleanup")) as client:
        client.connect()
        client.handshake()
        client.delete_workspace(workspace_id)
        client.list_workspaces()


def end_on_signal(signum, _frame) -> None:
    # The runner's timeout sends SIGTERM, which skips `finally` by default and
    # would leave the spoofed version in the shared app bundle.
    raise SystemExit(128 + signum)


def main() -> int:
    for signum in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, end_on_signal)
    old_setting = defaults_read()
    plist = info_plist()
    real_version = read_version(plist)
    workspace_id = None
    try:
        subprocess.run(
            ["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "false"], check=True
        )
        with termmesh(SOCKET_PATH) as c:
            c.relaunch()
            workspace_id, surfaces = make_split_shells()
            before = wait_for(
                lambda: (lambda p: p if all(p.values()) else None)(pids(surfaces)),
                15, "the three shells to run",
            )
            status = dcall("daemon.status")
            daemon_pid = status.get("pid")
            image_started = status.get("image_started_at_ms")
            print(
                f"before: daemon pid={daemon_pid} image={image_started} "
                f"live_project_surfaces={status.get('live_project_surfaces')} "
                f"live_surfaces={status.get('live_surfaces')} shells={before}"
            )
            if status.get("live_project_surfaces") != 0:
                fail(
                    "precondition: the daemon's origin count must be 0 so the update "
                    f"meets the incident's state, got {status.get('live_project_surfaces')}"
                )
            if "live_surfaces" in status and (status["live_surfaces"] or 0) < len(surfaces):
                fail(f"live_surfaces {status['live_surfaces']} leaves out the {len(surfaces)} split shells")

            c.relaunch(while_stopped=lambda: write_version(plist, SPOOFED_VERSION))

            def replaced():
                now = dcall("daemon.status", timeout=3)
                if now.get("pid") != daemon_pid:
                    fail(f"the daemon was stopped instead of replaced in place: {daemon_pid} -> {now.get('pid')}")
                return now if now.get("image_started_at_ms") not in (None, image_started) else None

            after_status = wait_for(replaced, 60, "the app to replace the daemon in place on launch")
            print(f"replaced: image={after_status.get('image_started_at_ms')} adopted={after_status.get('adopted_surfaces')}")
            after = pids(surfaces)
            if after != before:
                fail(f"the split shells did not survive the update: {before} -> {after}")
        print("PASS an update keeps the shells a daemon made from splits and workspace seeds")
        return 0
    finally:
        write_version(plist, real_version)
        defaults_restore(old_setting)
        if workspace_id is not None:
            try:
                delete_workspace(workspace_id)
            except Exception as exc:  # cleanup must not hide the result
                print(f"cleanup: could not delete the workspace: {exc}")


if __name__ == "__main__":
    sys.exit(main())
