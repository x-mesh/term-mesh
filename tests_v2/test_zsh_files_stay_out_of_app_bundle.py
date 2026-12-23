#!/usr/bin/env python3
"""A pane's zsh keeps its history and completion dump out of the app bundle.

The app starts zsh with ZDOTDIR set to a directory inside its bundle, so that
the shell integration loads. /etc/zshrc then put HISTFILE there, and completion
setups wrote their dump there. Both broke the bundle's code signature, and an
update deleted the commands typed in those panes.

The test opens a shell the app runs and a shell the daemon runs. In both,
HISTFILE and ZDOTDIR must point outside the bundle, the shell integration must
still be loaded, and no file may appear in the bundle's directory.
"""

import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_daemon_owned_shell_integration import (
    DAEMON_ID,
    SOCKET_PATH,
    ask,
    defaults_read,
    defaults_restore,
    fail,
    set_enabled,
)


def check_shell(c, daemon_owned: bool) -> None:
    label = "daemon shell" if daemon_owned else "app shell"
    set_enabled(daemon_owned)
    started = time.time()
    ws = c.new_workspace()
    try:
        first = c.list_surfaces(ws)[0][1]
        c.wait_for_terminal_text(first, timeout_s=15)
        before = {s for _i, s, _f in c.list_surfaces(ws)}
        c._call("surface.create", {"surface_id": first, "type": "terminal", "focus": True})
        sid = next(s for _i, s, _f in c.list_surfaces(ws) if s not in before)
        answer = ask(c, ws, sid, (
            "echo SID=$TERMMESH_SURFACE_ID; echo DIR=$TERMMESH_SHELL_INTEGRATION_DIR; "
            "echo HIST=$HISTFILE; echo ZDOT=${ZDOTDIR-unset}; "
            "echo HOOK=$(type _termmesh_send >/dev/null 2>&1 && echo loaded); fc -W"
        ))
        print(f"{label}: {answer}")
        if bool(DAEMON_ID.match(answer.get("SID", ""))) != daemon_owned:
            fail(f"{label}: the pane has the other kind of shell: {answer}")
        bundle_dir = answer.get("DIR", "")
        if not os.path.isdir(bundle_dir):
            fail(f"{label}: no shell integration directory: {answer}")
        if answer.get("HOOK") != "loaded":
            fail(f"{label}: the shell integration is not loaded: {answer}")
        for key in ("HIST", "ZDOT"):
            if not answer.get(key) or answer[key].startswith(bundle_dir):
                fail(f"{label}: {key} is empty or inside the app bundle: {answer}")
        # A build reuses its bundle, so an older run may have left files there.
        written = [e.name for e in os.scandir(bundle_dir) if e.stat().st_mtime >= started]
        if written:
            fail(f"{label}: the shell wrote {written} in {bundle_dir}")
    finally:
        c.close_workspace(ws)


def main() -> int:
    old_setting = defaults_read()
    try:
        with termmesh(SOCKET_PATH) as c:
            for daemon_owned in (False, True):
                check_shell(c, daemon_owned)
    finally:
        defaults_restore(old_setting)
    print("PASS: zsh in app and daemon panes writes nothing into the app bundle")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
