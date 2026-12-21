#!/usr/bin/env python3
"""The terminal's scroller lands where Ghostty's scrollbar says once output stops.

Scrollbar updates reach the scroll view at most 30 times a second
(`GhosttySurfaceScrollView.scrollbarSyncInterval`). While output streams, the
scroller may trail Ghostty by up to one interval; once output stops, the last
update must still land. This compares the scroll view's own geometry
(`debug.terminal.scroll` → `geometry`) with Ghostty's scrollbar:

- after a fast burst, the view is at the bottom;
- during a stream, it trails by no more than a few rows and catches up;
- after `scroll_page_up`, it shows the same rows Ghostty does, also when
  output arrives while it is scrolled up;
- after `scroll_to_bottom`, it is at the bottom again.

Each settled state also flashes the overlay scroller and saves a window
screenshot (`debug.window.screenshot`), so the knob can be checked by eye.

Needs a Debug build. Run with TERMMESH_SOCKET_PATH pointing at a tagged app.
"""
from __future__ import annotations

import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

# Geometry is in points; a whole cell is ~15 pt, so half a point is exact.
EXACT_PT = 0.5
# 200 lines/s against a 1/30 s interval is ~7 rows; allow scheduling slack.
MAX_TRAIL_ROWS = 20
SETTLE_S = 0.25


def _scroll(c, sid, action=None):
    params = {"surface_id": sid}
    if action:
        params["action"] = action
    return c._call("debug.terminal.scroll", params) or {}


def _mismatch(state):
    """Distance in points between the scroll view and Ghostty's scrollbar, or a reason it cannot be read."""
    bar, g = state.get("scrollbar"), state.get("geometry")
    if not bar or not g or g["cell_height"] <= 0:
        return None, f"no scrollbar or geometry: {state!r}"
    cell, vis_h = g["cell_height"], g["visible_height"]
    total, offset, length = bar["total"], bar["offset"], bar["len"]
    exp_y = (total - offset - length) * cell
    exp_doc = total * cell + vis_h - length * cell
    exp_prop = vis_h / exp_doc if exp_doc > 0 else 1.0
    return {
        "dy": abs(g["visible_y"] - exp_y),
        "ddoc": abs(g["document_height"] - exp_doc),
        "dprop": abs(g["knob_proportion"] - exp_prop) if exp_doc > vis_h else 0.0,
        "trail_rows": abs(g["visible_y"] - exp_y) / cell,
        "pending": g["sync_pending"],
        "knob_value": g["knob_value"],
        "bar": bar,
    }, None


def _settle(c, sid, label):
    """Wait for Ghostty's scrollbar to stop moving, then for the view to land."""
    last, stable_since = None, time.time()
    deadline = time.time() + 20
    while time.time() < deadline:
        bar = _scroll(c, sid).get("scrollbar")
        if bar != last:
            last, stable_since = bar, time.time()
        elif time.time() - stable_since > 0.4:
            break
        time.sleep(0.05)
    time.sleep(SETTLE_S)
    m, err = _mismatch(_scroll(c, sid))
    if err:
        raise termmeshError(f"{label}: {err}")
    # The overlay scroller is hidden unless it is moving; flash it so the
    # screenshot shows the knob.
    c._call("debug.terminal.scroll", {"surface_id": sid, "flash_scroller": True})
    time.sleep(0.3)
    shot = c._call("debug.window.screenshot", {"label": f"scrollbar-{label}"}) or {}
    print(f"  {label}: bar={m['bar']} dy={m['dy']:.2f} ddoc={m['ddoc']:.2f} "
          f"dprop={m['dprop']:.4f} knob={m['knob_value']:.4f} pending={m['pending']} shot={shot.get('path')}")
    if m["pending"]:
        raise termmeshError(f"{label}: a scrollbar sync is still pending after the output stopped")
    if m["dy"] > EXACT_PT or m["ddoc"] > EXACT_PT or m["dprop"] > 0.001:
        raise termmeshError(f"{label}: the scroll view does not match Ghostty's scrollbar: {m}")
    return m


def _stream(c, sid, lines, rate):
    c.send_surface(sid, "python3 -c 'import time\nfor i in range(%d):\n print(f\"{i:06d} scrollbar sync\", flush=True); time.sleep(%r)'\n"
           % (lines, 1.0 / rate))


def main() -> int:
    with termmesh() as c:
        sid = c.new_surface(panel_type="terminal")
        c.focus_surface(sid)
        deadline = time.time() + 15
        while not (_scroll(c, sid).get("geometry") or {}).get("cell_height"):
            if time.time() > deadline:
                raise termmeshError("the new terminal never reported a cell size")
            time.sleep(0.1)

        # 1. A burst far faster than the sync interval ends at the bottom.
        c.send_surface(sid, "seq 1 3000\n")
        m = _settle(c, sid, "after-burst")
        if m["bar"]["offset"] + m["bar"]["len"] != m["bar"]["total"]:
            raise termmeshError(f"after-burst: Ghostty is not at the bottom: {m['bar']}")

        # 2. While a stream runs, the view trails by at most a few rows.
        _stream(c, sid, 800, 200)
        time.sleep(0.5)
        worst = 0.0
        end = time.time() + 3
        while time.time() < end:
            mm, err = _mismatch(_scroll(c, sid))
            if mm:
                worst = max(worst, mm["trail_rows"])
            time.sleep(0.02)
        print(f"  during-stream: worst trail {worst:.1f} rows (limit {MAX_TRAIL_ROWS})")
        if worst > MAX_TRAIL_ROWS:
            raise termmeshError(f"during-stream: the view trailed {worst:.1f} rows")
        _settle(c, sid, "after-stream")

        # 3. Scrolled up, the view shows the rows Ghostty shows. Typing would
        #    return Ghostty to the bottom, so the output that arrives while
        #    scrolled up is started before scrolling.
        _scroll(c, sid, "scroll_page_up")
        _scroll(c, sid, "scroll_page_up")
        up = _settle(c, sid, "scrolled-up")
        if up["bar"]["offset"] + up["bar"]["len"] >= up["bar"]["total"]:
            raise termmeshError(f"scrolled-up: Ghostty did not scroll up: {up['bar']}")
        _scroll(c, sid, "scroll_to_bottom")
        c.send_surface(sid, "sleep 2; seq 1 500\n")
        time.sleep(0.5)
        _scroll(c, sid, "scroll_page_up")
        _scroll(c, sid, "scroll_page_up")
        before = _scroll(c, sid)["scrollbar"]["total"]
        deadline = time.time() + 10
        while _scroll(c, sid)["scrollbar"]["total"] < before + 400:
            if time.time() > deadline:
                raise termmeshError("the delayed output never arrived")
            time.sleep(0.05)
        late = _settle(c, sid, "scrolled-up-during-output")
        if late["bar"]["offset"] + late["bar"]["len"] >= late["bar"]["total"]:
            raise termmeshError(f"scrolled-up-during-output: Ghostty went back to the bottom: {late['bar']}")

        # 4. Back to the bottom.
        _scroll(c, sid, "scroll_to_bottom")
        bottom = _settle(c, sid, "back-at-bottom")
        if bottom["bar"]["offset"] + bottom["bar"]["len"] != bottom["bar"]["total"]:
            raise termmeshError(f"back-at-bottom: Ghostty is not at the bottom: {bottom['bar']}")
        c.close_surface(sid)
    print("PASS: the scroller follows Ghostty's scrollbar and lands on it once output stops")
    return 0


if __name__ == "__main__":
    sys.exit(main())
