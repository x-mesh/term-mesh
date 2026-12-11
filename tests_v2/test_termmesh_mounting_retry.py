#!/usr/bin/env python3
"""Surface reads and input wait out a terminal that is still mounting.

Offline: no app. A client whose `_call` answers from a script checks that
`read_terminal_text`, `send_surface` and `send_key_surface` retry the
retryable `unavailable` answer of an unmounted surface, and that every other
error, a non-retryable `unavailable`, and the mounting error past the
deadline still fail.
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SID = "11111111-2222-3333-4444-555555555555"


def mounting():
    return termmeshError(
        "unavailable: Terminal surface is not mounted yet",
        code="unavailable",
        data={"surface_id": SID, "retryable": True, "startup_state": "mounting"},
    )


class Scripted(termmesh):
    MOUNTING_WAIT_S = 1.0

    def __init__(self, answers):
        super().__init__("/nonexistent")
        self.answers = list(answers)
        self.calls = []

    def _call(self, method, params=None, timeout_s=20.0):
        self.calls.append(method)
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

    c = Scripted([])
    c.answers_tail = mounting()
    try:
        c.read_terminal_text(SID)
        check("mounting past the deadline fails", False)
    except termmeshError as exc:
        check("mounting past the deadline fails", c._is_mounting(exc) and 5 <= len(c.calls) <= 15, f"calls={len(c.calls)}")

    print("PASS: surface reads and input wait out a mounting terminal only")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
