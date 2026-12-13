#!/usr/bin/env python3
"""Scrolling up past the top of a relay pane's local scrollback continues with older host rows.

On a relay pane the wheel first scrolls the pane's own (local) scrollback.
The real wheel decides from the Ghostty scrollbar whether that view is at its
oldest row; `debug.peer.browse_wheel` without `at_local_top` reads the same
value, so this test drives the decision the wheel makes. The local scrollback
holds the host's last rows, so at its top the browse asks the host only for
rows older than the ones the pane already has, and shows them above (one step
down returns to the local top). When the host has nothing older, the browse
does not start and the next wheel is not swallowed.

Daemon host:
- partway up the local scrollback, an upward step is not taken by the browse;
- at the top of a pane that holds every row, the host has nothing older: the
  screen stays and the next step is left to the local view;
- a second view of the same shell (`debug.peer.link_remote_pane`, a fresh
  attach that starts with only the host's screen) shows, at its local top,
  the host rows right above its oldest local row.

App host (loopback): the host queue overflows (the relay suite's scrollback
group sets TERMMESH_E2E_PEER_SERVER_WRITE_DELAY_MS) and its GridSnapshot
clears the pane's local scrollback. New output then refills it, and at its
top the browse continues with the host rows right above. When the rows that
arrived after the last heal already fill the app host's 10,000-row window,
the host has nothing older and the wheel must leave the screen alone.

`test_peer_app_host_scrollback_browse.py` covers the path with an empty local
scrollback.

Runner-only: run through `scripts/e2e-relay-suite.sh --groups scrollback` on
mac-sub, never on a development host.
"""
from __future__ import annotations

import base64
import hashlib
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import daemon_call, termmesh, termmeshError
from test_peer_app_host_scrollback_browse import (
    PEER_LOG, _adopted_live, _host_uuid, _open_adopted, _text,
)

DEFAULTS_DOMAIN = "com.termmesh.app.debug"
# An untagged Debug app logs here (DebugEventLog.resolveLogPath picks the bundle id).
APP_DEBUG_LOG = Path("/tmp/cmux-debug-com.termmesh.app.debug.log")
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
# The app host serves at most this many rows of history
# (peerScrollbackMaxRows in GhosttyPaneSurfaceProvider.swift).
APP_HOST_ROW_LIMIT = 10_000


def _wait(pred, timeout_s: float, step_s: float = 0.1):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        try:
            value = pred()
        except termmeshError:
            value = None
        if value:
            return value
        time.sleep(step_s)
    return None


def _grid(c, sid: str) -> str:
    out = c._call("debug.peer.read_grid", {"surface_id": sid}) or {}
    if "grid_text" not in out:
        raise termmeshError(f"read_grid failed: {out!r}")
    return out["grid_text"]


def _numbers(text: str) -> list[int]:
    return [int(m) for m in re.findall(r"^\s*(\d+)\s*$", text, re.MULTILINE)]


def _scroll(c, sid: str, action: str | None = None) -> dict:
    params = {"surface_id": sid}
    if action:
        params["action"] = action
    return c._call("debug.terminal.scroll", params) or {}


def _wheel(c, sid: str, up: bool) -> dict:
    # No at_local_top: the command reads the scrollbar as the real wheel does.
    return c._call("debug.peer.browse_wheel", {"surface_id": sid, "up": up}) or {}


def _settled_grid(c, sid: str, marker: str, timeout_s: float) -> str:
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        grid = _grid(c, sid)
        if marker in grid and grid == last:
            return grid
        last = grid
        time.sleep(0.5)
    raise termmeshError(f"{sid} never settled on {marker!r}: {last!r}")


def _at_bottom(state: dict) -> bool:
    bar = state.get("scrollbar") or {}
    return bool(bar) and bar.get("offset", -1) + bar.get("len", 0) >= bar.get("total", 0)


def _to_local_top(c, sid: str) -> tuple[dict, str]:
    _scroll(c, sid, "scroll_to_top")
    top = _wait(lambda: (lambda s: s if s.get("at_local_top") else None)(_scroll(c, sid)), 5)
    if not top:
        raise termmeshError(f"scroll_to_top never reached the local top of {sid}: {_scroll(c, sid)!r}")
    time.sleep(0.3)
    return top, _grid(c, sid)


def _continues(c, sid: str) -> dict:
    """At the local top, one step up must show the host rows right above the
    oldest local row, and one step down must bring the local top back."""
    top, top_grid = _to_local_top(c, sid)
    oldest_local = min(_numbers(top_grid), default=None)
    wheel = _wheel(c, sid, True)
    window = _wait(lambda: (lambda g: g if g != top_grid else None)(_grid(c, sid)), 5)
    # Ghostty reports the scrollbar asynchronously after the view moves.
    after = _wait(lambda: (lambda s: s if _at_bottom(s) else None)(_scroll(c, sid)), 3) or _scroll(c, sid)
    rows = _numbers(window or "")
    window_sha1 = hashlib.sha1(window.encode()).hexdigest() if window else None
    down = _wheel(c, sid, False)
    back = _wait(lambda: (lambda s: s if s.get("at_local_top") else None)(_scroll(c, sid)), 5)
    time.sleep(0.5)
    back_grid = _grid(c, sid)
    return {
        "local_top_rows": wheel.get("local_top_rows"),
        "top_scrollbar": top.get("scrollbar"),
        "oldest_local": oldest_local,
        "wheel": wheel,
        "window_rows": [rows[0], rows[-1]] if rows else None,
        # Whole-screen comparison: a change without numbered rows still counts.
        "screen_changed": window is not None,
        "top_sha1": hashlib.sha1(top_grid.encode()).hexdigest(),
        "window_sha1": window_sha1,
        "view_at_bottom": _at_bottom(after),
        "contiguous": bool(rows) and rows == list(range(rows[0], rows[0] + len(rows))),
        "continues_above": bool(rows) and oldest_local is not None and rows[-1] == oldest_local - 1,
        "down_wheel": down,
        "back_at_local_top": back is not None and back_grid == top_grid,
    }


def _nothing_older_failures(r: dict) -> list[str]:
    """At the local top with nothing older on the host: the step asks the host
    once, the screen stays, and the browse leaves the next step alone."""
    failures = []
    if r["wheel"].get("consumed") is not True:
        failures.append("the step at the local top did not ask the host")
    if r["screen_changed"]:
        failures.append(f"the screen changed (sha1 {r['top_sha1']} -> {r['window_sha1']}, "
                        f"host rows {r['window_rows']})")
    if (r["down_wheel"] or {}).get("consumed") is not False:
        failures.append("the next step was still swallowed")
    if not r["back_at_local_top"]:
        failures.append("the view left the local top")
    return failures


def _app_host_failures(r: dict) -> list[str]:
    """How many rows reach the pane after the last heal varies from run to run
    (the write delay lasts only the app's first seconds, and a heal can come
    early). When the pane already holds the app host's whole window, the host
    has nothing older and the wheel must say so."""
    if (r["local_top_rows"] or 0) >= APP_HOST_ROW_LIMIT:
        return [f"app host (local {r['local_top_rows']} rows, nothing older): {f}"
                for f in _nothing_older_failures(r)]
    return [f"app host: {f}" for f in _continue_failures(r)]


def _continue_failures(r: dict) -> list[str]:
    failures = []
    if r["wheel"].get("consumed") is not True or not r["local_top_rows"]:
        failures.append("the step at the local top did not ask the host with the local row count")
    for key in ("view_at_bottom", "contiguous", "continues_above", "back_at_local_top"):
        if not r[key]:
            failures.append(key)
    return failures


def _duplicate_rows(c, sid: str) -> int:
    """Numbered rows the pane holds more than once, scrollback included."""
    bar = _scroll(c, sid).get("scrollbar") or {}
    out = c._call("debug.peer.read_grid", {"surface_id": sid, "vt_rows": int(bar.get("total", 0)) + 10}) or {}
    rows = _numbers(re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", out.get("grid_vt") or ""))
    return len(rows) - len(set(rows))


def _app_host(c) -> dict:
    source = c.new_surface(panel_type="terminal")
    c.focus_surface(source)
    if not _wait(lambda: (_text(c, source) or "").strip(), 15):
        raise termmeshError(f"surface {source} shell prompt never rendered")
    log_start = PEER_LOG.stat().st_size if PEER_LOG.exists() else 0
    adopted, host_b64 = _open_adopted(c)
    host = _host_uuid(host_b64)
    if not _wait(lambda: _adopted_live(c, host_b64), 20):
        raise termmeshError(f"adopted view never went live: {c.peer_pane_status()!r}")
    c.send_surface(host, "seq 1 300000; printf 'LT-%s\\n' A\n")
    _settled_grid(c, adopted, "LT-A", 120)
    log = PEER_LOG.read_bytes()[log_start:] if PEER_LOG.exists() else b""
    heals = log.count(b"snapshot-heal")
    after_heal = _scroll(c, adopted).get("scrollbar")
    # New output refills the local scrollback above which the browse continues.
    c.send_surface(host, "seq 900001 900400; printf 'LT-%s\\n' B\n")
    _settled_grid(c, adopted, "LT-B", 60)
    _scroll(c, adopted, "scroll_to_bottom")
    duplicates = _duplicate_rows(c, adopted)
    result = _continues(c, adopted)
    result.update({"snapshot_heals": heals, "scrollbar_after_heal": after_heal,
                   "local_duplicate_rows": duplicates})
    c.send_surface(adopted, "\x15")
    return result


def _log_size(path: Path) -> int:
    return path.stat().st_size if path.exists() else 0


def _full_pane_evidence(c, pane: str, row: dict, top_grid: str, first_grid: str, log_start: int) -> dict:
    """What the host and the pane hold when a pane that should hold every row
    still finds older rows on the host. Collected only on that failure: one
    run in many has shown the pane 48 rows short, and the cause is open."""
    surface_id = row.get("surface_id")
    host_id = base64.b64decode(surface_id).hex() if surface_id else None
    host = None
    try:
        rows = daemon_call("peer.surface_memory", {})
        rows = rows.get("surfaces", rows) if isinstance(rows, dict) else rows
        host = next((r for r in rows or [] if r.get("surface_id") == host_id), rows)
    except termmeshError as exc:
        host = f"peer.surface_memory failed: {exc}"
    bar = _scroll(c, pane).get("scrollbar") or {}
    local = c._call("debug.peer.read_grid", {"surface_id": pane, "vt_rows": int(bar.get("total", 0)) + 10}) or {}
    local_rows = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", local.get("grid_vt") or "").splitlines()
    top = top_grid.splitlines()[:8]
    log = APP_DEBUG_LOG.read_bytes()[log_start:] if APP_DEBUG_LOG.exists() else b""
    relay = [l.decode(errors="replace")[:240] for l in log.splitlines()
             if b"peer.relay." in l and b"backpressure" not in l]
    status = next((r for r in c.peer_pane_status().get("pane_sessions") or []
                   if r.get("surface_id") == surface_id), None)
    return {
        "local_scrollbar": bar,
        "local_vt_rows": len(local_rows),
        "local_top_lines": top,
        "local_top_sha1": hashlib.sha1("\n".join(top).encode()).hexdigest(),
        "local_first_lines": local_rows[:8],
        "host_surface_memory": host,
        "host_rows_above_local_top": first_grid.splitlines()[:8],
        "daemon_scrollback_rows_env": os.environ.get("TERMMESH_PEER_SCROLLBACK_ROWS", "unset (default 10000)"),
        "pane_status": status,
        "relay_log": relay[-40:],
        "relay_log_path": str(APP_DEBUG_LOG),
    }


def _daemon_host(c) -> dict:
    before = {r.get("surface_id") for r in c.peer_pane_status().get("pane_sessions") or []}
    log_start = _log_size(APP_DEBUG_LOG)
    workspace = c.current_workspace()
    pane = c.new_surface(panel_type="terminal")
    row = _wait(lambda: next((r for r in c.peer_pane_status().get("pane_sessions") or []
                              if r.get("surface_id") not in before and not r.get("torn_down")
                              and r.get("pane_health") == "live"), None), 30)
    if not row:
        raise termmeshError(f"no daemon-owned relay session for {pane}: {c.peer_pane_status()!r}")
    if not _wait(lambda: (_text(c, pane) or "").strip(), 15):
        raise termmeshError(f"daemon pane {pane} shell prompt never rendered")
    c.send_surface(pane, "seq 1 3000; printf 'LT-%s\\n' A\n")
    _settled_grid(c, pane, "LT-A", 60)

    # Partway up the local scrollback the wheel stays local.
    _scroll(c, pane, "scroll_page_up")
    mid = _wait(lambda: (lambda s: s if (s.get("scrollbar") or {}).get("offset", 0) > 0
                         and not s.get("at_local_top") else None)(_scroll(c, pane)), 5)
    if not mid:
        raise termmeshError(f"one page up never left the local bottom: {_scroll(c, pane)!r}")
    mid_grid = _grid(c, pane)
    mid_wheel = _wheel(c, pane, True)
    time.sleep(1)
    mid_unchanged = _grid(c, pane) == mid_grid

    # This pane holds every row the host has: nothing older to show.
    top, top_grid = _to_local_top(c, pane)
    first = _wheel(c, pane, True)
    time.sleep(1.5)
    first_grid = _grid(c, pane)
    stays = first_grid == top_grid and _scroll(c, pane).get("at_local_top") is True
    second = _wheel(c, pane, True)
    evidence = None
    if not stays or second.get("consumed") is not False:
        evidence = _full_pane_evidence(c, pane, row, top_grid, first_grid, log_start)
    _scroll(c, pane, "scroll_to_bottom")

    # A fresh second view holds only the host's screen; new output refills it.
    # Its workspace is selected so the view has a Ghostty surface to read.
    target = c.new_workspace(select=True)
    linked = (c._call("debug.peer.link_remote_pane", {
        "workspace_id": workspace, "surface_id": pane, "target_workspace_id": target,
    }) or {}).get("surface_id")
    if not linked:
        raise termmeshError("link_remote_pane returned no surface_id")
    if not _wait(lambda: _grid(c, linked), 20):
        raise termmeshError(f"linked view {linked} never got a surface to read")
    _settled_grid(c, linked, "LT-A", 30)
    c.send_surface(linked, "seq 5001 5300; printf 'LT-%s\\n' B\n")
    _settled_grid(c, linked, "LT-B", 30)
    continued = _continues(c, linked)
    c.send_surface(linked, "\x15")
    return {
        "mid_scrollbar": mid.get("scrollbar"),
        "mid_wheel": mid_wheel,
        "mid_unchanged": mid_unchanged,
        "full_top_scrollbar": top.get("scrollbar"),
        "full_first_wheel": first,
        "full_stays": stays,
        "full_second_wheel": second,
        "full_evidence": evidence,
        "linked": continued,
    }


def main() -> int:
    if not os.environ.get("TERMMESH_E2E_PEER_SERVER_WRITE_DELAY_MS"):
        print("SKIP: needs TERMMESH_E2E_PEER_SERVER_WRITE_DELAY_MS to make the app host overflow")
        return 0
    old = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    try:
        with termmesh() as c:
            # The write delay lasts only the app's first seconds: the app host first.
            app = _app_host(c)
            subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
            daemon = _daemon_host(c)
            receipt = {"app_host": app, "daemon_host": daemon}
            print(json.dumps(receipt))
            failures = []
            # The GridSnapshot replaced the local scrollback, so the pane no
            # longer holds the first rows. The peer log count can miss it.
            if not (app["oldest_local"] or 0) > 1:
                failures.append("precondition: the app host's GridSnapshot never replaced the local scrollback")
            if app["local_duplicate_rows"]:
                # The browse maps local rows to host rows by count; rows the
                # pane holds twice shift every window by that many rows.
                failures.append(f"app host: the local scrollback holds {app['local_duplicate_rows']} duplicate rows")
            failures += _app_host_failures(app)
            if daemon["mid_wheel"].get("at_local_top") is not False or daemon["mid_wheel"].get("consumed") is not False \
                    or not daemon["mid_unchanged"]:
                failures.append("daemon host: a step partway up the local scrollback was taken by the browse")
            if daemon["full_first_wheel"].get("at_local_top") is not True or not daemon["full_stays"]:
                failures.append("daemon host: with nothing older, the step at the local top changed the screen")
            if daemon["full_second_wheel"].get("consumed") is not False:
                failures.append("daemon host: with nothing older, the next step was still swallowed")
            failures += [f"daemon host: {f}" for f in _continue_failures(daemon["linked"])]
            if failures:
                raise termmeshError(f"{failures}: {receipt}")
    finally:
        if old.returncode == 0:
            subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool",
                            "true" if old.stdout.strip() == "1" else "false"])
        else:
            subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    print("PASS: at the top of the local scrollback the wheel continues with older host rows")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
