#!/usr/bin/env python3
"""A viewer on another Mac mirrors the host's daemon-owned panes.

With terminal.daemonOwnedPanes.enabled on, a host pane's shell lives in the
host's term-meshd. The host app used to leave every such pane out of its peer
workspace roster, so another Mac saw no workspaces on a host with the setting
on. The host now lists the pane with session_owner_surface_id, and the viewer
attaches it on the host's session-owner daemon over the same SSH target.

Topology: this app is the viewer; the staged GUI app on the remote fixture Mac
is the host (`TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE=1`), reached as a saved
SSH peer host, the way a user connects.

Asserted, on a host workspace with one app pane and one daemon pane:
- the saved host lists the workspace, and a live mirror maps both panes;
- the daemon pane is attached on the host's term-meshd peer socket under the
  daemon's surface id, not the host app's;
- text typed in the mirror's daemon pane reaches the host shell;
- a full-screen program in that pane draws at the viewer's grid;
- while the host app is stopped, the daemon pane still answers typed input;
- after the host app starts again, the same viewer panel holds the pane.

Runner-only: run through `scripts/run-tests-v2.sh` on mac-sub, never on a
development host.
"""
from __future__ import annotations

import base64
import os
import shlex
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_peer_mirror_reconnect_restores_viewer_grid import HostControl, _ssh
from test_remote_leader_owner_wake import (
    GUI_SESSION_OWNER_FIXTURE_ENV, fixture_root, fixture_topology_or_skip,
)
from test_remote_adopted_pane_host_restarted import _start_gui_host, _stop_gui_host
from test_remote_project_restart_reattach import _connect, _ssh_target

ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
TOP_MARKER = "OWNER-TUI-TOP"
BOTTOM_MARKER = "OWNER-TUI-BOTTOM"
TUI_FILE = "owner_tui.py"
TUI_PROGRAM = (
    "import os,signal,sys,time\n"
    "def draw(*_):\n"
    "    c,r=os.get_terminal_size()\n"
    "    sys.stdout.write('\\033[2J\\033[1;1H" + TOP_MARKER + "')\n"
    "    sys.stdout.write('\\033[%d;1H" + BOTTOM_MARKER + " cols=%d rows=%d' % (r,c,r))\n"
    "    sys.stdout.flush()\n"
    "signal.signal(signal.SIGWINCH, draw)\n"
    "sys.stdout.write('\\033[?1049h'); draw()\n"
    "try:\n"
    "    time.sleep(20)\n"
    "finally:\n"
    "    sys.stdout.write('\\033[?1049l'); sys.stdout.flush()\n"
)


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wait_for(pred, timeout_s: float, what: str, step_s: float = 0.4):
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        try:
            last = pred()
            if last:
                return last
        except (termmeshError, subprocess.TimeoutExpired) as exc:
            last = exc
        time.sleep(step_s)
    fail(f"timed out after {timeout_s}s waiting for {what} (last={last!r})")


def remote(ssh_target: str, *args: str) -> str:
    # ssh joins its arguments into one remote shell line.
    result = _ssh(ssh_target, [shlex.quote(a) for a in args])
    if result.returncode != 0:
        fail(f"remote {args!r} failed ({result.returncode}): "
             f"{(result.stderr or result.stdout).strip()[:300]!r}")
    return result.stdout.strip()


def mirror_rows(c) -> list:
    return c.peer_mirror_status().get("panes") or []


def viewer_text(c, panel_id: str) -> str:
    g = c.read_grid(panel_id)
    if not g.get("ok"):
        fail(f"viewer read_grid failed for {panel_id}: {g!r}")
    return str(g.get("grid_text") or "")


def main() -> int:
    topology = fixture_topology_or_skip("a viewer mirrors the host's daemon-owned panes")
    if topology is None:
        return 0
    if os.environ.get(GUI_SESSION_OWNER_FIXTURE_ENV, "0").strip() != "1":
        print(f"SKIP: needs {GUI_SESSION_OWNER_FIXTURE_ENV}=1 (a staged macOS GUI host)")
        return 0
    host, remote_dir = topology
    ssh_target = _ssh_target(host)
    root = fixture_root(remote_dir)
    host_ctl = HostControl(ssh_target, f"{root}/gui-control.sock")
    domain = remote(
        ssh_target, "/usr/libexec/PlistBuddy", "-c", "Print :CFBundleIdentifier",
        f"{root}/gui.app/Contents/Info.plist",
    )
    daemon_peer = f"{root}/term-meshd-peer.sock"
    tui_path = f"{root}/{TUI_FILE}"
    title = f"owner-panes-{uuid.uuid4().hex[:6]}"
    host_ws = None
    host_down = False
    prior_setting = False  # not read yet: nothing to restore
    try:
        # The host's seed pane is an app shell; the split's shell lives in
        # the host daemon.
        host_ws = host_ctl.call("workspace.create", {"title": title}).get("workspace_id")
        if not host_ws:
            fail("host workspace.create returned no workspace_id")
        host_ctl.call("workspace.select", {"workspace_id": host_ws})
        host_ctl.call("workspace.rename", {"workspace_id": host_ws, "title": title})
        seed = wait_for(
            lambda: (host_ctl.call("surface.list", {"workspace_id": host_ws}).get("surfaces") or [None])[0],
            15, "the host workspace's seed pane",
        )
        app_surface = str(seed["id"])
        prior = _ssh(ssh_target, ["defaults", "read", shlex.quote(domain), ENABLED_KEY])
        prior_setting = prior.stdout.strip() if prior.returncode == 0 else None
        remote(ssh_target, "defaults", "write", domain, ENABLED_KEY, "-bool", "true")
        host_ctl.call("surface.focus", {"surface_id": app_surface})
        daemon_surface = str(host_ctl.call("surface.split", {"direction": "right"}).get("surface_id") or "")
        if not daemon_surface:
            fail("host surface.split returned no surface_id")
        host_ctl.run_python(f"open({tui_path!r}, 'w').write({TUI_PROGRAM!r})\n")

        with termmesh() as c:
            _connect(c, host)

            # open_mirror answers not_found until the saved host's roster
            # lists the workspace, which a host with only daemon panes never
            # did before.
            def opened():
                started = c._call("peer.workspace.open_mirror", {"host": host, "workspace": title, "live": True})
                return (started or {}).get("started")
            wait_for(opened, 30, f"the saved host to list and open workspace {title!r}", step_s=1.0)

            app_wire = base64.b64encode(uuid.UUID(app_surface).bytes).decode()
            daemon_wire = base64.b64encode(uuid.UUID(daemon_surface).bytes).decode()

            def both_live():
                rows = {r["surface_id"]: r for r in mirror_rows(c)}
                if set(rows) != {app_wire, daemon_wire}:
                    return None
                return rows if all(r.get("relay_liveness") == "live" for r in rows.values()) else None
            rows = wait_for(both_live, 90, "the mirror to map the app pane and the daemon pane")

            daemon_row = rows[daemon_wire]
            print(f"daemon pane attached on {daemon_row.get('attached_host_key')!r}")
            if daemon_row.get("attached_surface_id") == daemon_wire:
                fail(f"the daemon pane attached the host app's surface id: {daemon_row!r}")
            if daemon_peer not in daemon_row.get("attached_host_key", ""):
                fail(f"the daemon pane is not attached on {daemon_peer}: {daemon_row!r}")
            if rows[app_wire].get("attached_surface_id") != app_wire:
                fail(f"the app pane attached somewhere else: {rows[app_wire]!r}")

            mirror_ws = c.peer_mirror_status().get("workspace_id")
            if mirror_ws:
                c.select_workspace(mirror_ws)
            panel = daemon_row["panel_id"]

            marker = f"OWNERPANE_{uuid.uuid4().hex[:8]}"
            c.send_surface(panel, f"echo {marker}\n")
            wait_for(lambda: marker in host_ctl.grid(daemon_surface)[2], 20,
                     "typed text from the viewer to reach the host's daemon pane")

            c.send_surface(panel, f"python3 {tui_path}\n")

            def tui_at_viewer_grid():
                g = c.read_grid(panel)
                text = str(g.get("grid_text") or "")
                line = f"{BOTTOM_MARKER} cols={g.get('cols')} rows={g.get('rows')}"
                return (TOP_MARKER in text and line in text) or None
            wait_for(tui_at_viewer_grid, 20, "the full-screen program to draw at the viewer's grid")
            g = c.read_grid(panel)
            print(f"full-screen program drew at the viewer grid {g.get('cols')}x{g.get('rows')}; "
                  f"host app pane grid {host_ctl.grid(daemon_surface)[:2]}")
            c.send_surface(panel, "\x03")
            time.sleep(1.0)

            # The viewer reaches the shell through the daemon, so the host app
            # going away must not end it.
            respawned_before = int((c.peer_mirror_status().get("resync") or {}).get("respawned") or 0)
            _stop_gui_host(ssh_target, root)
            host_down = True
            print("host app exited")
            after = f"AFTERQUIT_{uuid.uuid4().hex[:8]}"
            c.send_surface(panel, f"echo {after}\n")
            wait_for(lambda: viewer_text(c, panel).count(after) >= 2, 30,
                     "the daemon pane to answer after the host app exited")
            print("daemon pane answered while the host app was down")

            # An update relaunches the app. The relaunched app gives its panes
            # new app surface ids, so the daemon pane is found by the daemon's
            # id, which does not change. Its viewer panel and shell must stay.
            owner_id = daemon_row["attached_surface_id"]
            before = c.peer_mirror_status()
            print(f"before relaunch: workspace={before.get('workspace_id')!r} panel={panel!r} owner_id={owner_id!r}")
            _start_gui_host(ssh_target, root)
            host_down = False

            def owner_row():
                st = c.peer_mirror_status()
                if not st.get("subscription_alive"):
                    return None
                row = next((r for r in st.get("panes") or []
                            if r.get("attached_surface_id") == owner_id
                            and r.get("relay_liveness") == "live"), None)
                return (st, row) if row else None
            status, row = wait_for(owner_row, 90, "the relaunched host's roster to list the daemon pane again")
            time.sleep(3.0)
            status = c.peer_mirror_status()
            print(f"after relaunch: workspace={status.get('workspace_id')!r} resync={status.get('resync')!r} panes="
                  f"{[(r['surface_id'], r['panel_id'], r.get('attached_surface_id'), r.get('relay_liveness')) for r in status.get('panes') or []]!r}")
            print(f"viewer workspaces: {[(w.get('id'), w.get('title')) for w in c._call('workspace.list').get('workspaces') or []]!r}")
            row = next((r for r in status.get("panes") or [] if r.get("attached_surface_id") == owner_id), None)
            if row is None:
                fail(f"the daemon pane left the mirror after the relaunch settled: {status!r}")
            if row["panel_id"] != panel:
                fail(f"the relaunch replaced the daemon pane's viewer panel {panel} with {row['panel_id']}")
            respawned_after = int((status.get("resync") or {}).get("respawned") or 0)
            if respawned_after > respawned_before:
                fail(f"the relaunch respawned {respawned_after - respawned_before} pane(s): {status.get('resync')!r}")
            again = f"AFTERRELAUNCH_{uuid.uuid4().hex[:8]}"
            c.send_surface(panel, f"echo {again}\n")
            wait_for(lambda: viewer_text(c, panel).count(again) >= 2, 30,
                     "the same daemon pane panel to answer after the host app relaunched")
            print("PASS: a viewer on another Mac mirrors the host's daemon-owned pane across a host app relaunch")
    finally:
        # A failure while the host is down would leave the retries and later
        # tests without a staged host.
        if host_down:
            try:
                _start_gui_host(ssh_target, root)
            except (termmeshError, subprocess.TimeoutExpired) as exc:
                print(f"WARN: restarting the staged GUI host failed: {exc}")
        def restore_setting():
            if prior_setting is None:
                remote(ssh_target, "defaults", "delete", domain, ENABLED_KEY)
            else:
                remote(ssh_target, "defaults", "write", domain, ENABLED_KEY, "-bool",
                       "true" if prior_setting == "1" else "false")
        cleanup = [restore_setting] if prior_setting is not False else []
        if host_ws:
            cleanup.append(lambda: host_ctl.call("workspace.close", {"workspace_id": host_ws}))
        for step in cleanup:
            try:
                step()
            except (termmeshError, subprocess.TimeoutExpired) as exc:
                print(f"WARN: host cleanup step failed: {exc}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
