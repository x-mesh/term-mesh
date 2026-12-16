#!/usr/bin/env python3
"""Dragging a pane whose shell this Mac's daemon owns moves it.

A daemon-owned pane reaches its shell through a relay session, as a pane on
another machine does. Tearing a relay viewer off copies it: the drag attaches
one more viewer and leaves the original. A daemon-owned pane took that branch
too, so tearing it off, or dropping it into another workspace, left one
shell shown in two places.

With terminal.daemonOwnedPanes.enabled on:
- surface.tear_off of a daemon pane that has siblings moves the pane into a
  new window;
- debug.surface.bring_here (Option+Return in the switcher, the tab-drop path)
  moves a daemon pane into another workspace.
Each time: the pane leaves its workspace, its daemon shell keeps one viewer
(also after the daemon-pane reconcile has had time to run), the shell's PID
is unchanged, and the pane is still daemon-owned.

Copying a viewer of another machine's shell stays covered by
test_surface_tear_off_relay_viewer_copy.py.
"""

from __future__ import annotations

import base64
import os
import shlex
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
# A dismissed daemon session came back ten seconds later when the reconcile
# reopened it (SessionHostPanes.dismissedSurfaceIDs); wait past one pass.
RECONCILE_WAIT_S = 16


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wait_for(pred, timeout_s: float, what: str, step_s: float = 0.3):
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        try:
            last = pred()
        except termmeshError:
            last = None
        if last:
            return last
        time.sleep(step_s)
    fail(f"timed out waiting for {what} (last={last!r})")


def defaults_read():
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def defaults_write(on: bool) -> None:
    subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true" if on else "false"], check=True)


def defaults_restore(old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    else:
        defaults_write(old == "1")


def _run_in_surface(client: termmesh, surface_id: str, command: str, output: Path, timeout: float = 20.0) -> str:
    done = output.with_suffix(output.suffix + ".done")
    for path in (output, done):
        path.unlink(missing_ok=True)
    client.send_surface(surface_id, f"{command} > {shlex.quote(str(output))} 2>&1; printf done > {shlex.quote(str(done))}\n")
    wait_for(lambda: done.exists(), timeout, f"{command!r} in {surface_id}")
    return output.read_text(errors="replace").strip()


def _surfaces(client: termmesh, ws: str) -> list[str]:
    return [sid for _i, sid, _f in client.list_surfaces(ws)]


def _daemon_pane(client: termmesh, ws: str, anchor: str) -> str:
    before = set(_surfaces(client, ws))
    client._call("surface.create", {"surface_id": anchor, "type": "terminal", "focus": True})
    sid = wait_for(lambda: [s for s in _surfaces(client, ws) if s not in before], 15, "the new pane")[0]
    wait_for(
        lambda: (client._call("debug.daemon_fallback_banner", {"surface_id": sid}) or {}).get("pty_delivery"),
        30, f"pane {sid} to attach to its daemon shell",
    )
    _expect_daemon_owned(client, sid)
    return sid


def _expect_daemon_owned(client: termmesh, sid: str) -> None:
    state = client._call("debug.daemon_fallback_banner", {"surface_id": sid}) or {}
    if not state.get("daemon_owned"):
        fail(f"pane {sid} is not daemon-owned: {state!r}")


def _viewer_counts(client: termmesh) -> dict[str, int]:
    counts: dict[str, int] = {}
    for row in client.peer_pane_status().get("pane_sessions") or []:
        key = str(row.get("surface_id"))
        counts[key] = counts.get(key, 0) + 1
    return counts


def _daemon_surface_key(client: termmesh, sid: str, root: Path) -> str:
    hexid = _run_in_surface(client, sid, 'printf %s "$TERMMESH_SURFACE_ID"', root / f"{sid}.handle")
    return base64.b64encode(bytes.fromhex(hexid)).decode()


def _expect_one_viewer(client: termmesh, key: str, what: str) -> None:
    seen = _viewer_counts(client).get(key, 0)
    if seen != 1:
        fail(f"{what}: daemon shell {key} has {seen} viewers, expected 1: {client.peer_pane_status()!r}")


def _expect_moved(client: termmesh, sid: str, key: str, pid: str, source_ws: str, dest_ws: str, root: Path,
                  what: str) -> None:
    if sid in _surfaces(client, source_ws):
        fail(f"{what}: pane {sid} is still in its source workspace (it was copied, not moved)")
    if sid not in _surfaces(client, dest_ws):
        fail(f"{what}: pane {sid} is not in the destination workspace {dest_ws}: {_surfaces(client, dest_ws)}")
    _expect_one_viewer(client, key, f"{what}, right after")
    _expect_daemon_owned(client, sid)
    time.sleep(RECONCILE_WAIT_S)
    _expect_one_viewer(client, key, f"{what}, after a reconcile pass")
    after = _run_in_surface(client, sid, "echo $$", root / f"{sid}.pid.after")
    if after != pid:
        fail(f"{what}: the shell changed from PID {pid} to {after}")


def main() -> int:
    old_setting = defaults_read()
    windows_before: set[str] = set()
    created_workspaces: list[str] = []
    try:
        defaults_write(True)
        with tempfile.TemporaryDirectory(prefix="daemon-drag-e2e-") as temp_dir, termmesh(SOCKET_PATH) as client:
            root = Path(temp_dir)
            windows_before = {str(w.get("id")) for w in client.list_windows()}
            ws = client.new_workspace()
            created_workspaces.append(ws)
            first = _surfaces(client, ws)[0]
            client.wait_for_terminal_text(first, timeout_s=15)
            torn = _daemon_pane(client, ws, first)
            brought = _daemon_pane(client, ws, torn)

            keys = {sid: _daemon_surface_key(client, sid, root) for sid in (torn, brought)}
            pids = {sid: _run_in_surface(client, sid, "echo $$", root / f"{sid}.pid") for sid in (torn, brought)}
            for sid in (torn, brought):
                _expect_one_viewer(client, keys[sid], f"baseline for {sid}")

            failures: list[str] = []

            def tear_off() -> None:
                result = client.tear_off_surface(torn)
                if result.get("workspace_id"):
                    created_workspaces.append(str(result["workspace_id"]))
                if result.get("outcome") != "moved_surface":
                    fail(f"tearing off a daemon pane with siblings should move it, got {result!r}")
                _expect_moved(client, torn, keys[torn], pids[torn], ws, str(result["workspace_id"]), root, "tear-off")

            def tab_drop() -> None:
                target = client.new_workspace()
                created_workspaces.append(target)
                accepted = client._call("debug.surface.bring_here", {"surface_id": brought, "workspace_id": target}) or {}
                if not accepted.get("accepted"):
                    fail(f"bring_here refused the daemon pane: {accepted!r}")
                # A copied viewer attaches asynchronously; give it time to show.
                time.sleep(2)
                _expect_moved(client, brought, keys[brought], pids[brought], ws, target, root, "tab drop")

            # Each path runs even when the other fails, so a run before the fix
            # shows both.
            for name, scenario in (("tear-off", tear_off), ("tab drop", tab_drop)):
                try:
                    scenario()
                    print(f"ok: {name}")
                except termmeshError as error:
                    print(f"FAILED: {name}: {error}")
                    failures.append(f"{name}: {error}")
            if failures:
                fail("; ".join(failures))
    finally:
        try:
            with termmesh(SOCKET_PATH) as client:
                for wid in created_workspaces:
                    try:
                        client.close_workspace(wid)
                    except termmeshError:
                        pass
                for window in {str(w.get("id")) for w in client.list_windows()} - windows_before:
                    try:
                        client.close_window(window)
                    except termmeshError:
                        pass
        finally:
            defaults_restore(old_setting)

    print("PASS: dragging a daemon-owned pane moves it and keeps its one shell")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
