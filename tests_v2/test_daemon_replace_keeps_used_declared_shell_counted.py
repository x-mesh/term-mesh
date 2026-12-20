#!/usr/bin/env python3
"""A declared shell a viewer used still counts after `daemon.replace`.

Every daemon starts a declared `shell` surface. `daemon.status`'s
`live_surfaces` leaves out only a declared surface nobody attached to or typed
into: a stop loses nothing of it. A viewer that left is remembered by its
detach time. Settings asks before a restart or stop only when `live_surfaces`
is above 0, so a used shell that reads as untouched ends without the question.

The test attaches a peer viewer to the declared shell and detaches it, checks
that `live_surfaces` counts the shell, replaces the daemon with a copy of its
own binary, and checks that:

- the shell kept its pid across the replacement;
- `live_surfaces` still counts it.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import time
from contextlib import closing
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from peer_client import PeerClient
from termmesh import termmeshError, daemon_call

DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")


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


def dcall(method: str, params=None, timeout: float = 10.0):
    return daemon_call(method, params or {}, timeout=timeout, daemon_socket=DAEMON_SOCKET)


def peer_socket() -> str:
    return DAEMON_SOCKET[: -len(".sock")] + "-peer.sock"


def image_path(pid: int) -> str:
    out = subprocess.run(
        ["lsof", "-a", "-p", str(pid), "-d", "txt", "-Fn"],
        capture_output=True, text=True,
    ).stdout
    for line in out.splitlines():
        if line.startswith("n") and "term-meshd" in line:
            return os.path.realpath(line[1:])
    return ""


def activity(surface_hex: str) -> dict:
    for row in dcall("peer.surfaces.activity")["surfaces"]:
        if row["surface_id"] == surface_hex:
            return row
    return {}


def shell_pid(surface_hex: str):
    for row in dcall("peer.surface_probe")["surfaces"]:
        if row["surface_id"] == surface_hex and row.get("live"):
            return row.get("pid")
    return None


def main() -> int:
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    declared = [
        row for row in dcall("peer.surfaces.activity")["surfaces"]
        if row.get("lifetime") == "declared" and row.get("live")
    ]
    if not declared:
        fail("the daemon runs no live declared shell")
    surface_hex = declared[0]["surface_id"]
    surface = bytes.fromhex(surface_hex)

    with closing(PeerClient(peer_socket(), display_name="e2e-declared-viewer")) as viewer:
        viewer.connect()
        viewer.handshake()
        viewer.attach_surface(surface)
        viewer.detach_surface(surface)
    used = wait_for(
        lambda: (lambda r: r if r.get("detached_at_ms") and not r.get("attachers") else None)(
            activity(surface_hex)),
        10, "the daemon to record the viewer leaving",
    )
    pid_before = shell_pid(surface_hex)
    status = dcall("daemon.status")
    counted_before = status.get("live_surfaces")
    print(f"before: declared={surface_hex} pid={pid_before} row={used} live_surfaces={counted_before}")
    if not isinstance(pid_before, int):
        fail(f"peer.surface_probe reports no live pid for declared shell {surface_hex}")
    if not isinstance(counted_before, int) or counted_before < 1:
        fail(f"live_surfaces does not count a declared shell a viewer used: {status}")

    daemon_pid = int(status["pid"])
    image_started = status.get("image_started_at_ms")
    old_image = image_path(daemon_pid)
    if not old_image:
        fail(f"cannot read the image of daemon pid {daemon_pid}")
    scratch = Path(os.path.realpath(tempfile.mkdtemp(prefix="decl-e2e-")))
    new_image = scratch / "term-meshd"
    shutil.copy2(old_image, new_image)
    try:
        try:
            reply = dcall("daemon.replace", {"binary": str(new_image)}, timeout=120)
            print(f"daemon.replace replied: {reply!r}")
        except termmeshError as exc:
            # The daemon answers only a refusal; a replacement closes the socket.
            if "daemon RPC error" in str(exc):
                fail(f"daemon refused: {exc}")
        after = wait_for(
            lambda: (lambda s: s if s.get("image_started_at_ms") not in (None, image_started) else None)(
                dcall("daemon.status", timeout=3)),
            60, "the new image",
        )
        if int(after["pid"]) != daemon_pid:
            fail(f"daemon pid changed {daemon_pid} -> {after['pid']}")
        pid_after = shell_pid(surface_hex)
        row_after = activity(surface_hex)
        counted_after = after.get("live_surfaces")
        print(f"after: pid={pid_after} row={row_after} live_surfaces={counted_after}")
        if pid_after != pid_before:
            fail(f"the declared shell did not survive the replacement: pid {pid_before} -> {pid_after}")
        if counted_after != counted_before:
            fail(
                f"live_surfaces {counted_before} -> {counted_after} across daemon.replace: "
                f"the used declared shell reads as untouched (row={row_after})"
            )
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    print("PASS: a declared shell a viewer used still counts after daemon.replace")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
