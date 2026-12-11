#!/usr/bin/env python3
"""Surface reads and input wait out a terminal that is still mounting.

Offline: no app. A client whose `_call` answers from a script checks that
`read_terminal_text`, `send_surface` and `send_key_surface` retry the
retryable `unavailable` answer of an unmounted surface, and that every other
error, a non-retryable `unavailable`, and the mounting error past the
deadline still fail.
"""

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SID = "11111111-2222-3333-4444-555555555555"


def mounting(sid=SID):
    return termmeshError(
        "unavailable: Terminal surface is not mounted yet",
        code="unavailable",
        data={"surface_id": sid, "retryable": True, "startup_state": "mounting"},
    )


class Scripted(termmesh):
    MOUNTING_WAIT_S = 1.0

    def __init__(self, answers):
        super().__init__("/nonexistent")
        self.answers = list(answers)
        self.calls = []
        self.params = []
        self.times = []

    def _call(self, method, params=None, timeout_s=20.0):
        self.calls.append(method)
        self.params.append(dict(params or {}))
        self.times.append(time.monotonic())
        answer = self.answers.pop(0) if self.answers else self.answers_tail
        if isinstance(answer, Exception):
            raise answer
        return answer

    answers_tail = None

    def _resolve_surface_id(self, surface):
        return SID


def check(name, cond, detail=""):
    if not cond:
        raise SystemExit(f"FAIL: {name} {detail}")
    print(f"ok: {name}")


def main():
    c = Scripted([mounting(), mounting(), {"text": "hello"}])
    check("read waits out mounting", c.read_terminal_text(SID) == "hello", repr(c.calls))
    check("read asked three times", c.calls == ["surface.read_text"] * 3, repr(c.calls))

    c = Scripted([mounting(), {}])
    c.send_surface(SID, "echo hi\n")
    check("send_text waits out mounting", c.calls == ["surface.send_text"] * 2, repr(c.calls))

    c = Scripted([mounting(), {}])
    c.send_key_surface(SID, "enter")
    check("send_key waits out mounting", c.calls == ["surface.send_key"] * 2, repr(c.calls))

    other = termmeshError("internal_error: boom", code="internal_error")
    c = Scripted([other, {"text": "late"}])
    try:
        c.read_terminal_text(SID)
        check("other errors fail at once", False)
    except termmeshError as exc:
        check("other errors fail at once", exc is other and len(c.calls) == 1, repr(c.calls))

    final = termmeshError(
        "unavailable: gone", code="unavailable", data={"surface_id": SID, "retryable": False}
    )
    c = Scripted([final, {"text": "late"}])
    try:
        c.read_terminal_text(SID)
        check("non-retryable unavailable fails at once", False)
    except termmeshError as exc:
        check("non-retryable unavailable fails at once", exc is final and len(c.calls) == 1)

    # MOUNTING_WAIT_S is 1.0 s and retries are 0.1 s apart: about ten calls,
    # and none may start after the deadline.
    c = Scripted([])
    c.answers_tail = mounting()
    start = time.monotonic()
    try:
        c.read_terminal_text(SID)
        check("mounting past the deadline fails", False)
    except termmeshError as exc:
        elapsed = time.monotonic() - start
        last = c.times[-1] - start
        check(
            "mounting past the deadline fails",
            c._is_mounting(exc) and 8 <= len(c.calls) <= 11 and 0.8 <= elapsed <= 1.3 and last <= 1.0,
            f"calls={len(c.calls)} elapsed={elapsed:.2f} last_call_at={last:.2f}",
        )

    # The caller's own deadline wins over MOUNTING_WAIT_S.
    c = Scripted([])
    c.MOUNTING_WAIT_S = 30.0
    c.answers_tail = mounting()
    start = time.monotonic()
    try:
        c.wait_for_terminal_text(SID, timeout_s=0.5)
        check("wait_for_terminal_text keeps its timeout", False)
    except termmeshError as exc:
        elapsed = time.monotonic() - start
        check("wait_for_terminal_text keeps its timeout", elapsed <= 1.0, f"elapsed={elapsed:.2f} exc={exc}")

    # No read starts after the caller's deadline, even when the sleep before
    # it crosses the deadline and that read would have succeeded.
    c = Scripted([{"text": ""}, {"text": ""}, {"text": "late"}])
    try:
        got = c.wait_for_terminal_text(SID, timeout_s=0.25, interval_s=0.2)
        check("wait_for_terminal_text starts no read past its deadline", False, f"returned {got!r} after {len(c.calls)} calls")
    except termmeshError as exc:
        check("wait_for_terminal_text starts no read past its deadline", len(c.calls) == 2 and "no text" in str(exc), f"calls={len(c.calls)} exc={exc}")

    # A retry sleep that overruns the mounting deadline ends the wait.
    real_sleep = time.sleep
    c = Scripted([mounting(), {"text": "late"}])
    c.MOUNTING_WAIT_S = 0.5
    time.sleep = lambda s: real_sleep(0.7)
    try:
        try:
            got = c.read_terminal_text(SID)
            check("mounting retry starts no call past its deadline", False, f"returned {got!r} after {len(c.calls)} calls")
        except termmeshError as exc:
            check("mounting retry starts no call past its deadline", c._is_mounting(exc) and len(c.calls) == 1, f"calls={len(c.calls)}")
    finally:
        time.sleep = real_sleep

    # An unscoped send pins the surface that answered "mounting".
    other_sid = "99999999-8888-7777-6666-555555555555"
    c = Scripted([mounting(other_sid), {}])
    c.send("echo hi\n")
    check(
        "unscoped send retries the surface that answered",
        "surface_id" not in c.params[0] and c.params[1].get("surface_id") == other_sid,
        repr(c.params),
    )
    c = Scripted([mounting(other_sid), {}])
    c.send_key("enter")
    check(
        "unscoped send_key retries the surface that answered",
        "surface_id" not in c.params[0] and c.params[1].get("surface_id") == other_sid,
        repr(c.params),
    )

    print("PASS: surface reads and input wait out a mounting terminal only")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
