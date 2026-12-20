#!/usr/bin/env python3
"""An update whose in-place replacement the daemon refuses keeps the daemon.

Since the 2026-12-20 fix an app replaces any daemon that supports it in place
(`daemon.replace`), whatever its shell count, instead of stopping an empty one.
This checks the other side of that choice: when the daemon refuses the
replacement, the app keeps the running daemon and its shells, and still works.

Daemon-owned panes are off and a peer client splits a durable workspace, so
the daemon runs shells its Project count leaves out (as on 2026-12-20). The app
relaunches with a different CFBundleShortVersionString and with
TERMMESH_DAEMON_BINARY_PATH naming a copy of /usr/bin/true, which the daemon
refuses as a replacement. It checks:

- the daemon keeps its pid and image for 20 s after the relaunch (not stopped,
  not replaced, not restarted);
- the peer workspace's shells answer with the same pids;
- a terminal the app opens afterwards runs.
"""

from __future__ import annotations

import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid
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
SPOOFED_VERSION = "0.0.0-e2e-update-refused"
WORKSPACE_TITLE = "e2e-update-refused"
BINARY_ENV = "TERMMESH_DAEMON_BINARY_PATH"
KEEP_WATCH_S = 20
# RemoteWorkLog.path for an untagged app outside XCTest.
REMOTE_WORK_LOG = Path("/tmp/term-mesh-remote-work.log")
REFUSAL_LINE = "could not be updated in place yet"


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


def dcall(method: str, params=None, timeout: float = 10.0):
    return daemon_call(method, params or {}, timeout=timeout, daemon_socket=DAEMON_SOCKET)


def peer_socket() -> str:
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


def leaves(layout) -> list:
    kind = layout.WhichOneof("node")
    if kind == "pane":
        return [bytes(layout.pane.surface_id)] + [bytes(t.surface_id) for t in layout.pane.tabs]
    if kind == "split":
        return leaves(layout.split.first) + leaves(layout.split.second)
    return []


def workspace_surfaces(client: PeerClient, workspace_id: bytes) -> list:
    seq = client._send(list_workspaces=pb.ListWorkspaces())
    env = client._read_until(
        lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "workspace_list",
        10.0,
    )
    for ws in env.workspace_list.workspaces:
        if bytes(ws.workspace_id) == workspace_id and ws.HasField("layout"):
            return sorted(set(leaves(ws.layout)))
    return []


def pids(surfaces: list) -> dict:
    rows = {row["surface_id"]: row for row in dcall("peer.surface_probe")["surfaces"]}
    return {s.hex(): (rows.get(s.hex()) or {}).get("pid") if (rows.get(s.hex()) or {}).get("live") else None
            for s in surfaces}


def shell_answers(surface: bytes, timeout_s: float = 15.0) -> bool:
    """Whether the shell runs a command typed into it now. The token is new
    for every call, so output replayed from before cannot match."""
    token = uuid.uuid4().hex[:8]
    want = f"PEER-{token}-42".encode()
    seen = bytearray()
    with closing(PeerClient(peer_socket(), display_name="e2e-update-refused-io")) as client:
        client.connect()
        client.handshake()
        client.attach_surface(surface)
        client._send(input=pb.Input(surface_id=surface, keys=f"echo PEER-{token}-$((40+2))\n".encode()))

        def answered(env) -> bool:
            if env.WhichOneof("payload") == "pty_data" and bytes(env.pty_data.surface_id) == surface:
                seen.extend(env.pty_data.payload)
            return want in seen

        try:
            client._read_until(answered, timeout_s)
        except pc.PeerClientError:
            return False
        finally:
            client.detach_surface(surface)
    return True


def make_split_shells() -> tuple:
    with closing(PeerClient(peer_socket(), display_name="e2e-update-refused")) as client:
        client.connect()
        client.handshake()
        workspace_id = client.create_workspace(WORKSPACE_TITLE)
        seed = wait_for(lambda: workspace_surfaces(client, workspace_id), 10, "the workspace seed")
        client._send(
            workspace_control=pb.WorkspaceControl(
                split_pane=pb.SplitPaneRequest(pane_id=seed[0], orientation="horizontal")
            )
        )
        surfaces = wait_for(
            lambda: (lambda s: s if len(s) == 2 else None)(workspace_surfaces(client, workspace_id)),
            10, "the split",
        )
        return workspace_id, surfaces


def delete_workspace(workspace_id: bytes) -> None:
    try:
        with closing(PeerClient(peer_socket(), display_name="e2e-update-refused-cleanup")) as client:
            client.connect()
            client.handshake()
            client.delete_workspace(workspace_id)
    except Exception as exc:  # cleanup must not mask the test's own error
        print(f"cleanup: could not delete the peer workspace: {exc}")


def end_on_signal(signum, _frame) -> None:
    # The runner's timeout sends SIGTERM, which skips `finally` by default and
    # would leave the spoofed version in the shared app bundle.
    raise SystemExit(128 + signum)


def main() -> int:
    for signum in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, end_on_signal)
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    old_setting = defaults_read()
    plist = info_plist()
    real_version = read_version(plist)
    old_binary_env = os.environ.get(BINARY_ENV)
    scratch = Path(os.path.realpath(tempfile.mkdtemp(prefix="refused-e2e-")))
    refused_binary = scratch / "term-meshd"
    # copyfile, not copy2: /usr/bin/true carries the system's restricted
    # flag, which an ordinary user cannot set on a copy.
    shutil.copyfile("/usr/bin/true", refused_binary)
    refused_binary.chmod(0o755)
    workspace_id = None
    relaunched = False
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "false"], check=True)
        with termmesh(SOCKET_PATH) as c:
            relaunched = True
            c.relaunch()
            workspace_id, surfaces = make_split_shells()
            before = pids(surfaces)
            if None in before.values():
                fail(f"peer shells are not live before the update: {before}")
            status = dcall("daemon.status")
            daemon_pid = status.get("pid")
            image_started = status.get("image_started_at_ms")
            print(f"before: daemon pid={daemon_pid} image={image_started} "
                  f"live_project_surfaces={status.get('live_project_surfaces')} "
                  f"live_surfaces={status.get('live_surfaces')} shells={before}")

            log_offset = REMOTE_WORK_LOG.stat().st_size if REMOTE_WORK_LOG.exists() else 0
            os.environ[BINARY_ENV] = str(refused_binary)
            c.relaunch(while_stopped=lambda: write_version(plist, SPOOFED_VERSION))

            deadline = time.time() + KEEP_WATCH_S
            while time.time() < deadline:
                now = dcall("daemon.status", timeout=3)
                if now.get("pid") != daemon_pid:
                    fail(f"the daemon was stopped or restarted after a refused replacement: {daemon_pid} -> {now}")
                if now.get("image_started_at_ms") != image_started:
                    fail(f"the daemon took a new image although the replacement was refused: {now}")
                time.sleep(1)

            def refusal_logged():
                if not REMOTE_WORK_LOG.exists():
                    return None
                with REMOTE_WORK_LOG.open("rb") as log:
                    log.seek(log_offset)
                    added = log.read().decode("utf-8", "replace")
                return next((line for line in added.splitlines() if REFUSAL_LINE in line), None)

            # Without this the test passes when the app never asks for the
            # replacement at all.
            refusal = wait_for(refusal_logged, 120, "the app to report the refused replacement")
            print(f"refusal: {refusal}")

            after = pids(surfaces)
            if after != before:
                fail(f"peer shells changed across a refused replacement: {before} -> {after}")
            for surface in surfaces:
                if not shell_answers(surface):
                    fail(f"peer shell {surface.hex()} kept its pid but does not run a command after the refusal")

            ws = c.new_workspace()
            sid = c.list_surfaces(ws)[0][1]
            c.wait_for_terminal_text(sid, timeout_s=15)
            c.send_surface(sid, "echo REFUSED-OK-$((40+2))\n")
            wait_for(lambda: "REFUSED-OK-42" in c.read_terminal_text(sid), 15, "a new terminal to answer")
            c.close_workspace(ws)
            print(f"after: daemon pid={daemon_pid} kept, shells={after}")
    finally:
        write_version(plist, real_version)
        if old_binary_env is None:
            os.environ.pop(BINARY_ENV, None)
        else:
            os.environ[BINARY_ENV] = old_binary_env
        if workspace_id is not None:
            delete_workspace(workspace_id)
        defaults_restore(old_setting)
        if relaunched:
            # The app reads the setting and its environment at launch; the
            # next test must not get an app with daemon-owned panes forced
            # off or a daemon binary of /usr/bin/true.
            try:
                with termmesh(SOCKET_PATH) as c:
                    c.relaunch()
            except termmeshError as exc:
                print(f"cleanup: relaunch with the restored settings failed: {exc}")
        shutil.rmtree(scratch, ignore_errors=True)

    print("PASS: a refused in-place replacement keeps the running daemon and its shells")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
