#!/usr/bin/env python3
"""Several relay panes under concurrent bulk output end every round with the
host's screen, and app and daemon memory stay bounded over a long run.

With terminal.daemonOwnedPanes.enabled, surface.split gives panes whose shells
run in the E2E daemon and reach the app through a relay. The test opens PANES
of them and, for DURATION_S, runs rounds. In each round every pane prints
LINES numbered lines (STOP_LINES in a stopped round) at the same time, then
an END line. For each pane and
round it checks:

- the relay's bytes_dropped did not change and the session stayed live;
- once any heal settles, END is on the screen and every row above it holds
  consecutive numbers ending at the last line — the screen the host has;
- in a round with no gap, the relay received at least the bytes the
  generator wrote.

Under overload the host's broadcast can drop output (a receiver gap), and the
heal that follows resumes past it. Gaps and heals are recorded, not failed:
lines that scrolled past during a gap can be missing from the middle of the
scrollback, but the visible screen must match the host once the heal is done.
Every STOP_EVERY rounds the test stops the app for STOP_S while the panes
print, which makes a heal likely but not certain (on mac-sub2, 0 or 1 heal in
a 600 s run). A run in which no heal happened ends as SKIP, since it did not
check the screen after a heal. test_relay_heal_screen_matches_host.py heals
on every stopped round, in about a minute.

The run takes DURATION_S (600 s by default), so it runs only when
TERMMESH_E2E_RELAY_LOAD=1 is set; otherwise it ends as SKIP.

After every round it records the RSS of the app (the daemon's owner) and the
daemon. The daemon's RSS climbs while each surface fills its replay ring and
scrollback (a 90 s run on mac-sub2 rose from 46 MB to 352 MB and stayed there
from about round 50), so growth is judged over the second half of the run:
the highest RSS sampled after half time, less the RSS at half time, must stay
under APP_RSS_SLACK_MB and DAEMON_RSS_SLACK_MB.
"""

import base64
import binascii
import contextlib
import os
import re
import signal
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

PANES = int(os.environ.get("TERMMESH_E2E_RELAY_LOAD_PANES", "3"))
DURATION_S = float(os.environ.get("TERMMESH_E2E_RELAY_LOAD_SECONDS", "600"))
LINES = int(os.environ.get("TERMMESH_E2E_RELAY_LOAD_LINES", "100000"))
APP_RSS_SLACK_MB = float(os.environ.get("TERMMESH_E2E_RELAY_LOAD_APP_RSS_MB", "64"))
DAEMON_RSS_SLACK_MB = float(os.environ.get("TERMMESH_E2E_RELAY_LOAD_DAEMON_RSS_MB", "32"))
ROUND_TIMEOUT_S = 180
STOP_EVERY = int(os.environ.get("TERMMESH_E2E_RELAY_LOAD_STOP_EVERY", "5"))
STOP_AFTER_S = 0.3
STOP_S = 3.0
# A stopped round prints more than the host's broadcast holds for one viewer
# (64 chunks of up to 64 KiB), so the stop makes the relay lag and heal.
STOP_LINES = 600000
SETTLE_S = 2.0

DAEMON_ID = re.compile(r"\bSID=([0-9a-f]{32})\b")


def fail(msg: str) -> None:
    raise termmeshError(msg)


@contextlib.contextmanager
def app_stopped(pid: int):
    """Stop the app for the body and always resume it. A stopped app left
    behind fails every later test on the Mac, and Python's default SIGTERM
    (the runner's timeout) ends the process without running finally, so
    SIGTERM and SIGHUP resume the app before exiting. SIGKILL cannot be
    caught."""
    def resume_and_exit(signum, _frame):
        os.kill(pid, signal.SIGCONT)
        raise SystemExit(128 + signum)
    previous = {s: signal.signal(s, resume_and_exit) for s in (signal.SIGTERM, signal.SIGHUP)}
    try:
        os.kill(pid, signal.SIGSTOP)
        yield
    finally:
        os.kill(pid, signal.SIGCONT)
        for s, handler in previous.items():
            signal.signal(s, handler)


def wait_for(pred, timeout_s: float, what: str, step_s: float = 0.2):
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


def set_enabled(on: bool) -> None:
    subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true" if on else "false"], check=True)


def defaults_read():
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def defaults_restore(old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    else:
        set_enabled(old == "1")


def rss_mb(pid: int) -> float:
    out = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    if not out:
        fail(f"pid {pid} is gone")
    return round(int(out) / 1024, 1)


def session_hex(value: str) -> str:
    try:
        raw = base64.b64decode(value or "", validate=True)
    except (binascii.Error, ValueError):
        return ""
    return raw.hex() if len(raw) == 16 else ""


def sessions(c) -> dict:
    rows = c.peer_pane_status().get("pane_sessions") or []
    return {session_hex(r.get("surface_id")): r for r in rows}


def counters(row: dict) -> dict:
    io = row.get("io") or {}
    tel = row.get("relay_telemetry") or {}
    return {
        "received": io.get("bytes_received", 0),
        "dropped": io.get("bytes_dropped", 0),
        "generation": io.get("session_generation"),
        "reconnects": io.get("reconnect_attempts", 0),
        "gaps": tel.get("receiver_gap_count", 0),
    }


def ask_id(c, sid: str) -> str:
    c.send_surface(sid, "echo SID=$TERMMESH_SURFACE_ID ANSWER=$((40+2))\n")

    def answered():
        text = c.read_terminal_text(sid)
        return "ANSWER=42" in text and DAEMON_ID.search(text)
    return wait_for(answered, 20, f"the shell in {sid} to answer").group(1)


def generator(tag: str, lines: int) -> str:
    # The END line is built at run time, so the echoed command never matches it.
    # No backslashes: send_surface turns a typed \n into Return.
    return ("python3 -c 'import sys;t,n=sys.argv[1],int(sys.argv[2]);"
            "[print(\"%s-%06d\"%(t,i)) for i in range(n)];print(\"E\"+\"ND %s %d\"%(t,n))' "
            f"{tag} {lines}\n")


def produced_bytes(tag: str, lines: int) -> int:
    return lines * (len(tag) + 1 + 6 + 2) + len(f"END {tag} {lines}\r\n")


def check_screen(text: str, tag: str, rows: int, lines_printed: int) -> None:
    end = f"END {tag} {lines_printed}"
    lines = text.splitlines()
    at = next((i for i, line in enumerate(lines) if line.strip() == end), None)
    if at is None:
        fail(f"{tag}: no END line on screen:\n{text}")
    # On the host every non-empty row above END holds a numbered line.
    above = [line.strip() for line in lines[:at] if line.strip()]
    line_re = re.compile(rf"{re.escape(tag)}-(\d{{6}})")
    if not above or any(not line_re.fullmatch(line) for line in above):
        fail(f"{tag}: a row above END is not a numbered line ({rows} rows):\n{text}")
    nums = [int(line_re.fullmatch(line).group(1)) for line in above]
    if nums[-1] != lines_printed - 1:
        fail(f"{tag}: the last line before END is {nums[-1]}, not {lines_printed - 1}")
    for a, b in zip(nums, nums[1:]):
        if b != a + 1:
            fail(f"{tag}: line {a} is followed by {b} on screen")


def main() -> int:
    if os.environ.get("TERMMESH_E2E_RELAY_LOAD") != "1":
        print("SKIP: set TERMMESH_E2E_RELAY_LOAD=1 to run the 600 s relay load test")
        return 0
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    status = dcall("daemon.status")
    daemon_pid = int(status["pid"])
    app_pid = int(status.get("owner_pid") or 0)
    if not app_pid:
        fail(f"daemon.status has no owner_pid: {status!r}")
    old_setting = defaults_read()
    opened = []
    try:
        set_enabled(True)
        with termmesh(SOCKET_PATH) as c:
            c.new_workspace()
            time.sleep(0.5)
            ws = c.current_workspace()
            try:
                c.wait_for_terminal_text(c.list_surfaces(ws)[0][1], timeout_s=15)
                panes = []
                for _ in range(PANES):
                    sid = c.new_split("right" if len(panes) % 2 == 0 else "down")
                    opened.append(sid)
                    panes.append({"panel": sid, "id": ask_id(c, sid)})
                live = sessions(c)
                for p in panes:
                    if p["id"] not in live:
                        fail(f"pane {p['panel']} has no relay session for {p['id']}")
                print(f"{PANES} relay panes; daemon pid={daemon_pid} app pid={app_pid}; "
                      f"{LINES} lines per pane per round for {DURATION_S:.0f}s")

                heals = 0
                gap_rounds = 0
                history = []
                peak = {"app": 0.0, "daemon": 0.0}
                started = time.time()
                rnd = 0
                while rnd == 0 or time.time() - started < DURATION_S:
                    rnd += 1
                    before = {p["id"]: counters(sessions(c)[p["id"]]) for p in panes}
                    for p in panes:
                        c.send_surface(p["panel"], "clear\n")
                    time.sleep(0.5)
                    t0 = time.time()
                    stopped = bool(STOP_EVERY) and rnd % STOP_EVERY == 0
                    for i, p in enumerate(panes):
                        p["tag"] = f"R{rnd}P{i}"
                        p["lines"] = STOP_LINES if stopped else LINES
                        c.send_surface(p["panel"], generator(p["tag"], p["lines"]))
                    if stopped:
                        time.sleep(STOP_AFTER_S)
                        with app_stopped(app_pid):
                            time.sleep(STOP_S)
                    for p in panes:
                        try:
                            wait_for(lambda: f"END {p['tag']} {p['lines']}" in c.read_terminal_text(p["panel"]),
                                     ROUND_TIMEOUT_S, f"{p['tag']} to finish")
                        except termmeshError:
                            for q in panes:
                                grid = c.read_grid(q["panel"]) or {}
                                print(f"DIAG {q.get('tag')} cols={grid.get('cols')} rows={grid.get('rows')} "
                                      f"screen tail={c.read_terminal_text(q['panel'])[-400:]!r}")
                            raise
                    elapsed = time.time() - t0

                    def settled_counters():
                        return {p["id"]: counters(sessions(c)[p["id"]]) for p in panes}
                    # A heal fires after its debounce; wait until no counter moves.
                    last = settled_counters()
                    quiet_since = time.time()
                    while time.time() - quiet_since < SETTLE_S:
                        time.sleep(0.25)
                        cur = settled_counters()
                        if cur != last:
                            last, quiet_since = cur, time.time()
                    now = sessions(c)
                    for p in panes:
                        row = now.get(p["id"])
                        if not row or row.get("torn_down"):
                            fail(f"{p['tag']}: the relay session ended: {row!r}")
                        a, b = before[p["id"]], counters(row)
                        if b["dropped"] != a["dropped"]:
                            fail(f"{p['tag']}: bytes_dropped {a['dropped']}->{b['dropped']}")
                        if b["gaps"] != a["gaps"] or b["generation"] != a["generation"]:
                            gap_rounds += 1
                            heals += 1 if b["generation"] != a["generation"] else 0
                            print(f"{p['tag']}: gaps {a['gaps']}->{b['gaps']}, generation "
                                  f"{a['generation']}->{b['generation']}, reconnects "
                                  f"{a['reconnects']}->{b['reconnects']}", flush=True)
                        else:
                            got = b["received"] - a["received"]
                            want = produced_bytes(p["tag"], p["lines"])
                            if got < want:
                                fail(f"{p['tag']}: received {got} bytes, the generator wrote {want}")
                        grid = c.read_grid(p["panel"]) or {}
                        check_screen(c.read_terminal_text(p["panel"]), p["tag"], int(grid.get("rows") or 0), p["lines"])
                    rss = {"app": rss_mb(app_pid), "daemon": rss_mb(daemon_pid)}
                    peak = {k: max(peak[k], rss[k]) for k in rss}
                    history.append((time.time() - started, rss))
                    if rnd == 1 or rnd % 25 == 0:
                        print(f"round {rnd}: {elapsed:.1f}s, rss app {rss['app']} MB daemon {rss['daemon']} MB", flush=True)

                end_rss = {"app": rss_mb(app_pid), "daemon": rss_mb(daemon_pid)}
                half = history[-1][0] / 2
                mid_rss = next(r for t, r in history if t >= half)
                second_half = [r for t, r in history if t >= half] + [end_rss]
                top = {k: max(r[k] for r in second_half) for k in end_rss}
                growth = {k: round(top[k] - mid_rss[k], 1) for k in end_rss}
                memory = (dcall("peer.surface_memory") or {}).get("surfaces") or []
                print(f"daemon surface memory: {memory}")
                print(f"RSS after round 1 {history[0][1]}, at half time {mid_rss}, end {end_rss}, second-half top {top}, "
                      f"peak {peak}, second-half growth {growth} "
                      f"(allowed app +{APP_RSS_SLACK_MB} MB, daemon +{DAEMON_RSS_SLACK_MB} MB); "
                      f"{rnd} rounds in {time.time() - started:.0f}s; "
                      f"{gap_rounds} pane rounds with a gap, {heals} with a heal")
                if growth["app"] > APP_RSS_SLACK_MB:
                    fail(f"app RSS grew {growth['app']} MB")
                if growth["daemon"] > DAEMON_RSS_SLACK_MB:
                    fail(f"daemon RSS grew {growth['daemon']} MB")
            finally:
                for s in opened:
                    try:
                        c.close_surface(s)
                    except termmeshError:
                        pass
                try:
                    c.close_workspace(ws)
                except termmeshError:
                    pass
    finally:
        defaults_restore(old_setting)
    if heals == 0:
        print("SKIP: no heal happened, so the screen after a heal was not checked")
        return 0
    print("PASS: after every heal the relay panes showed the host's screen")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
