#!/usr/bin/env python3
"""A split of a daemon-owned pane starts in the directory its shell is in now.

Before, the app learned a daemon-owned shell's directory only when the pane
took focus or attached. A split right after `cd` in that pane started in the
old directory.

With terminal.daemonOwnedPanes.enabled on, the test opens a daemon-owned pane,
changes its shell to a new directory, splits the pane at once without moving
focus, and asks the new pane's shell for its directory. It does this twice,
with a different directory each time, and once more with a new tab.
"""

import os
import re
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DEFAULTS_DOMAIN = os.environ.get("TERMMESH_DEFAULTS_DOMAIN", "com.termmesh.app.debug")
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


def set_enabled(on: bool) -> None:
    subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true" if on else "false"], check=True)


def defaults_read():
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def defaults_restore(old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    else:
        set_enabled(old == "1")


def pane_state(c, sid: str) -> dict:
    return c._call("debug.daemon_fallback_banner", {"surface_id": sid}) or {}


def ask(c, ws: str, sid: str, command: str, timeout_s: float = 30) -> dict:
    """Run `command` in the shell, which prints KEY=value lines, and return
    them once its end marker shows."""
    token = uuid.uuid4().hex[:8]
    target = {"workspace_id": ws, "surface_id": sid}
    # The marker shows only once expanded, so the echoed command never ends
    # the wait; the last value of each key is the output, after the command.
    c._call_surface("surface.send_text", dict(target, text=f"{command}; echo END{token}=$((40+2))\n"))
    end = re.compile(rf"^END{token}=42$", re.MULTILINE)

    def answered():
        text = c.read_terminal_text(sid)
        match = end.search(text)
        if not match:
            return None
        return dict(re.findall(r"^(\w+)=(.*)$", text[:match.start()], re.MULTILINE)) or None
    return wait_for(answered, timeout_s, f"the shell in {sid} to answer")


def new_shell_starts_in(c, ws: str, sid: str, directory: str, method: str = "surface.split") -> None:
    moved = ask(c, ws, sid, f"cd {directory} && echo HERE=$(pwd -P)")
    if moved.get("HERE") != directory:
        fail(f"cd {directory} did not take in the source pane: {moved}")
    before = {s for _i, s, _f in c.list_surfaces(ws)}
    where = {"direction": "right"} if method == "surface.split" else {"type": "terminal"}
    c._call(method, {"surface_id": sid, "focus": False, **where})
    new = wait_for(lambda: [s for _i, s, _f in c.list_surfaces(ws) if s not in before], 15, "the new pane")[0]
    try:
        wait_for(lambda: pane_state(c, new).get("daemon_owned"), 30, "the new pane to be daemon-owned")
        answer = ask(c, ws, new, "echo DIR=$(pwd -P)", timeout_s=45)
    finally:
        c._call("surface.close", {"surface_id": new, "force": True})
    print(f"cd {directory} -> {method} pane in {answer.get('DIR')!r}")
    if answer.get("DIR") != directory:
        fail(f"the {method} pane started in {answer.get('DIR')!r}, not {directory}")


def main() -> int:
    old_setting = defaults_read()
    ws = None
    first_dir = os.path.realpath(tempfile.mkdtemp(prefix="tm-split-cwd-a-"))
    second_dir = os.path.realpath(tempfile.mkdtemp(prefix="tm-split-cwd-b-"))
    try:
        set_enabled(True)
        with termmesh(SOCKET_PATH) as c:
            ws = c.new_workspace()
            first = c.list_surfaces(ws)[0][1]
            c.wait_for_terminal_text(first, timeout_s=15)
            before = {s for _i, s, _f in c.list_surfaces(ws)}
            c._call("surface.create", {"surface_id": first, "type": "terminal", "focus": True})
            sid = wait_for(lambda: [s for _i, s, _f in c.list_surfaces(ws) if s not in before], 15, "the new pane")[0]
            wait_for(lambda: pane_state(c, sid).get("pty_delivery"), 30, "the pane to attach to its daemon shell")

            new_shell_starts_in(c, ws, sid, first_dir)
            new_shell_starts_in(c, ws, sid, second_dir)
            new_shell_starts_in(c, ws, sid, first_dir, method="surface.create")

            c.close_workspace(ws)
            ws = None
    finally:
        if ws is not None:
            try:
                with termmesh(SOCKET_PATH) as c:
                    c.close_workspace(ws)
            except termmeshError:
                pass
        defaults_restore(old_setting)
        for d in (first_dir, second_dir):
            try:
                os.rmdir(d)
            except OSError:
                pass
    print("PASS: a split and a tab next to a daemon-owned pane start where its shell just went")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
