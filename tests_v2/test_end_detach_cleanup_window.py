#!/usr/bin/env python3
"""The Linux end/detach test's host cleanup waits for late shells and keeps its deadline.

Offline: no app, no host. A fake peer client lists surfaces from a timeline,
so `_drain_new_surfaces` in `test_remote_pane_end_vs_detach_linux.py` runs
against shells that appear late, keep appearing, or a host that stops
answering. Times are scaled down from the real 5 s quiet window and 30 s cap.
"""

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from peer_client import PeerClientError
from test_remote_pane_end_vs_detach_linux import _drain_new_surfaces


class Surface:
    def __init__(self, hex_id):
        self.surface_id = bytes.fromhex(hex_id)


class FakeHost:
    """`appear` maps a surface hex id to the time it shows up in the roster."""

    def __init__(self, appear, list_delay=0.0, terminate_delay=0.0):
        self.appear = appear
        self.list_delay = list_delay
        self.terminate_delay = terminate_delay
        self.terminated = []
        self.list_timeouts = []
        self.terminate_calls = []
        self.start = time.monotonic()

    def now(self):
        return time.monotonic() - self.start

    def list_surfaces(self, timeout_s=10.0):
        self.list_timeouts.append(timeout_s)
        if self.list_delay > timeout_s:
            time.sleep(timeout_s)
            raise PeerClientError("timed out waiting for expected envelope")
        time.sleep(self.list_delay)
        t = self.now()
        return [Surface(h) for h, at in self.appear.items() if at <= t and h not in self.terminated]

    def terminate_surface(self, surface_id, timeout_s=10.0):
        self.terminate_calls.append((time.monotonic(), timeout_s))
        if self.terminate_delay > timeout_s:
            time.sleep(timeout_s)
            raise PeerClientError("timed out waiting for expected envelope")
        time.sleep(self.terminate_delay)
        self.terminated.append(surface_id.hex())


def check(name, cond, detail=""):
    if not cond:
        raise SystemExit(f"FAIL: {name} {detail}")
    print(f"ok: {name}")


def run(host, before, quiet_s, timeout_s):
    t0 = time.monotonic()
    ended, left = _drain_new_surfaces(host, before, quiet_s, timeout_s)
    return ended, left, time.monotonic() - t0


def main():
    # A shell already listed when cleanup starts is ended; with no quiet window
    # cleanup stops as soon as the roster is back to what it was.
    host = FakeHost({"aa": 0.0, "f0": 0.0})
    ended, left, took = run(host, {"f0"}, quiet_s=0.0, timeout_s=5.0)
    check("ends a new surface and spares one listed before", ended == {"aa"} and host.terminated == ["aa"], f"{ended} {host.terminated}")
    check("stops once the roster is clean", not left and took < 1.0, f"left={left} took={took:.2f}")

    # Two Opens still in flight: each new shell appears inside the quiet window
    # left by the previous one, so each restarts it.
    host = FakeHost({"aa": 0.3, "bb": 1.3})
    ended, left, took = run(host, set(), quiet_s=1.0, timeout_s=5.0)
    check("ends shells that appear during the quiet window", ended == {"aa", "bb"}, f"{ended}")
    check("each late shell restarts the quiet window", took >= 1.3 + 1.0, f"took={took:.2f}")
    check("stops after a full quiet window", not left and took < 1.3 + 1.0 + 1.0, f"left={left} took={took:.2f}")

    # Shells that never stop appearing: cleanup gives up at its deadline.
    host = FakeHost({f"{i:02x}": 0.2 + 0.4 * i for i in range(40)})
    ended, left, took = run(host, set(), quiet_s=1.0, timeout_s=1.5)
    check("gives up at the deadline when shells keep appearing", took < 1.5 + 0.3 and ended, f"took={took:.2f} ended={ended}")

    # A host that stops answering: each call gets only the time left, so the
    # cleanup fails within its deadline instead of waiting 10 s per call.
    host = FakeHost({}, list_delay=60.0)
    t0 = time.monotonic()
    try:
        _drain_new_surfaces(host, set(), 0.0, 1.0)
        raised = False
    except PeerClientError:
        raised = True
    took = time.monotonic() - t0
    check("a silent host fails the cleanup", raised)
    check("the deadline bounds a call to the host", took < 1.0 + 0.3 and max(host.list_timeouts) <= 1.0,
          f"took={took:.2f} timeouts={host.list_timeouts}")

    # Each End gets only the time left: after a slow listing, the timeout it is
    # given still ends at the cleanup's deadline.
    host = FakeHost({"aa": 0.0, "bb": 0.0}, list_delay=0.4)
    t0 = time.monotonic()
    ended, left, took = run(host, set(), quiet_s=0.0, timeout_s=1.5)
    late = [round(at + timeout - (t0 + 1.5), 3) for at, timeout in host.terminate_calls]
    check("End calls get a timeout", len(host.terminate_calls) == 2, f"{host.terminate_calls}")
    check("no End timeout runs past the deadline", all(x <= 0.05 for x in late) and all(t < 1.5 for _, t in host.terminate_calls),
          f"overrun={late} timeouts={[t for _, t in host.terminate_calls]}")

    # A host that lists but never answers End: cleanup fails within its deadline.
    host = FakeHost({"aa": 0.0}, terminate_delay=60.0)
    t0 = time.monotonic()
    try:
        _drain_new_surfaces(host, set(), 0.0, 1.0)
        raised = False
    except PeerClientError:
        raised = True
    took = time.monotonic() - t0
    check("an End the host never answers fails the cleanup", raised)
    check("the deadline bounds an End call", took < 1.0 + 0.3 and host.terminate_calls[0][1] <= 1.0,
          f"took={took:.2f} calls={host.terminate_calls}")

    print("PASS: cleanup waits out late shells and keeps its deadline")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
