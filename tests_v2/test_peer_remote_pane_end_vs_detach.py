#!/usr/bin/env python3
"""A remote pane's two ways out: detaching leaves the host shell, ending on
the host removes it.

A pane brought in from a host offers "End Shell on Host…" next to the ordinary
close (⌘W). Closing only takes the pane off this screen; ending asks the host
to terminate the surface. Loopback, like
`test_peer_two_views_close_and_exit.py`: this app is host and viewer, so no
remote fixture is needed.

1. Detach (`debug.peer.end_remote_pane` with `action: "detach"`, what ⌘W
   does). The adopted pane closes; the host surface stays and its shell keeps
   running (same PID).
2. End (`action: "end"`). A second adopted pane of the same host surface is
   opened and ended. The adopted pane closes, the host shell exits, and the
   host surface is gone.

Runner-only: run through `scripts/e2e-remote.sh` on mac-sub, never on a
development host.
"""
from __future__ import annotations

import base64
import os
import re
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


def _wait(predicate, timeout_s: float = 30.0, interval_s: float = 0.3):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        try:
            value = predicate()
        except termmeshError:
            value = None
        if value:
            return value
        time.sleep(interval_s)
    return None


def _text(c, sid: str) -> str | None:
    """The panel's terminal text, or None when the panel no longer exists."""
    try:
        return c.read_terminal_text(sid)
    except termmeshError:
        return None


def _host_uuid(b64: str) -> str:
    return str(uuid.UUID(bytes=base64.b64decode(b64))).upper()


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def _open_adopted(c) -> tuple[str, str]:
    """Open a loopback remote pane; return (panel id, host surface id base64)."""
    # The app clears the previous result on the main thread after the kick
    # returns, so the first polls can still read it: wait for a different one.
    before = c.peer_pane_status().get("last_open_result")
    kicked = c.peer_open_remote_pane()
    if not kicked.get("started"):
        raise termmeshError(f"open_remote_pane did not start: {kicked!r}")

    def result():
        value = c.peer_pane_status().get("last_open_result")
        return value if isinstance(value, dict) and value != before else None

    # The in-app peer server's first ListSurfaces can take tens of seconds.
    opened = _wait(result, 90)
    if not opened or not opened.get("ok"):
        raise termmeshError(f"open_remote_pane failed: {opened!r}")
    panel = str(opened["panel_id"]).upper()
    live = [s for s in c.peer_pane_status().get("pane_sessions") or [] if not s.get("torn_down")]
    if not live:
        raise termmeshError(f"no live pane session after open: {c.peer_pane_status()!r}")
    return panel, live[-1]["surface_id"]


def _adopted_live(c, host_b64: str) -> bool:
    return any(
        s.get("surface_id") == host_b64 and not s.get("torn_down") and s.get("pane_health") == "live"
        for s in c.peer_pane_status().get("pane_sessions") or []
    )


def _echo_pid(c, view: str, observer: str, label: str) -> int | None:
    """Type into `view`, read the answer on `observer`: the host shell's PID."""
    c.send_surface(view, f"echo {label}:$$\n")
    pattern = re.compile(rf"{label}:(\d+)")
    match = _wait(lambda: pattern.search(_text(c, observer) or ""), 15)
    return int(match.group(1)) if match else None


def _end_remote_pane(c, panel: str, action: str) -> None:
    kicked = c._call("debug.peer.end_remote_pane", {"surface_id": panel, "action": action}) or {}
    if not kicked.get("started"):
        raise termmeshError(f"end_remote_pane {action} did not start: {kicked!r}")


def _states(c, host: str, adopted: str) -> str:
    return (
        f"host_exists={_text(c, host) is not None} "
        f"adopted_exists={_text(c, adopted) is not None} "
        f"pane_sessions={c.peer_pane_status().get('pane_sessions')!r}"
    )


def main() -> int:
    token = uuid.uuid4().hex[:6]
    with termmesh() as c:
        home = c.current_workspace()
        source = c.new_surface(panel_type="terminal")
        c.focus_surface(source)
        if not _wait(lambda: (_text(c, source) or "").strip(), 15):
            raise termmeshError(f"surface {source} shell prompt never rendered")

        adopted, host_b64 = _open_adopted(c)
        host = _host_uuid(host_b64)
        if not _wait(lambda: _adopted_live(c, host_b64), 20):
            raise termmeshError(f"adopted view never went live: {c.peer_pane_status()!r}")
        pid = _echo_pid(c, adopted, host, f"D3A{token}")
        if pid is None:
            raise termmeshError(f"host shell never answered its PID through the adopted pane: {_states(c, host, adopted)}")
        print(f"host surface {host} shell pid {pid}; adopted {adopted}")

        # 1. Detach: the pane leaves this screen, the host keeps its shell.
        _end_remote_pane(c, adopted, "detach")
        if not _wait(lambda: _text(c, adopted) is None, 15):
            raise termmeshError(f"detach left the adopted pane open: {_states(c, host, adopted)}")
        # A detach that wrongly reached the host would end the shell within a moment.
        if _wait(lambda: not _pid_alive(pid), 3):
            raise termmeshError(f"detaching ended the host shell {pid}: {_states(c, host, adopted)}")
        again = _echo_pid(c, host, host, f"D3B{token}")
        if again != pid:
            raise termmeshError(
                f"after detach the host surface answered pid {again}, expected {pid}: {_states(c, host, adopted)}"
            )
        print("PASS 1: detach closed the adopted pane and kept the host shell")

        # 2. End on host: a second adopted pane of the same surface, then end it.
        c.select_workspace(home)
        c.focus_surface(source)
        adopted2, second_b64 = _open_adopted(c)
        if second_b64 != host_b64:
            raise termmeshError(
                f"second open attached host surface {_host_uuid(second_b64)}, not {host}; "
                "the loopback picker chose another surface"
            )
        if not _wait(lambda: _adopted_live(c, host_b64), 20):
            raise termmeshError(f"second adopted view never went live: {c.peer_pane_status()!r}")

        _end_remote_pane(c, adopted2, "end")
        if not _wait(lambda: not _pid_alive(pid), 15):
            raise termmeshError(f"ending on the host left shell {pid} running: {_states(c, host, adopted2)}")
        if not _wait(lambda: _text(c, host) is None, 15):
            raise termmeshError(f"the host surface {host} is still open after End: {_states(c, host, adopted2)}")
        if not _wait(lambda: _text(c, adopted2) is None, 15):
            raise termmeshError(f"End left the adopted pane open: {_states(c, host, adopted2)}")
        print("PASS 2: End closed the adopted pane and removed the host surface and its shell")

    print("PASS: detach keeps the host shell; End on host removes it")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
