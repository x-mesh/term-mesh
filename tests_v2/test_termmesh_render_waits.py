#!/usr/bin/env python3
"""`wait_layout_settled` and `wait_new_frame` wait for the right things.

Offline: no app. A client whose `layout_debug` and `render_stats` answer from
a timeline checks that the layout wait does not settle before an action's
change starts, that only terminals whose frame changed (or that are new) must
draw a new frame, and that each wait fails, naming what it waited for, when
its deadline passes.
"""

import json
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


def frame(w):
    return {"x": 0, "y": 0, "width": w, "height": 100}


class Timeline(termmesh):
    """`panels(t)` gives {panel_id: width}; `presents(t)` gives {panel_id: count}."""

    def __init__(self, panels, presents):
        super().__init__("/nonexistent")
        self.panels = panels
        self.presents = presents
        self.start = time.monotonic()

    def now(self):
        return time.monotonic() - self.start

    def layout_debug(self):
        return {
            "selectedPanels": [
                {"panelId": pid, "panelType": "terminal", "inWindow": True, "hidden": False, "viewFrame": frame(w)}
                for pid, w in self.panels(self.now()).items()
            ]
        }

    def render_stats(self, panel=None):
        return {"presentCount": self.presents(self.now()).get(panel, 0)}


def check(name, cond, detail=""):
    if not cond:
        raise SystemExit(f"FAIL: {name} {detail}")
    print(f"ok: {name}")


def fails(name, fn, needle):
    try:
        fn()
    except termmeshError as exc:
        check(name, needle in str(exc), repr(str(exc)))
        return
    check(name, False, "no error")


def main():
    # Split: A narrows at 0.2 s, B appears at 0.2 s; C keeps its frame.
    # B already has contents when first read (the app counts a new pane's first
    # read), A shows new contents at 0.35 s, and C never changes again.
    def panels(t):
        return {"A": 100, "C": 50} if t < 0.2 else {"A": 50, "B": 50, "C": 50}

    def presents(t):
        return {"A": 3, "B": 1, "C": 7} if t < 0.35 else {"A": 4, "B": 1, "C": 7}

    c = Timeline(panels, presents)
    before = c.render_snapshot()
    marks = c.wait_layout_settled(changed_from=before, quiet_s=0.1, timeout_s=2.0)
    settled_at = c.now()
    check("does not settle before the change starts", settled_at >= 0.3, f"{settled_at:.2f}")
    check("only changed and new terminals need a frame", set(marks) == {"A", "B"}, repr(marks))
    check("marks are counts from before the change", marks == {"A": 3, "B": 0}, repr(marks))
    c.wait_new_frame(marks, timeout_s=1.0)
    check("new frames end the wait", c.now() >= 0.35, f"{c.now():.2f}")

    # A pane that closes between the layout read and its stats read counts as
    # a change in progress, not a failure. B stays listed while its stats are
    # already gone, then leaves the layout at 0.25 s.
    class Closing(Timeline):
        def render_stats(self, panel=None):
            if panel == "B" and self.now() < 0.25:
                raise termmeshError("internal_error: Terminal surface not found")
            return super().render_stats(panel)

    c = Closing(lambda t: {"A": 150, "B": 50} if t < 0.25 else {"A": 150}, lambda t: {"A": 2 if t < 0.2 else 3})
    before = {"frames": {"A": json.dumps(frame(100), sort_keys=True), "B": json.dumps(frame(50), sort_keys=True)},
              "presents": {"A": 2, "B": 5}}
    marks = c.wait_layout_settled(changed_from=before, quiet_s=0.1, timeout_s=2.0)
    check("a closing pane delays settling instead of failing", c.now() >= 0.33 and marks == {"A": 2}, f"{c.now():.2f} {marks!r}")

    c = Timeline(lambda t: {"A": 100}, lambda t: {"A": 1})
    before = c.render_snapshot()
    fails("a layout that never changes fails",
          lambda: c.wait_layout_settled(changed_from=before, quiet_s=0.05, timeout_s=0.3),
          "layout never changed")

    c = Timeline(lambda t: {"A": int(t * 100)}, lambda t: {"A": 1})
    fails("a layout that keeps changing fails",
          lambda: c.wait_layout_settled(quiet_s=0.2, timeout_s=0.4),
          "layout still changing")

    c = Timeline(lambda t: {"A": 50}, lambda t: {"A": 3})
    fails("no new frame fails and names the terminal",
          lambda: c.wait_new_frame({"A": 3}, timeout_s=0.2),
          "'A': 3")

    c = Timeline(lambda t: {"A": 50}, lambda t: {"A": 3})
    check("without changed_from nothing needs a frame",
          c.wait_layout_settled(quiet_s=0.05, timeout_s=1.0) == {})

    print("PASS: render settle waits")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
