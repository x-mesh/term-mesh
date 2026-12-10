#!/usr/bin/env python3
"""Closing daemon-owned panes gives the daemon's resources back.

With `terminal.daemonOwnedPanes.enabled`, Cmd+T asks the E2E daemon for a
shell. The test opens and closes 200 such panes, in rounds of 20, and checks
that the daemon returns to its baseline afterwards:

- PTY masters it holds (`/dev/ptmx` in lsof): exactly the baseline;
- child processes: exactly the baseline, and none of them a zombie;
- open file descriptors: at most FD_SLACK above the baseline;
- surfaces it reports (`peer.surface_memory`): exactly the baseline;
- resident memory: at most RSS_SLACK_KB above the baseline.

The baseline is taken after a warm-up round, so allocations the daemon makes
once for its first panes are not counted as a leak. Every round also checks
that the open panes show up in the same measurements, so a measurement that
sees nothing cannot pass.

The last line before PASS or the failure is `METRICS {json}`: baseline, the
largest round, and the end state, for comparing runs.
"""

import json
import os
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError, daemon_call

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"

PANES = 200
ROUND = 20
WARMUP = 10
# The daemon accepts and closes control connections, ours included, while
# the test measures; a few descriptors can be in flight at that moment.
FD_SLACK = 4
# The allocator keeps some freed memory. A leaked surface keeps its screen
# model and replay ring, so 200 of them would exceed this by far.
RSS_SLACK_KB = 64 * 1024
# How long the daemon has to give everything back once the last pane closed.
SETTLE_S = 30.0


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wait_for(pred, timeout_s: float, what: str, step_s: float = 0.1):
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        try:
            last = pred()
            if last:
                return last
        except termmeshError as exc:
            last = exc
        time.sleep(step_s)
    fail(f"timed out after {timeout_s}s waiting for {what} (last={last!r})")


def dcall(method: str, params=None, timeout: float = 10.0):
    return daemon_call(method, params or {}, timeout=timeout, daemon_socket=DAEMON_SOCKET)


def daemon_surfaces() -> int:
    res = dcall("peer.surface_memory") or {}
    return len(res.get("surfaces") or [])


def measure(pid: int) -> dict:
    out = subprocess.run(
        ["lsof", "-n", "-P", "-p", str(pid), "-F", "fn"],
        capture_output=True, text=True,
    ).stdout
    fds = 0
    ptys = 0
    numeric = False
    for line in out.splitlines():
        if line.startswith("f"):
            numeric = line[1:].isdigit()
            fds += numeric
        elif line.startswith("n") and numeric and line[1:] == "/dev/ptmx":
            ptys += 1
    children = subprocess.run(
        ["pgrep", "-P", str(pid)], capture_output=True, text=True,
    ).stdout.split()
    zombies = 0
    for child in children:
        stat = subprocess.run(
            ["ps", "-o", "stat=", "-p", child], capture_output=True, text=True,
        ).stdout.strip()
        zombies += stat.startswith("Z")
    rss = subprocess.run(
        ["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True,
    ).stdout.strip()
    if not rss:
        fail(f"daemon pid {pid} is gone")
    return {
        "fds": fds,
        "ptys": ptys,
        "children": len(children),
        "zombies": zombies,
        "rss_kb": int(rss),
        "surfaces": daemon_surfaces(),
    }


def excess(now: dict, base: dict) -> list:
    problems = []
    for key in ("ptys", "children", "surfaces"):
        if now[key] != base[key]:
            problems.append(f"{key} {base[key]} -> {now[key]}")
    if now["zombies"]:
        problems.append(f"{now['zombies']} zombie child(ren)")
    if now["fds"] > base["fds"] + FD_SLACK:
        problems.append(f"fds {base['fds']} -> {now['fds']} (allowed +{FD_SLACK})")
    if now["rss_kb"] > base["rss_kb"] + RSS_SLACK_KB:
        problems.append(
            f"rss {base['rss_kb']} KB -> {now['rss_kb']} KB (allowed +{RSS_SLACK_KB} KB)"
        )
    return problems


def defaults_read():
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY],
                       capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def defaults_restore(old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    else:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool",
                        "true" if old == "1" else "false"], capture_output=True)


def open_and_close(c, ws: str, count: int, pid: int, base: dict) -> dict:
    """Opens `count` daemon-owned panes, measures, closes them all, and waits
    until the daemon reports its surfaces back at the baseline."""
    ids0 = {sid for _i, sid, _f in c.list_surfaces(ws)}
    c.activate_app()
    for _ in range(count):
        c.simulate_shortcut("cmd+t")
        time.sleep(0.05)
    try:
        wait_for(
            lambda: len([s for _i, s, _f in c.list_surfaces(ws) if s not in ids0]) >= count,
            30, f"{count} new panes")
        wait_for(lambda: daemon_surfaces() >= base["surfaces"] + count, 30,
                 f"{count} daemon-owned shells")
        peak = measure(pid)
        # The measurement has to see the panes it counts, or an end state
        # equal to the baseline proves nothing.
        if peak["ptys"] < base["ptys"] + count or peak["children"] < base["children"] + count:
            fail(f"{count} open panes are not visible in the daemon: base={base} open={peak}")
    finally:
        # Also on failure: a pane left open keeps its shell in the daemon,
        # which the next test would measure.
        for sid in [s for _i, s, _f in c.list_surfaces(ws) if s not in ids0]:
            try:
                c.close_surface(sid)
            except termmeshError:
                pass
    wait_for(lambda: daemon_surfaces() <= base["surfaces"], 30,
             "the daemon to drop the closed panes' surfaces")
    return peak


def main() -> int:
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    pid = int(dcall("daemon.status")["pid"])
    old_setting = defaults_read()
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
        with termmesh(SOCKET_PATH) as c:
            ws = c.new_workspace()
            try:
                time.sleep(0.5)
                if c.current_workspace() != ws:
                    fail(f"the new workspace {ws} is not the selected one")
                run(c, ws, pid)
            finally:
                try:
                    c.close_workspace(ws)
                except termmeshError:
                    pass
    finally:
        defaults_restore(old_setting)
    return 0


def run(c, ws: str, pid: int) -> None:
    start = measure(pid)
    open_and_close(c, ws, WARMUP, pid, start)
    time.sleep(1.0)
    base = measure(pid)
    print(f"daemon pid={pid} before warm-up={start} baseline={base}")

    peak = base
    started = time.time()
    for round_no in range(PANES // ROUND):
        now = open_and_close(c, ws, ROUND, pid, base)
        if now["rss_kb"] > peak["rss_kb"]:
            peak = now
        print(f"round {round_no + 1}: {ROUND} open {now}")
    print(f"{PANES} panes opened and closed in {time.time() - started:.1f}s")

    end = measure(pid)
    deadline = time.time() + SETTLE_S
    while excess(end, base) and time.time() < deadline:
        time.sleep(1.0)
        end = measure(pid)
    if int(dcall("daemon.status")["pid"]) != pid:
        fail("the daemon restarted during the test")
    print("METRICS " + json.dumps({
        "panes": PANES, "round": ROUND, "baseline": base, "peak": peak, "end": end,
        "rss_kb_per_pane": round((end["rss_kb"] - base["rss_kb"]) / PANES, 1),
        "fd_slack": FD_SLACK, "rss_slack_kb": RSS_SLACK_KB,
    }, sort_keys=True))
    problems = excess(end, base)
    if problems:
        fail(f"after {PANES} panes and {SETTLE_S:.0f}s the daemon kept: "
             + "; ".join(problems))
    print(f"PASS: after {PANES} daemon-owned panes the daemon is back at its PTYs, children, fds, surfaces and memory")


if __name__ == "__main__":
    raise SystemExit(main())
