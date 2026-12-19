#!/usr/bin/env python3
"""A selected daemon tab gets a new shell in its own tab once the daemon restarts.

The host serves a pane under one of its tabs. When the selected tab was a
daemon tab whose shell ended with an earlier daemon, the whole pane left the
layout, live tabs included, and a viewer lost that pane. The host now starts a
new shell in that tab, so the pane keeps its tabs and its selection.

Asserted, on a workspace A | B where pane B holds an app tab and a selected
daemon tab D:
- after the daemon is killed and restarted, one new daemon-owned surface D'
  replaces D in pane B, which still holds two tabs with D' selected;
- the live mirror reaches layout_recovery "ready" with no missing pane, maps
  A and pane B under D', and no longer maps D.

Loopback: the app mirrors its own workspace through the in-app peer server.
"""
from __future__ import annotations

import base64
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_peer_mirror_drops_daemon_pane_gone_after_restart import (
    DAEMON_SOCKET,
    SOCKET_PATH,
    daemon_pids,
    defaults_read,
    defaults_restore,
    fail,
    hex_id,
    new_surface,
    set_enabled,
    start_daemon,
    wait_for,
    wait_for_new_shell,
)


def main() -> int:
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    default_daemon = os.path.join(os.environ.get("TMPDIR", "/tmp"), "term-meshd.sock")
    if os.path.realpath(DAEMON_SOCKET) == os.path.realpath(default_daemon):
        fail("refusing to kill the production daemon: TERMMESH_DAEMON_UNIX_PATH is the default socket")
    old_setting = defaults_read()
    try:
        set_enabled(False)
        with termmesh(SOCKET_PATH) as c:
            created: list[str] = []
            replacement: subprocess.Popen | None = None
            try:
                host_ws = c.new_workspace()
                created.append(host_ws)
                time.sleep(1.0)
                surfaces = c.list_surfaces(host_ws)
                if not surfaces:
                    fail("fresh workspace has no seed surface")
                pane_a = surfaces[0][1]
                c.focus_surface(pane_a)
                c.wait_for_terminal_text(pane_a, timeout_s=15)

                tab_b = new_surface(c, host_ws, {pane_a}, "right", "app pane B")
                c.wait_for_terminal_text(tab_b, timeout_s=15)
                c.focus_surface(tab_b)
                pane_b = next((pid for _, pid, _, focused in c.list_panes() if focused), None)
                if not pane_b:
                    fail("no focused pane after focusing B")

                set_enabled(True)
                tab_d = c.new_surface(pane=pane_b)
                c.wait_for_terminal_text(tab_d, timeout_s=20)
                c.focus_surface(tab_d)

                # Opening the mirror selects its workspace, so the host's
                # workspace has to be named.
                def tabs_in_b() -> list[dict]:
                    reply = c._call("pane.surfaces", {"pane_id": pane_b, "workspace_id": host_ws}) or {}
                    return list(reply.get("surfaces") or [])

                def selected_in_b() -> str | None:
                    return next((str(t.get("id")) for t in tabs_in_b() if t.get("selected")), None)

                wait_for(lambda: selected_in_b() == tab_d, 10, "D to be pane B's selected tab")
                tabs = {str(t.get("id")) for t in tabs_in_b()}
                if tabs != {tab_b, tab_d}:
                    fail(f"pane B should hold B and D, holds {tabs}")
                time.sleep(1.0)

                kicked = c._call("debug.peer.open_workspace_mirror", {"live": True})
                if not (kicked or {}).get("started"):
                    fail(f"live mirror kick failed: {kicked!r}")

                def mapped() -> set[str]:
                    return {
                        base64.b64decode(p["surface_id"]).hex()
                        for p in c.peer_mirror_status().get("panes") or []
                    }

                wait_for(lambda: {hex_id(pane_a), hex_id(tab_d)} <= mapped(), 90,
                         "the mirror to map A and pane B under D")

                before = daemon_pids()
                if len(before) != 1:
                    fail(f"expected one daemon on {DAEMON_SOCKET}, found {sorted(before)}")
                old_pid = next(iter(before))
                image = subprocess.run(
                    ["ps", "-o", "comm=", "-p", str(old_pid)], capture_output=True, text=True
                ).stdout.strip()
                if not image or not os.path.exists(image):
                    fail(f"cannot read the image of daemon pid {old_pid}: {image!r}")
                os.kill(old_pid, signal.SIGKILL)
                wait_for(lambda: not daemon_pids(), 15, "the killed daemon to exit")
                replacement = start_daemon(image)
                wait_for(
                    lambda: (lambda now: len(now) == 1 and not (now & before))(daemon_pids()),
                    30, "the replacement daemon to listen",
                )

                tab_d2 = wait_for_new_shell(
                    c, host_ws, tab_d, {pane_a, tab_b, tab_d},
                    "a new daemon shell to take D's tab",
                )
                tabs = {str(t.get("id")) for t in tabs_in_b()}
                if tabs != {tab_b, tab_d2}:
                    fail(f"pane B should hold B and D', holds {tabs}")
                if selected_in_b() != tab_d2:
                    fail(f"pane B should keep D's tab selected as D', selects {selected_in_b()}")

                def settled():
                    status = c.peer_mirror_status()
                    recovery = status.get("layout_recovery") or {}
                    if recovery.get("state") != "ready" or recovery.get("missing_pane_count"):
                        return None
                    now = mapped()
                    if {hex_id(pane_a), hex_id(tab_d2)} <= now and hex_id(tab_d) not in now:
                        return status
                    return None

                wait_for(settled, 45, "the mirror to settle ready on A and pane B under D'")
                print("PASS: the selected daemon tab got a new shell in its own tab, and the mirror settled")
            finally:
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
                if replacement is not None and replacement.poll() is None:
                    replacement.kill()
                    replacement.wait(timeout=10)
    finally:
        defaults_restore(old_setting)
    return 0


if __name__ == "__main__":
    sys.exit(main())
