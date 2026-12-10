#!/usr/bin/env python3
"""After a relay heal, a daemon-owned pane shows the host's screen.

With terminal.daemonOwnedPanes.enabled, surface.split gives a pane whose shell
runs in the E2E daemon and reaches the app through a relay. The test first
prints a short round with the app running and records how many numbered rows
sit above the END line: the screen the host has after that output.

Then, for each release point, it sends a generator, stops the app, and lets the
shell print STOP_LINES lines (about 65 MB, far more than the relay path
holds for one viewer) while the app cannot read. The generator writes
a marker file halfway and when it is done, so the test resumes the app either
in the middle of the output or after it, without calling the app while it is
stopped. The relay then lags and the app heals.

For each round it checks:

- the relay's bytes_dropped did not change;
- a heal happened (the session generation changed);
- once the counters settle, END is on the screen, every row above it holds
  consecutive numbers ending at the last line, and the number of those rows
  equals the baseline round's: the screen the host has.

Lines that scrolled past while the relay lagged can be missing from the middle
of the scrollback; that is allowed. The visible screen must match the host.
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

BASELINE_LINES = 3000
# The relay path buffers about 12 MiB before the daemon's broadcast drops
# output for a viewer: the connection's send queue (128 envelopes of up to
# 64 KiB), the broadcast (64 chunks) and the socket. Half of this run is
# about 32 MiB, well past that.
STOP_LINES = 5000000
ROUNDS = 3
RELEASES = ("half", "done")
OUTPUT_TIMEOUT_S = 120
HEAL_TIMEOUT_S = 30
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


def session_hex(value: str) -> str:
    try:
        raw = base64.b64decode(value or "", validate=True)
    except (binascii.Error, ValueError):
        return ""
    return raw.hex() if len(raw) == 16 else ""


def counters(c, sid_hex: str) -> dict:
    rows = c.peer_pane_status().get("pane_sessions") or []
    row = next((r for r in rows if session_hex(r.get("surface_id")) == sid_hex), None)
    if not row or row.get("torn_down"):
        fail(f"the relay session for {sid_hex} ended: {row!r}")
    io = row.get("io") or {}
    tel = row.get("relay_telemetry") or {}
    return {
        "dropped": io.get("bytes_dropped", 0),
        "generation": io.get("session_generation"),
        "gaps": tel.get("receiver_gap_count", 0),
    }


def ask_id(c, sid: str) -> str:
    c.send_surface(sid, "echo SID=$TERMMESH_SURFACE_ID ANSWER=$((40+2))\n")

    def answered():
        text = c.read_terminal_text(sid)
        return "ANSWER=42" in text and DAEMON_ID.search(text)
    return wait_for(answered, 20, f"the shell in {sid} to answer").group(1)


def generator(tag: str, lines: int, marker: str) -> str:
    # Writes marker.half halfway and marker.done after END. The END line is
    # built at run time so the echoed command never matches it. No
    # backslashes: send_surface turns a typed \n into Return.
    return ("python3 -c 'import sys;t,n,m=sys.argv[1],int(sys.argv[2]),sys.argv[3];"
            "[print(\"%s-%07d\"%(t,i)) for i in range(n//2)];sys.stdout.flush();open(m+\".half\",\"w\").close();"
            "[print(\"%s-%07d\"%(t,i)) for i in range(n//2,n)];print(\"E\"+\"ND %s %d\"%(t,n));sys.stdout.flush();"
            "open(m+\".done\",\"w\").close()' "
            f"{tag} {lines} {marker}\n")


def numbered_rows(text: str, tag: str, lines: int) -> int:
    """END is on the screen and every non-empty row above it is the next
    numbered line, ending at lines-1. Returns how many such rows there are."""
    end = f"END {tag} {lines}"
    rows = text.splitlines()
    at = next((i for i, row in enumerate(rows) if row.strip() == end), None)
    if at is None:
        fail(f"{tag}: no END line on screen:\n{text}")
    line_re = re.compile(rf"{re.escape(tag)}-(\d{{7}})")
    above = [row.strip() for row in rows[:at] if row.strip()]
    if not above or any(not line_re.fullmatch(row) for row in above):
        fail(f"{tag}: a row above END is not a numbered line:\n{text}")
    nums = [int(line_re.fullmatch(row).group(1)) for row in above]
    if nums[-1] != lines - 1:
        fail(f"{tag}: the last line before END is {nums[-1]}, not {lines - 1}:\n{text}")
    for a, b in zip(nums, nums[1:]):
        if b != a + 1:
            fail(f"{tag}: line {a} is followed by {b} on screen:\n{text}")
    return len(nums)


def settle(c, sid_hex: str) -> dict:
    last = counters(c, sid_hex)
    quiet_since = time.time()
    while time.time() - quiet_since < SETTLE_S:
        time.sleep(0.25)
        cur = counters(c, sid_hex)
        if cur != last:
            last, quiet_since = cur, time.time()
    return last


def main() -> int:
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    status = daemon_call("daemon.status", {}, timeout=10, daemon_socket=DAEMON_SOCKET)
    app_pid = int(status.get("owner_pid") or 0)
    if not app_pid:
        fail(f"daemon.status has no owner_pid: {status!r}")
    old_setting = defaults_read()
    marker_dir = Path(f"/tmp/relay-heal-{os.getpid()}")
    marker_dir.mkdir(exist_ok=True)
    opened = []
    try:
        set_enabled(True)
        with termmesh(SOCKET_PATH) as c:
            c.new_workspace()
            time.sleep(0.5)
            ws = c.current_workspace()
            try:
                c.wait_for_terminal_text(c.list_surfaces(ws)[0][1], timeout_s=15)
                panel = c.new_split("right")
                opened.append(panel)
                sid_hex = ask_id(c, panel)

                def run(tag: str, lines: int, stop: str = ""):
                    c.send_surface(panel, "clear\n")
                    time.sleep(0.5)
                    marker = str(marker_dir / tag)
                    before = counters(c, sid_hex)
                    c.send_surface(panel, generator(tag, lines, marker))
                    if stop:
                        time.sleep(0.3)
                        with app_stopped(app_pid):
                            deadline = time.time() + OUTPUT_TIMEOUT_S
                            while time.time() < deadline and not os.path.exists(f"{marker}.{stop}"):
                                time.sleep(0.05)
                            reached = os.path.exists(f"{marker}.{stop}")
                        if not reached:
                            fail(f"{tag}: the shell did not reach {stop} in {OUTPUT_TIMEOUT_S}s while the app was stopped")
                    wait_for(lambda: os.path.exists(f"{marker}.done"), OUTPUT_TIMEOUT_S, f"{tag} to finish printing")
                    if stop:
                        deadline = time.time() + HEAL_TIMEOUT_S
                        while counters(c, sid_hex)["generation"] == before["generation"]:
                            if time.time() > deadline:
                                fail(f"{tag}: no heal within {HEAL_TIMEOUT_S}s after release={stop}: "
                                     f"before {before}, now {counters(c, sid_hex)}")
                            time.sleep(0.2)
                    wait_for(lambda: f"END {tag} {lines}" in c.read_terminal_text(panel),
                             HEAL_TIMEOUT_S, f"END {tag} on screen")
                    after = settle(c, sid_hex)
                    if after["dropped"] != before["dropped"]:
                        fail(f"{tag}: bytes_dropped {before['dropped']}->{after['dropped']}")
                    grid = c.read_grid(panel) or {}
                    print(f"{tag}: release={stop or 'none'} gaps {before['gaps']}->{after['gaps']} "
                          f"generation {before['generation']}->{after['generation']} "
                          f"rows={grid.get('rows')} cols={grid.get('cols')}", flush=True)
                    count = numbered_rows(c.read_terminal_text(panel), tag, lines)
                    print(f"{tag}: {count} numbered rows above END", flush=True)
                    return count, (grid.get("rows"), grid.get("cols"))

                base_count, base_size = run("B0", BASELINE_LINES)
                for rnd in range(1, ROUNDS + 1):
                    for release in RELEASES:
                        count, size = run(f"S{rnd}{release[0].upper()}", STOP_LINES, release)
                        if size != base_size:
                            fail(f"the pane changed size from {base_size} to {size}; the row count is not comparable")
                        if count != base_count:
                            fail(f"after the heal {count} numbered rows are above END; the host has {base_count}")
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
        for f in marker_dir.glob("*"):
            f.unlink()
        marker_dir.rmdir()
    print("PASS: after every heal the relay pane showed the host's screen")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
