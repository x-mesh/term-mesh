#!/usr/bin/env python3
"""The wheel enters a peer scrollback browse only at the top of the local scrollback.

On a relay pane the wheel first scrolls the pane's own (local) scrollback.
Only once that view is at its oldest row does an upward step ask the host for
older rows (ScrollbackRequest). The real wheel reads that from the Ghostty
scrollbar (`offset == 0`); `debug.peer.browse_wheel` without `at_local_top`
reads the same value, so this test drives the decision the wheel makes.

A daemon-owned pane is used because its host proves the grid model at attach,
so browsing is available without forcing an overflow. After a few thousand
lines, the pane is scrolled one page up (`debug.terminal.scroll`, the
shift+page_up binding): an upward step there must not be taken by the browse.
Scrolled to the top (shift+home), the same step must start the browse and show
a host window. Typing then leaves the browse and the live screen comes back.

Runner-only: run through `scripts/e2e-remote.sh` on mac-sub, never on a
development host.
"""
from __future__ import annotations

import base64
import json
import re
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
LINES = 3000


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


def _wheel_up(c, sid: str) -> dict:
    # No at_local_top: the command reads the scrollbar as the real wheel does.
    return c._call("debug.peer.browse_wheel", {"surface_id": sid, "up": True}) or {}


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


def _daemon_pane(c) -> str:
    before = {r.get("surface_id") for r in c.peer_pane_status().get("pane_sessions") or []}
    pane = c.new_surface(panel_type="terminal")
    row = _wait(lambda: next((r for r in c.peer_pane_status().get("pane_sessions") or []
                              if r.get("surface_id") not in before and not r.get("torn_down")
                              and r.get("pane_health") == "live"), None), 30)
    if not row:
        raise termmeshError(f"no daemon-owned relay session for {pane}: {c.peer_pane_status()!r}")
    if not _wait(lambda: c.read_terminal_text(pane).strip(), 15):
        raise termmeshError(f"daemon pane {pane} shell prompt never rendered")
    return pane


def main() -> int:
    old = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
    try:
        with termmesh() as c:
            pane = _daemon_pane(c)
            c.send_surface(pane, f"seq 1 {LINES}; printf 'LT-%s\\n' END\n")
            live = _settled_grid(c, pane, "LT-END", 60)
            newest = max(_numbers(live), default=0)

            # One page up: partway into the local scrollback.
            _scroll(c, pane, "scroll_page_up")
            mid = _wait(lambda: (lambda s: s if s.get("scrollbar", {}).get("offset", 0) > 0
                                 and not s.get("at_local_top") else None)(_scroll(c, pane)), 5)
            if not mid:
                raise termmeshError(f"one page up never left the local bottom: {_scroll(c, pane)!r}")
            mid_grid = _grid(c, pane)
            mid_wheel = _wheel_up(c, pane)
            time.sleep(1)
            mid_after = _grid(c, pane)

            # Top of the local scrollback.
            _scroll(c, pane, "scroll_to_top")
            top = _wait(lambda: (lambda s: s if s.get("at_local_top") else None)(_scroll(c, pane)), 5)
            if not top:
                raise termmeshError(f"scroll_to_top never reached the local top: {_scroll(c, pane)!r}")
            top_grid = _grid(c, pane)
            top_wheel = _wheel_up(c, pane)
            window = _wait(lambda: (lambda g: g if g != top_grid else None)(_grid(c, pane)), 5)
            time.sleep(1)
            probe_bar = _scroll(c, pane)
            vt = (c._call("debug.peer.read_grid", {"surface_id": pane, "vt_rows": 200}) or {}).get("grid_vt") or ""
            vt_tail = _numbers(re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", vt))[-3:]
            probe_second = _wheel_up(c, pane)
            print("PROBE " + json.dumps({"bar_after_entry": probe_bar.get("scrollbar"), "vt_tail_numbers": vt_tail, "vt_has_end": "LT-END" in vt, "second_wheel": probe_second}))

            # Typing leaves the browse; Ctrl-U on the empty prompt changes nothing.
            c.send_surface(pane, "\x15")
            _scroll(c, pane, "scroll_to_bottom")
            returned = _wait(lambda: "LT-END" in _grid(c, pane), 5) is not None

            receipt = {
                "newest_live": newest,
                "mid_scrollbar": mid.get("scrollbar"),
                "mid_wheel": mid_wheel,
                "mid_grid_unchanged": mid_after == mid_grid,
                "top_scrollbar": top.get("scrollbar"),
                "top_local_newest": max(_numbers(top_grid), default=None),
                "top_wheel": top_wheel,
                "window_newest": max(_numbers(window or ""), default=None),
                "returned_to_live": returned,
            }
            print(json.dumps(receipt))
            failures = []
            if mid_wheel.get("at_local_top") is not False or mid_wheel.get("consumed") is not False:
                failures.append("a step partway up the local scrollback was taken by the browse")
            if not receipt["mid_grid_unchanged"]:
                failures.append("the screen changed after the step partway up")
            if top_wheel.get("at_local_top") is not True or top_wheel.get("consumed") is not True:
                failures.append("a step at the local top did not start the browse")
            if window is None:
                failures.append("the browse showed no host window")
            elif not (receipt["top_local_newest"] or 0) < receipt["window_newest"] < newest:
                failures.append("the window is not the host's rows just above the live screen")
            if not returned:
                failures.append("typing did not bring the live screen back")
            if failures:
                raise termmeshError(f"{failures}: {receipt}")
    finally:
        if old.returncode == 0:
            subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool",
                            "true" if old.stdout.strip() == "1" else "false"])
        else:
            subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    print("PASS: the wheel starts the host browse only at the top of the local scrollback")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
