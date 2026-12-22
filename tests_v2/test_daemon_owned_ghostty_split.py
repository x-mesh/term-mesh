#!/usr/bin/env python3
"""A split made by Ghostty's own key binding follows terminal.daemonOwnedPanes.enabled.

term-mesh handles Cmd+D itself and opens a daemon shell when the setting is
on. When it does not take the key — the user moved "Split Right" to another
key, a sheet is open, an input method is composing — the key reaches Ghostty,
whose default binding for it is new_split. That action went to
TabManager.newSplit, which opened a shell of the app's own without asking the
setting.

With the setting on and "Split Right" moved to another key, Cmd+D in a
terminal must still open a daemon-owned pane.
"""
from __future__ import annotations

import os
import plistlib
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
SHORTCUT_KEY = "shortcut.splitRight"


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


def surfaces(c, ws: str) -> set:
    return {s for _i, s, _f in c.list_surfaces(ws)}


def daemon_owned(c, surface: str) -> bool:
    return bool((c._call("debug.daemon_fallback_banner", {"surface_id": surface}) or {}).get("daemon_owned"))


def saved_shortcut():
    """The user's own "Split Right" binding, or None when it is the default."""
    # Not `defaults export`: it writes XML and fails on a domain that has a key
    # with a null character in it.
    prefs = Path.home() / "Library/Preferences" / f"{DEFAULTS_DOMAIN}.plist"
    if not prefs.exists():
        return None
    return plistlib.loads(prefs.read_bytes()).get(SHORTCUT_KEY)


def main() -> int:
    old_shortcut = saved_shortcut()
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    old = r.stdout.strip() if r.returncode == 0 else None
    ws = None
    moved = False
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
        with termmesh(SOCKET_PATH) as c:
            c.activate_app()
            ws = c.new_workspace()
            first = wait_for(lambda: sorted(surfaces(c, ws)) or None, 15, "the first pane")[0]
            c.wait_for_terminal_text(first, timeout_s=15)
            c.focus_surface(first)

            c.set_shortcut("split_right", "cmd+ctrl+opt+9")
            moved = True
            before = surfaces(c, ws)
            c.simulate_shortcut("cmd+d")
            made = wait_for(lambda: (surfaces(c, ws) - before) or None, 15, "Cmd+D to split through Ghostty")
            if len(made) != 1:
                fail(f"Cmd+D made {len(made)} panes")
            pane = next(iter(made))
            wait_for(lambda: daemon_owned(c, pane), 20, "the Ghostty split to be daemon-owned")
    finally:
        try:
            with termmesh(SOCKET_PATH) as c:
                if moved:
                    c.set_shortcut("split_right", "clear")
                    if old_shortcut is not None:
                        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, SHORTCUT_KEY, "-data",
                                        old_shortcut.hex()], check=True)
                if ws is not None:
                    try:
                        c.close_workspace(ws)
                    except termmeshError:
                        pass
        except termmeshError:
            pass
        if old is None:
            subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
        else:
            subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool",
                            "true" if old == "1" else "false"], check=True)
    print("PASS: a split made by Ghostty's key binding is daemon-owned with the setting on")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
