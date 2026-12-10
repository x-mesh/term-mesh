#!/usr/bin/env python3
"""A relay pane whose remote shell exits says so, and stays.

Loopback, like `test_peer_two_views_close_and_exit.py`: this app is host and
viewer, so no remote fixture is needed. A pane brought into a local workspace
(`debug.peer.open_remote_pane`) relays a host shell. The host shell prints a
marker and runs `exit`. The host reports `SurfaceExited`, and the relay pane
must then:

- report `pane_health` `ended`, the host's `surface_exit`, and an
  `ended_notice` in `debug.peer.pane_status`. This app host runs shells under
  `login`, which hides their status, so it reports the code as unknown and
  the notice reads "Remote shell exited", with no code;
- show that notice as its banner, with Close Pane and no Reconnect;
- stay open with the shell's last output, so it can still be read: the pane
  is not closed for the person.

`reconnecting` does not count as ended: a pane still retrying has not told the
person that the shell is gone.

Runner-only: run through `scripts/e2e-remote.sh` on mac-sub, never on a
development host.
"""
from __future__ import annotations

import base64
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
    """The pane's terminal text, or None when the panel no longer exists."""
    try:
        return c.read_terminal_text(sid)
    except termmeshError:
        return None


def _row(c, host_b64: str) -> dict | None:
    rows = [s for s in c.peer_pane_status().get("pane_sessions") or [] if s.get("surface_id") == host_b64]
    return rows[-1] if rows else None


def main() -> int:
    token = uuid.uuid4().hex[:6]
    with termmesh() as c:
        source = c.new_surface(panel_type="terminal")
        c.focus_surface(source)
        if not _wait(lambda: (_text(c, source) or "").strip(), 15):
            raise termmeshError(f"surface {source} shell prompt never rendered")

        kicked = c.peer_open_remote_pane()
        if not kicked.get("started"):
            raise termmeshError(f"open_remote_pane did not start: {kicked!r}")

        def opened():
            value = c.peer_pane_status().get("last_open_result")
            return value if isinstance(value, dict) else None

        # The in-app peer server's first ListSurfaces can take tens of seconds.
        result = _wait(opened, 90)
        if not result or not result.get("ok"):
            raise termmeshError(f"open_remote_pane failed: {result!r}")
        relay = str(result["panel_id"]).upper()
        live = [s for s in c.peer_pane_status().get("pane_sessions") or [] if not s.get("torn_down")]
        if not live:
            raise termmeshError(f"no live pane session after open: {c.peer_pane_status()!r}")
        host_b64 = live[-1]["surface_id"]
        host = str(uuid.UUID(bytes=base64.b64decode(host_b64))).upper()
        if not _wait(lambda: (_row(c, host_b64) or {}).get("pane_health") == "live", 20):
            raise termmeshError(f"the relay pane never went live: {_row(c, host_b64)!r}")
        print(f"relay pane {relay} shows host surface {host}")

        # printf splits the marker so the typed command line never contains it.
        marker = f"ENDED{token}"
        c.send_surface(host, f"printf 'END%s\\n' ED{token}; exit 3\n")

        def ended():
            row = _row(c, host_b64) or {}
            return row if row.get("pane_health") == "ended" and row.get("ended_notice") else None

        row = _wait(ended, 60)
        if not row:
            raise termmeshError(
                f"the host shell exited but the relay pane did not say so within 60s: "
                f"row={_row(c, host_b64)!r} relay_text={(_text(c, relay) or '<gone>')[-300:]!r}"
            )
        exit_info = row.get("surface_exit") or {}
        notice = row["ended_notice"]
        if not exit_info:
            raise termmeshError(f"the pane has a notice but no surface_exit: {row!r}")
        # The host is this Mac app: its shells run under `login`, which hides
        # their status, so it reports the code as unknown and the pane must
        # not claim one ("exit code 0" for an `exit 3` was the old defect).
        if exit_info.get("reason") != "unknown" or exit_info.get("exit_code") != 0:
            raise termmeshError(f"the Mac host should report an unknown code: {exit_info!r}")
        expected = "Remote shell exited"
        if notice != expected:
            raise termmeshError(f"notice {notice!r}, expected {expected!r} for {exit_info!r}")
        banner = row.get("banner") or {}
        if banner.get("text") != expected or banner.get("buttons") != ["Close Pane"]:
            raise termmeshError(
                f"the pane's banner should read {expected!r} with only Close Pane: {banner!r}"
            )
        print(f"PASS 1: the relay pane says {notice!r} with only Close Pane (host reported {exit_info!r})")

        # The pane stays, with the shell's last output, until someone closes it.
        time.sleep(3)
        text = _text(c, relay)
        if text is None:
            raise termmeshError("the relay pane closed itself after its shell exited")
        if marker not in text:
            raise termmeshError(f"the relay pane lost the shell's last line {marker!r}: tail={text[-300:]!r}")
        print("PASS 2: the relay pane stays open with the shell's last output")

        c.close_surface(relay)
        if not _wait(lambda: _text(c, relay) is None, 15):
            raise termmeshError(f"the ended relay pane {relay} did not close on request")
    print("PASS: an exited remote shell is announced on its relay pane, which stays")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
