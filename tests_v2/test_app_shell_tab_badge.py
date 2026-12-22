#!/usr/bin/env python3
"""A tab whose shell ends with the app says so while new terminals run in the daemon.

With terminal.daemonOwnedPanes.enabled on, a daemon shell's tab carries the
chip "Keeps running after quit". A shell the app runs itself carried nothing,
so nothing told the two apart until an update ended it.

With the setting on, a workspace that starts in a command runs it in the app:
its tab must carry the "ends with the app" chip, and a terminal opened next to
it, which the daemon owns, the "keeps running" chip. With the setting off no
tab carries either.
"""
from __future__ import annotations

import os
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
ENDS = {"Ends when the app quits", "앱 종료 시 함께 종료"}
KEEPS = {"Keeps running after quit", "종료 후에도 유지"}


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wait_for(pred, timeout_s: float, what: str):
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        try:
            last = pred()
            if last:
                return last
        except termmeshError as exc:
            last = exc
        time.sleep(0.2)
    fail(f"timed out after {timeout_s}s waiting for {what} (last={last!r})")


def set_enabled(on: bool) -> None:
    subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true" if on else "false"], check=True)


def badge(c, surface: str):
    return (c._call("debug.daemon_fallback_banner", {"surface_id": surface}) or {}).get("tab_badge")


def command_workspace(c) -> tuple:
    ws = str((c._call("workspace.create", {"command": "/bin/cat"}) or {}).get("workspace_id") or "")
    if not ws:
        fail("workspace.create returned no workspace")
    c.select_workspace(ws)
    first = wait_for(lambda: [s for _i, s, _f in c.list_surfaces(ws)] or None, 15, "the command pane")[0]
    return ws, first


def main() -> int:
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    old = r.stdout.strip() if r.returncode == 0 else None
    made = []
    try:
        with termmesh(SOCKET_PATH) as c:
            set_enabled(True)
            ws, app_shell = command_workspace(c)
            made.append(ws)
            wait_for(lambda: badge(c, app_shell) in ENDS, 10, "the app shell's tab to say it ends with the app")
            print(f"OK: app shell tab says {badge(c, app_shell)!r}")

            before = {s for _i, s, _f in c.list_surfaces(ws)}
            c._call("surface.create", {"surface_id": app_shell, "type": "terminal", "focus": False})
            daemon_shell = next(iter(wait_for(
                lambda: ({s for _i, s, _f in c.list_surfaces(ws)} - before) or None, 15, "a daemon terminal"
            )))
            wait_for(lambda: badge(c, daemon_shell) in KEEPS, 20, "the daemon shell's tab to say it keeps running")
            print(f"OK: daemon shell tab says {badge(c, daemon_shell)!r}")
            if badge(c, app_shell) not in ENDS:
                fail(f"the app shell's chip changed to {badge(c, app_shell)!r}")

            set_enabled(False)
            ws_off, plain = command_workspace(c)
            made.append(ws_off)
            time.sleep(1.5)
            if badge(c, plain) is not None:
                fail(f"with the setting off a tab carries {badge(c, plain)!r}")
            print("OK: no chip with the setting off")
    finally:
        try:
            with termmesh(SOCKET_PATH) as c:
                for ws in made:
                    try:
                        c.close_workspace(ws)
                    except termmeshError:
                        pass
        except termmeshError:
            pass
        if old is None:
            subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
        else:
            set_enabled(old == "1")
    print("PASS: a tab says whether its shell ends with the app while the setting is on")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
