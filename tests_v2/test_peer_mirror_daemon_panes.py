#!/usr/bin/env python3
"""A workspace mirror shows the host's daemon-owned panes.

With terminal.daemonOwnedPanes.enabled on, a new pane's shell lives in the
host's term-meshd and the app renders it through a relay, like a remote pane.
The host app left every such pane out of its peer workspace roster, so a Mac
with the setting on listed no workspaces to its peers.

The host now lists such a pane with session_owner_surface_id, and the viewer
attaches it on the host's session-owner daemon socket.

Asserted, on a workspace with one app pane and one daemon pane:
- the live mirror maps both panes, and both relays are live;
- the daemon pane's mirror session is attached to a different surface id
  than the host app's, on the daemon's peer socket;
- text typed in the mirror's daemon pane reaches the host pane's shell, and
  its output shows in both;
- mirror and host have the same pane layout.

Loopback: the app mirrors its own workspace through the in-app peer server.
"""
import base64
import os
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"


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


def defaults_read():
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def set_enabled(on: bool) -> None:
    subprocess.run(
        ["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true" if on else "false"], check=True
    )


def defaults_restore(old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    else:
        set_enabled(old == "1")


def hex_id(panel_id: str) -> str:
    # A host terminal's wire surface id is its panel UUID's bytes.
    return panel_id.replace("-", "").lower()


def mirror_rows(c) -> dict:
    """host surface hex → the mirror pane's status row."""
    return {
        base64.b64decode(p["surface_id"]).hex(): p
        for p in c.peer_mirror_status().get("panes") or []
    }


def main() -> int:
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    base = DAEMON_SOCKET[:-len(".sock")] if DAEMON_SOCKET.endswith(".sock") else DAEMON_SOCKET
    daemon_peer = base + "-peer.sock"
    if not os.path.exists(daemon_peer):
        fail(f"E2E daemon peer socket missing: {daemon_peer!r}")
    old_setting = defaults_read()
    try:
        set_enabled(False)
        with termmesh(SOCKET_PATH) as c:
            created: list[str] = []
            try:
                # The mirror kick mirrors the selected workspace; make one this
                # test owns, seeded with an app shell.
                host_ws = c.new_workspace()
                created.append(host_ws)
                time.sleep(1.0)
                surfaces = c.list_surfaces(host_ws)
                if not surfaces:
                    fail("fresh workspace has no seed surface")
                app_pane = surfaces[0][1]
                c.focus_surface(app_pane)
                c.wait_for_terminal_text(app_pane, timeout_s=15)

                # The second pane's shell lives in the daemon.
                set_enabled(True)
                before = {s for _, s, _ in c.list_surfaces(host_ws)}
                c.new_split("right")
                daemon_pane = wait_for(
                    lambda: next((s for _, s, _ in c.list_surfaces(host_ws) if s not in before), None),
                    15, "the daemon pane to appear",
                )
                c.wait_for_terminal_text(daemon_pane, timeout_s=20)
                c.focus_surface(app_pane)
                time.sleep(1.0)

                kicked = c._call("debug.peer.open_workspace_mirror", {"live": True})
                if not (kicked or {}).get("started"):
                    fail(f"live mirror kick failed: {kicked!r}")

                def both_live():
                    rows = mirror_rows(c)
                    if set(rows) != {hex_id(app_pane), hex_id(daemon_pane)}:
                        return None
                    return rows if all(r.get("relay_liveness") == "live" for r in rows.values()) else None

                rows = wait_for(both_live, 90, "the mirror to map the app pane and the daemon pane")

                app_row = rows[hex_id(app_pane)]
                daemon_row = rows[hex_id(daemon_pane)]
                if base64.b64decode(app_row["attached_surface_id"]).hex() != hex_id(app_pane):
                    fail(f"the app pane attached somewhere else: {app_row!r}")
                if base64.b64decode(daemon_row["attached_surface_id"]).hex() == hex_id(daemon_pane):
                    fail(f"the daemon pane attached the host app's surface id: {daemon_row!r}")
                if daemon_peer not in daemon_row.get("attached_host_key", ""):
                    fail(f"the daemon pane is not attached on {daemon_peer}: {daemon_row!r}")

                marker = f"OWNERPANE_{uuid.uuid4().hex[:8]}"
                mirror_daemon_panel = daemon_row["panel_id"]
                c.send_surface(mirror_daemon_panel, f"echo {marker}\n")
                wait_for(lambda: marker in c.read_terminal_text(daemon_pane), 20,
                         "typed text from the mirror to reach the host's daemon pane")
                wait_for(lambda: c.read_terminal_text(mirror_daemon_panel).count(marker) >= 2, 20,
                         "the echo to show in the mirror's daemon pane")

                mirror_ws = c.peer_mirror_status().get("workspace_id")
                if not mirror_ws:
                    fail("mirror reports no workspace id")
                def pane_count(ws: str) -> int:
                    return len((c._call("pane.list", {"workspace_id": ws}) or {}).get("panes") or [])

                if pane_count(mirror_ws) != pane_count(host_ws):
                    fail(f"mirror has {pane_count(mirror_ws)} panes, host has {pane_count(host_ws)}")
                print("PASS: mirror attached the daemon pane on the session-owner daemon")
            finally:
                # The mirror first, so it does not react to the host closing.
                try:
                    mirror = c.peer_mirror_status().get("workspace_id")
                except termmeshError:
                    mirror = None
                if mirror:
                    created.insert(0, mirror)
                for ws in created:
                    try:
                        c._call("workspace.close", {"workspace_id": ws})
                    except termmeshError as exc:
                        print(f"WARN: closing workspace {ws} failed: {exc}")
    finally:
        defaults_restore(old_setting)
    return 0


if __name__ == "__main__":
    sys.exit(main())
