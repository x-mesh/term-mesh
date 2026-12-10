#!/usr/bin/env python3
"""Two views of one host shell: closing one keeps the shell, and the shell
ending reaches both.

One Mac can show a host surface twice, as a pane brought into a local
workspace and inside a live mirror of the host workspace. Each view relays on
its own connection. Loopback, like `test_peer_two_views_same_mac_share_smallest_grid.py`:
this app is host and viewer, so no remote fixture is needed.

1. Close one view. The adopted pane is closed; the host shell keeps running
   (same PID, still alive) and the mirror view still relays it.
2. End the shell. A second adopted view of the same host surface is opened,
   then the host shell runs `exit`. Both the adopted view and the mirror view
   must end: the view's panel is gone, or its relay session reports
   `pane_health` `ended` (or `failed`). `reconnecting` does not count: a view
   still retrying the host has not shown the person that the shell ended.

The menu's "Link to Workspace" (`Workspace.linkRemotePane`) has no socket
path, so the two views here come from `debug.peer.open_remote_pane` and
`debug.peer.open_workspace_mirror`; neither is a `.linked` binding.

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
    """The view's terminal text, or None when the panel no longer exists."""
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


def _adopted_health(c, host_b64: str) -> str | None:
    """The adopted view's `pane_health`; None when no session holds the host surface."""
    rows = [s for s in c.peer_pane_status().get("pane_sessions") or [] if s.get("surface_id") == host_b64]
    return rows[-1].get("pane_health") if rows else None


ENDED = ("ended", "failed")


def _adopted_live(c, host_b64: str) -> bool:
    return any(
        s.get("surface_id") == host_b64 and not s.get("torn_down") and s.get("pane_health") == "live"
        for s in c.peer_pane_status().get("pane_sessions") or []
    )


def _mirror_view(c, host_b64: str) -> dict | None:
    panes = c.peer_mirror_status().get("panes") or []
    return next((p for p in panes if p.get("surface_id") == host_b64), None)


def _echo_pid(c, view: str, observer: str, label: str) -> int | None:
    """Type into `view`, read the answer on `observer`: the host shell's PID."""
    c.send_surface(view, f"echo {label}:$$\n")
    pattern = re.compile(rf"{label}:(\d+)")
    match = _wait(lambda: pattern.search(_text(c, observer) or ""), 15)
    return int(match.group(1)) if match else None


def _states(c, host: str, host_b64: str, adopted: str, mirror: str) -> str:
    return (
        f"host_text_tail={(_text(c, host) or '<gone>')[-200:]!r} "
        f"adopted_exists={_text(c, adopted) is not None} "
        f"pane_sessions={c.peer_pane_status().get('pane_sessions')!r} "
        f"mirror_exists={_text(c, mirror) is not None} "
        f"mirror_view={_mirror_view(c, host_b64)!r}"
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
        if not _wait(lambda: (_text(c, adopted) or "").strip(), 20):
            raise termmeshError("adopted view never rendered")

        kicked = c._call("debug.peer.open_workspace_mirror", {"live": True}) or {}
        if not kicked.get("started"):
            raise termmeshError(f"live mirror kick failed: {kicked!r}")
        view = _wait(lambda: (lambda v: v if v and v.get("pane_health") == "live" else None)(
            _mirror_view(c, host_b64)), 90)
        if not view:
            raise termmeshError(f"no live mirror view of host surface {host}: {c.peer_mirror_status()!r}")
        mirror = str(view["panel_id"]).upper()

        pid = _echo_pid(c, host, host, f"L3T3A{token}")
        if pid is None:
            raise termmeshError(f"host shell never answered its PID: {(_text(c, host) or '')[-300:]!r}")
        print(f"host surface {host} shell pid {pid}; adopted {adopted}, mirror {mirror}")

        # 1. Close the adopted view only.
        c.close_surface(adopted)
        if not _wait(lambda: _text(c, adopted) is None, 15):
            raise termmeshError(f"adopted view {adopted} did not close")
        # A close that wrongly reached the host would end the shell within a moment.
        if _wait(lambda: not _pid_alive(pid), 3):
            raise termmeshError(f"closing one view ended the host shell {pid}: {_states(c, host, host_b64, adopted, mirror)}")
        again = _echo_pid(c, mirror, mirror, f"L3T3B{token}")
        if again != pid:
            raise termmeshError(
                f"after closing one view the mirror view answered pid {again}, expected {pid}: "
                f"{_states(c, host, host_b64, adopted, mirror)}"
            )
        print("PASS 1: closing the adopted view kept the host shell and the mirror view")

        # 2. A second adopted view of the same host surface, then end the shell.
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

        # A burst and then a marker right before exit: the marker is the shell's
        # last output, so the host must deliver it before it reports the exit.
        # printf splits it so the typed command line never contains it.
        end_marker = f"L3T3END{token}"
        c.send_surface(host, f"seq 1 3000; printf 'L3T3%s\\n' END{token}; exit\n")
        if not _wait(lambda: not _pid_alive(pid), 15):
            raise termmeshError(f"host shell {pid} did not exit")

        # A view ends only when its panel is gone or it reports ended/failed. A
        # status row that vanished while the panel stays is not an end.
        def adopted_ended() -> bool:
            return _text(c, adopted2) is None or _adopted_health(c, host_b64) in ENDED

        def mirror_ended() -> bool:
            if _text(c, mirror) is None:
                return True
            v = _mirror_view(c, host_b64)
            return v is not None and v.get("pane_health") in ENDED

        ended = _wait(lambda: adopted_ended() and mirror_ended(), 60)
        if not ended:
            raise termmeshError(
                f"the host shell exited but a view did not end within 60s "
                f"(adopted_ended={adopted_ended()} mirror_ended={mirror_ended()}): "
                f"{_states(c, host, host_b64, adopted2, mirror)}"
            )
        adopted_text = _text(c, adopted2)
        if adopted_text is None:
            print("NOTE: the adopted view's panel closed, so its final output was not checked")
        elif end_marker not in adopted_text:
            raise termmeshError(
                f"the adopted view ended without the shell's last line {end_marker!r}: "
                f"tail={adopted_text[-300:]!r}"
            )
        print(f"PASS 2: the shell's exit reached both views: {_states(c, host, host_b64, adopted2, mirror)}")

    print("PASS: one view closes alone; the shell's exit ends both views")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
