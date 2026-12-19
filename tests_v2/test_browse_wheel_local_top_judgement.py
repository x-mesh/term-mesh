#!/usr/bin/env python3
"""The browse-wheel test picks its app-host judgement at the 10,000-row window.

Offline: no app. Which branch the E2E takes depends on how many rows reach the
pane after the last heal, so a run may never take the "nothing older" branch.
This feeds `_app_host_failures` in `test_peer_browse_wheel_local_top.py`
recorded receipts at 9,999 and 10,000 local rows.
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from test_peer_browse_wheel_local_top import APP_HOST_ROW_LIMIT, _app_host_failures

TOP_SHA1 = "d487cfe1a80e8f63580dbf22641a5907a145f79d"


def continued(rows: int) -> dict:
    """The host showed the rows right above the oldest local row."""
    return {
        "local_top_rows": rows, "oldest_local": 290001,
        "wheel": {"consumed": True, "local_top_rows": rows},
        "window_rows": [289929, 290000], "screen_changed": True,
        "top_sha1": TOP_SHA1, "window_sha1": "5f1c0d2e",
        "view_at_bottom": True, "contiguous": True, "continues_above": True,
        "down_wheel": {"consumed": True}, "back_at_local_top": True,
    }


def nothing_older(rows: int) -> dict:
    """The host had nothing older: the screen stayed and the next step was free."""
    return {
        "local_top_rows": rows, "oldest_local": 290001,
        "wheel": {"consumed": True, "local_top_rows": rows},
        "window_rows": None, "screen_changed": False,
        "top_sha1": TOP_SHA1, "window_sha1": None,
        "view_at_bottom": False, "contiguous": False, "continues_above": False,
        "down_wheel": {"consumed": False}, "back_at_local_top": True,
    }


def check(name: str, failures: list[str], want_fail: str | None) -> list[str]:
    if want_fail is None:
        return [] if not failures else [f"{name}: want pass, got {failures}"]
    if any(want_fail in f for f in failures):
        return []
    return [f"{name}: want a failure with {want_fail!r}, got {failures}"]


def main() -> int:
    below, at = APP_HOST_ROW_LIMIT - 1, APP_HOST_ROW_LIMIT
    problems = []
    problems += check("9,999 rows, continued", _app_host_failures(continued(below)), None)
    problems += check("9,999 rows, nothing older", _app_host_failures(nothing_older(below)), "continues_above")
    problems += check("10,000 rows, nothing older", _app_host_failures(nothing_older(at)), None)
    problems += check("10,000 rows, continued", _app_host_failures(continued(at)), "the screen changed")
    # A change with no numbered rows on screen is still a change.
    blank = dict(nothing_older(at), screen_changed=True, window_sha1="0a1b2c3d")
    problems += check("10,000 rows, unnumbered change", _app_host_failures(blank), "the screen changed")
    swallowed = dict(nothing_older(at), down_wheel={"consumed": True})
    problems += check("10,000 rows, next step swallowed", _app_host_failures(swallowed), "still swallowed")
    if problems:
        for p in problems:
            print(f"FAIL: {p}")
        return 1
    print("PASS: the app-host judgement switches at the 10,000-row window")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
