#!/usr/bin/env python3
"""Scrolling up past the top of a relay pane from an app host.

An app host (this app's own peer server) sends a GridSnapshot only when its
outbound queue overflows. The viewer then clears the pane's local scrollback
and turns on scrollback browsing, which asks the host for older rows with
ScrollbackRequest. The app host used to drop that request, so the first wheel
step showed nothing and every later step waited for a reply that never came.

This test makes the app host overflow and scrolls up twice at the top of the
local scrollback: each step must show older rows, and one step down must show
the first window again. It then scrolls up until a step changes nothing, which
must be more than 5,000 rows back (an app host serves up to 10,000). Typing
then leaves the browse: the live screen must come back without the rows it
had already shown being written into the scrollback a second time. A daemon-owned pane, whose
host has always answered, runs the same steps as a control, except the climb
to the oldest row.

Loopback: this app is host and viewer. The relay suite's scrollback group
(`scripts/e2e-relay-suite.sh --groups scrollback`) runs it with
TERMMESH_E2E_PEER_SERVER_WRITE_DELAY_MS=1000 so the host queue overflows;
without that variable the test skips.

Runner-only: run through `scripts/e2e-remote.sh` on mac-sub, never on a
development host.
"""
from __future__ import annotations

import base64
import json
import os
import re
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

PEER_LOG = Path("/tmp/term-mesh-peer-server.log")
LINES = 300000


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


def _grid(c, sid: str) -> str:
    out = c._call("debug.peer.read_grid", {"surface_id": sid}) or {}
    if not out.get("ok", True) or "grid_text" not in out:
        raise termmeshError(f"read_grid failed: {out!r}")
    return out["grid_text"]


def _numbers(text: str) -> list[int]:
    return [int(m) for m in re.findall(r"^\s*(\d+)\s*$", text, re.MULTILINE)]


def _settled_grid(c, sid: str, marker: str, timeout_s: float) -> str:
    """The pane's grid once it shows marker and stops changing."""
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        grid = _grid(c, sid)
        if marker in grid and grid == last:
            return grid
        last = grid
        time.sleep(0.5)
    raise termmeshError(f"{sid} never settled on {marker!r}: {last!r}")


def _wheel(c, pane: str, up: bool) -> dict:
    return c._call("debug.peer.browse_wheel", {"surface_id": pane, "up": up, "at_local_top": True}) or {}


def _changed_from(c, pane: str, grid: str | None, timeout_s: float = 5) -> str | None:
    if grid is None:
        return None
    return _wait(lambda: (lambda g: g if g != grid else None)(_grid(c, pane)), timeout_s)


def _repeated_numbers(c, pane: str) -> list[int]:
    """Numbers seq printed once that the pane now shows twice, scrollback included."""
    out = c._call("debug.peer.read_grid", {"surface_id": pane, "vt_rows": 3000}) or {}
    text = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", out.get("grid_vt") or "")
    seen: dict[int, int] = {}
    for n in _numbers(text):
        seen[n] = seen.get(n, 0) + 1
    return sorted(n for n, count in seen.items() if count > 1)[:5]


def _browse(c, pane: str, to_top: bool) -> dict:
    """Scroll up twice at the top of the local scrollback, one step back down,
    optionally on up to the host's oldest row, then type to leave the browse."""
    live = _settled_grid(c, pane, "BROWSE-END", 120)
    newest = max(_numbers(live), default=0)
    first = _wheel(c, pane, True)
    window1 = _changed_from(c, pane, live)
    second = _wheel(c, pane, True)
    window2 = _changed_from(c, pane, window1)
    newest1 = max(_numbers(window1 or ""), default=None)
    newest2 = max(_numbers(window2 or ""), default=None)
    _wheel(c, pane, False)
    back = _changed_from(c, pane, window2)
    newest_back = max(_numbers(back or ""), default=None)
    # Keep going up until a step changes nothing: the host's oldest row.
    step_ms: list[float] = []
    window = back
    while to_top and window is not None and len(step_ms) < 300:
        started = time.monotonic()
        _wheel(c, pane, True)
        moved = _changed_from(c, pane, window, 2)
        if moved is None:
            break
        step_ms.append((time.monotonic() - started) * 1000)
        window = moved
    newest_top = max(_numbers(window or ""), default=None)
    # Typing leaves the browse first (an offset-0 render), then the key goes
    # through: Ctrl-U on the empty prompt changes nothing on the live screen.
    c.send_surface(pane, "\x15")
    returned = _wait(lambda: "BROWSE-END" in _grid(c, pane), 5) is not None
    step_ms.sort()
    result = {
        "first_wheel": first,
        "second_wheel": second,
        "newest_live": newest,
        "newest_window1": newest1,
        "newest_window2": newest2,
        "newest_after_down": newest_back,
        "older_rows_shown": newest1 is not None and newest1 < newest,
        "second_step_older": newest1 is not None and newest2 is not None and newest2 < newest1,
        "down_step_returns": newest_back is not None and newest_back == newest1,
        "returned_to_live": returned,
        "repeated_after_return": _repeated_numbers(c, pane) if returned else None,
    }
    if to_top:
        result.update({
            "newest_top": newest_top,
            "steps_to_top": len(step_ms),
            "step_ms_p50": round(step_ms[len(step_ms) // 2], 1) if step_ms else None,
            "step_ms_max": round(step_ms[-1], 1) if step_ms else None,
            "reached_deep_history": newest_top is not None and newest_top < newest - 5000,
        })
    return result


def _browse_failures(result: dict) -> list[str]:
    checks = ("older_rows_shown", "second_step_older", "down_step_returns", "reached_deep_history", "returned_to_live")
    failures = [name for name in checks if name in result and not result[name]]
    if result["repeated_after_return"]:
        failures.append("repeated_after_return")
    return failures


def _session_row(c, host_b64: str) -> dict:
    for row in c.peer_pane_status().get("pane_sessions") or []:
        if row.get("surface_id") == host_b64 and not row.get("torn_down"):
            return row
    return {}


def _daemon_control(c) -> dict:
    """The same steps on a daemon-owned pane, whose host answers browse."""
    domain, key = "com.termmesh.app.debug", "terminal.daemonOwnedPanes.enabled"
    old = subprocess.run(["defaults", "read", domain, key], capture_output=True, text=True)
    before_rows = {r.get("surface_id") for r in c.peer_pane_status().get("pane_sessions") or []}
    subprocess.run(["defaults", "write", domain, key, "-bool", "true"], check=True)
    try:
        pane = c.new_surface(panel_type="terminal")
        row = _wait(lambda: next((r for r in c.peer_pane_status().get("pane_sessions") or []
                                  if r.get("surface_id") not in before_rows and not r.get("torn_down")
                                  and r.get("pane_health") == "live"), None), 30)
        if not row:
            raise termmeshError(f"no daemon-owned relay session for {pane}: {c.peer_pane_status()!r}")
        if not _wait(lambda: (_text(c, pane) or "").strip(), 15):
            raise termmeshError(f"daemon pane {pane} shell prompt never rendered")
        c.send_surface(pane, f"seq 1 {LINES // 10}; printf 'BROWSE-%s\\n' END\n")
        result = _browse(c, pane, to_top=False)
        result["pty_delivery"] = row.get("pty_delivery")
        return result
    finally:
        if old.returncode == 0:
            subprocess.run(["defaults", "write", domain, key, "-bool", "true" if old.stdout.strip() == "1" else "false"])
        else:
            subprocess.run(["defaults", "delete", domain, key], capture_output=True)


def main() -> int:
    if not os.environ.get("TERMMESH_E2E_PEER_SERVER_WRITE_DELAY_MS"):
        print("SKIP: needs TERMMESH_E2E_PEER_SERVER_WRITE_DELAY_MS to make the app host overflow")
        return 0
    with termmesh() as c:
        source = c.new_surface(panel_type="terminal")
        c.focus_surface(source)
        if not _wait(lambda: (_text(c, source) or "").strip(), 15):
            raise termmeshError(f"surface {source} shell prompt never rendered")
        log_start = PEER_LOG.stat().st_size if PEER_LOG.exists() else 0

        adopted, host_b64 = _open_adopted(c)
        host = _host_uuid(host_b64)
        if not _wait(lambda: _adopted_live(c, host_b64), 20):
            raise termmeshError(f"adopted view never went live: {c.peer_pane_status()!r}")

        c.send_surface(host, f"seq 1 {LINES}; printf 'BROWSE-%s\\n' END\n")
        _settled_grid(c, adopted, "BROWSE-END", 120)
        log = PEER_LOG.read_bytes()[log_start:] if PEER_LOG.exists() else b""
        heals = log.count(b"snapshot-heal")
        app_host = _browse(c, adopted, to_top=True)
        app_host["snapshot_heals"] = heals
        app_host["pty_delivery"] = _session_row(c, host_b64).get("pty_delivery")
        control = _daemon_control(c)
        receipt = {"app_host": app_host, "daemon_host": control}
        print(json.dumps(receipt))
        if heals == 0:
            raise termmeshError(f"precondition not met: the app host sent no GridSnapshot: {receipt}")
        if _browse_failures(control):
            raise termmeshError(f"control failed on a daemon host: {_browse_failures(control)}: {receipt}")
        if _browse_failures(app_host):
            raise termmeshError(f"scrollback browse failed on the app host: {_browse_failures(app_host)}: {receipt}")
    print("PASS: an app host answered a scrollback browse after its GridSnapshot")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
