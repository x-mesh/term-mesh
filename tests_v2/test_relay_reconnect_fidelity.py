#!/usr/bin/env python3
"""A relay pane shows the same screen, colors and scrollback included, after
its connection comes back.

With `terminal.daemonOwnedPanes.enabled`, Cmd+T opens a shell in the E2E daemon
that the app shows through a relay. The shell prints LINES styled lines, more
than the pane is tall, so most of them are in the scrollback. The test reads
the pane's screen with `debug.peer.read_grid` `vt_rows` (VT text with each
cell's SGR), turns every `FID-` line into runs of (attributes, text), and
compares that snapshot at three points:

1. before any reconnect;
2. after `debug.peer.pane_relay` `drop` closes the pane's transport the way an
   unexpected EOF does, and the relay reconnects (its generation advances);
3. after `daemon.replace` swaps the daemon for a copy of its own binary, which
   ends every connection, and the relay reconnects again.

Each snapshot must equal the first, line for line and run for run. The pane
must also take input after each reconnect.
"""

import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError, daemon_call

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"

LINES = 300
# Rows of screen to read: every styled line plus the prompt and the probes.
VT_ROWS = LINES + 100

ESCAPE_RE = re.compile(r"\x1b(?:\[([0-9;:?<>=]*)([@-~])|\][^\x07\x1b]*(?:\x07|\x1b\\)|[@-Z\\-_])")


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


def image_path(pid: int) -> str:
    out = subprocess.run(
        ["lsof", "-a", "-p", str(pid), "-d", "txt", "-Fn"],
        capture_output=True, text=True,
    ).stdout
    for line in out.splitlines():
        if line.startswith("n") and "term-meshd" in line:
            return os.path.realpath(line[1:])
    return ""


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


# ---------------------------------------------------------------------------
# The styled fixture and its parse
# ---------------------------------------------------------------------------

def fixture_bytes() -> bytes:
    """LINES lines, each with a different mix of SGR: basic, bright, 256 and
    true colors, backgrounds, and bold/faint/italic/underline/inverse/strike."""
    styles = [
        "31", "1;32", "3;33", "4;34", "7;35", "9;36", "2;37",
        "91", "1;92", "44", "30;103", "1;4;31;47",
    ]
    out = []
    for i in range(LINES):
        first = styles[i % len(styles)]
        idx = (i * 7) % 256
        r, g, b = (i * 37) % 256, (i * 91) % 256, (i * 53) % 256
        out.append(
            f"\x1b[{first}mFID-{i:03d}-a\x1b[0m plain "
            f"\x1b[38;5;{idx}mp{idx}\x1b[0m "
            f"\x1b[38;2;{r};{g};{b};48;5;{(idx + 128) % 256}mrgb\x1b[0m "
            f"\x1b[1;3;4mend\x1b[0m"
        )
    return ("\r\n".join(out) + "\r\n").encode()


def _color(params: list, i: int):
    """Reads the color that starts at params[i] (38/48/58). Returns the color
    and how many params it used."""
    if i + 1 < len(params) and params[i + 1] == "5" and i + 2 < len(params):
        return ("i", int(params[i + 2] or 0)), 3
    if i + 1 < len(params) and params[i + 1] == "2" and i + 4 < len(params):
        return ("rgb", int(params[i + 2] or 0), int(params[i + 3] or 0), int(params[i + 4] or 0)), 5
    return None, 1


def _colon_color(sub: list):
    # 38:5:n, 38:2:r:g:b or 38:2::r:g:b (empty color space)
    if len(sub) >= 3 and sub[1] == "5":
        return ("i", int(sub[2] or 0))
    if len(sub) >= 5 and sub[1] == "2":
        rgb = sub[-3:]
        return ("rgb", int(rgb[0] or 0), int(rgb[1] or 0), int(rgb[2] or 0))
    return None


def apply_sgr(state: dict, seq: str) -> None:
    params = seq.split(";") if seq else ["0"]
    i = 0
    while i < len(params):
        p = params[i]
        if ":" in p:
            sub = p.split(":")
            head = sub[0]
            if head in ("38", "48", "58"):
                state[{"38": "fg", "48": "bg", "58": "ul_color"}[head]] = _colon_color(sub)
            elif head == "4":
                state["underline"] = int(sub[1] or 0) if len(sub) > 1 else 1
            i += 1
            continue
        n = int(p or 0)
        if n == 0:
            state.clear()
        elif n == 1:
            state["bold"] = True
        elif n == 2:
            state["faint"] = True
        elif n == 22:
            state.pop("bold", None)
            state.pop("faint", None)
        elif n == 3:
            state["italic"] = True
        elif n == 23:
            state.pop("italic", None)
        elif n == 4:
            state["underline"] = 1
        elif n == 24:
            state.pop("underline", None)
        elif n in (5, 6):
            state["blink"] = True
        elif n == 25:
            state.pop("blink", None)
        elif n == 7:
            state["inverse"] = True
        elif n == 27:
            state.pop("inverse", None)
        elif n == 8:
            state["invisible"] = True
        elif n == 28:
            state.pop("invisible", None)
        elif n == 9:
            state["strike"] = True
        elif n == 29:
            state.pop("strike", None)
        elif n == 53:
            state["overline"] = True
        elif n == 55:
            state.pop("overline", None)
        elif 30 <= n <= 37:
            state["fg"] = ("i", n - 30)
        elif 90 <= n <= 97:
            state["fg"] = ("i", n - 90 + 8)
        elif n == 39:
            state.pop("fg", None)
        elif 40 <= n <= 47:
            state["bg"] = ("i", n - 40)
        elif 100 <= n <= 107:
            state["bg"] = ("i", n - 100 + 8)
        elif n == 49:
            state.pop("bg", None)
        elif n == 59:
            state.pop("ul_color", None)
        elif n in (38, 48, 58):
            color, used = _color(params, i)
            state[{38: "fg", 48: "bg", 58: "ul_color"}[n]] = color
            i += used
            continue
        i += 1
    for key in [k for k, v in state.items() if v is None]:
        state.pop(key)


def styled_lines(vt: str) -> list:
    """Splits VT text into lines of runs [(attributes, text)], with the SGR
    state carried across lines the way a terminal carries it."""
    state: dict = {}
    lines = []
    runs: list = []

    def add(text: str) -> None:
        attrs = tuple(sorted(state.items()))
        if runs and runs[-1][0] == attrs:
            runs[-1] = (attrs, runs[-1][1] + text)
        else:
            runs.append((attrs, text))

    pos = 0
    for m in ESCAPE_RE.finditer(vt):
        chunk = vt[pos:m.start()]
        pos = m.end()
        for k, part in enumerate(chunk.replace("\r", "").split("\n")):
            if k:
                lines.append(runs)
                runs = []
            if part:
                add(part)
        if m.group(2) == "m":
            apply_sgr(state, m.group(1))
    for k, part in enumerate(vt[pos:].replace("\r", "").split("\n")):
        if k:
            lines.append(runs)
            runs = []
        if part:
            add(part)
    lines.append(runs)
    return lines


def fixture_snapshot(vt: str) -> list:
    snap = []
    for runs in styled_lines(vt):
        text = "".join(t for _a, t in runs)
        if text.startswith("FID-"):
            # Trailing blanks are padding, not content.
            while runs and runs[-1][1].strip() == "" and not runs[-1][0]:
                runs = runs[:-1]
            if runs:
                runs = runs[:-1] + [(runs[-1][0], runs[-1][1].rstrip())]
            snap.append(runs)
    return snap


def describe(runs: list) -> str:
    return " | ".join(f"{dict(a)}:{t!r}" for a, t in runs)


# ---------------------------------------------------------------------------


def read_vt(c, sid: str) -> str:
    res = c._call("debug.peer.read_grid", {"surface_id": sid, "vt_rows": VT_ROWS}) or {}
    if not res.get("ok") or "grid_vt" not in res:
        fail(f"read_grid did not return grid_vt: {res!r}")
    return res["grid_vt"]


def relay_generation(c, sid: str) -> int:
    res = c._call("debug.peer.pane_relay", {"surface_id": sid}) or {}
    if not res.get("ok"):
        fail(f"pane_relay status: {res!r}")
    return int(res["generation"])


def check_relay_refusals(c) -> None:
    """`debug.peer.pane_relay` answers ok: false for a surface the app holds
    without a relay, as for one it does not know, and refuses an unknown
    action, so the drop below cannot pass vacuously."""
    browser = c.new_surface(panel_type="browser", url="about:blank")
    try:
        for sid, what in ((browser, "a browser surface"), (str(uuid.uuid4()), "an unknown surface")):
            res = c._call("debug.peer.pane_relay", {"surface_id": sid}) or {}
            if res.get("ok") is not False or res.get("error") != "no_relay":
                fail(f"pane_relay for {what}: {res!r}")
        try:
            res = c._call("debug.peer.pane_relay", {"surface_id": browser, "action": "cut"})
        except termmeshError as error:
            if "action must be status or drop" not in str(error):
                fail(f"pane_relay refused an unknown action with: {error}")
        else:
            fail(f"pane_relay accepted an unknown action: {res!r}")
    finally:
        c.close_surface(browser)


def check_same(c, sid: str, reference: list, when: str) -> None:
    def matches():
        snap = fixture_snapshot(read_vt(c, sid))
        return snap if len(snap) == len(reference) else None
    try:
        snap = wait_for(matches, 15, f"all {len(reference)} styled lines {when}")
    except termmeshError:
        snap = fixture_snapshot(read_vt(c, sid))
        fail(f"{when}: {len(snap)} styled lines on screen, expected {len(reference)}")
    for i, (before, after) in enumerate(zip(reference, snap)):
        if before != after:
            fail(f"{when}: line {i} differs\n before: {describe(before)}\n after:  {describe(after)}")
    print(f"{when}: {len(snap)} styled lines match, colors and attributes included")


def check_input(c, sid: str, token: str) -> None:
    c.send_surface(sid, f"echo {token}-$((40+2))\n")
    wait_for(lambda: f"{token}-42" in c.read_terminal_text(sid), 15, f"the pane to answer {token}")


def main() -> int:
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    before = dcall("daemon.status")
    daemon_pid = int(before["pid"])
    old_image = image_path(daemon_pid)
    if not old_image:
        fail(f"cannot read the image of daemon pid {daemon_pid}")

    old_setting = defaults_read()
    scratch = Path(os.path.realpath(tempfile.mkdtemp(prefix="fid-e2e-")))
    try:
        fixture = scratch / "styled.txt"
        fixture.write_bytes(fixture_bytes())
        new_image = scratch / "term-meshd"
        shutil.copy2(old_image, new_image)
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
        with termmesh(SOCKET_PATH) as c:
            ws = c.new_workspace()
            try:
                time.sleep(0.5)
                if c.current_workspace() != ws:
                    fail(f"the new workspace {ws} is not the selected one")
                run(c, ws, daemon_pid, fixture, new_image)
            finally:
                try:
                    c.close_workspace(ws)
                except termmeshError:
                    pass
    finally:
        defaults_restore(old_setting)
        restore_image(daemon_pid, old_image, new_image, scratch)
    return 0


def restore_image(daemon_pid: int, old_image: str, new_image: Path, scratch: Path) -> None:
    """Put the daemon back on its own binary, then delete the copy.

    A daemon still running the copy keeps `scratch`, and the path is printed,
    so a failed restore leaves the E2E daemon working and the copy findable.
    """
    if image_path(daemon_pid) == str(new_image):
        def serving():
            try:
                return dcall("daemon.status")
            except termmeshError:
                return None
        # Right after an exec the image has changed but the socket refuses
        # connections until the new image listens; a request then is lost.
        try:
            wait_for(serving, 30, "the replaced daemon to answer")
        except termmeshError:
            print(f"WARN: daemon does not answer; keeping {scratch}")
            return
        try:
            dcall("daemon.replace", {"binary": old_image}, timeout=120)
        except termmeshError as exc:
            # A replacement closes the socket instead of answering.
            if "daemon RPC error" in str(exc):
                print(f"WARN: daemon refused to go back to {old_image}: {exc}")
        try:
            wait_for(lambda: image_path(daemon_pid) == old_image, 30, "the daemon's own image")
        except termmeshError:
            print(f"WARN: daemon still runs {image_path(daemon_pid)!r}; keeping {scratch}")
            return
    shutil.rmtree(scratch, ignore_errors=True)


def run(c, ws: str, daemon_pid: int, fixture: Path, new_image: Path) -> None:
    check_relay_refusals(c)
    count0 = daemon_surfaces()
    ids0 = {sid for _i, sid, _f in c.list_surfaces(ws)}
    c.activate_app()
    c.simulate_shortcut("cmd+t")
    sid = wait_for(
        lambda: next((s for _i, s, _f in c.list_surfaces(ws) if s not in ids0), None),
        10, "the Cmd+T pane")
    wait_for(lambda: daemon_surfaces() > count0, 15, "a daemon-owned shell")
    check_input(c, sid, "READY")

    c.send_surface(sid, f"clear; cat '{fixture}'; echo STYLED-$((40+2))\n")
    wait_for(lambda: "STYLED-42" in c.read_terminal_text(sid), 20, "the styled lines")
    reference = wait_for(
        lambda: (lambda s: s if len(s) == LINES else None)(fixture_snapshot(read_vt(c, sid))),
        15, f"{LINES} styled lines before any reconnect")
    colored = sum(1 for runs in reference if any(dict(a).get("fg") for a, _t in runs))
    if colored < LINES:
        fail(f"only {colored} of {LINES} lines read with a color; the parse sees no SGR")
    rows = (c._call("debug.peer.read_grid", {"surface_id": sid}) or {}).get("rows") or 0
    if rows and rows >= LINES:
        fail(f"the pane has {rows} rows; the fixture does not reach the scrollback")
    print(f"before: {LINES} styled lines, {LINES - rows if rows else '?'} of them in scrollback")

    # 1. The transport drops and the relay reconnects.
    gen = relay_generation(c, sid)
    res = c._call("debug.peer.pane_relay", {"surface_id": sid, "action": "drop"}) or {}
    if not res.get("ok"):
        fail(f"pane_relay drop: {res!r}")
    wait_for(lambda: relay_generation(c, sid) > gen, 30, "the relay to reconnect after the drop")
    check_input(c, sid, "AFTER-DROP")
    check_same(c, sid, reference, "after a dropped transport")

    # 2. The daemon is replaced in place, which ends every connection.
    gen = relay_generation(c, sid)
    try:
        reply = dcall("daemon.replace", {"binary": str(new_image)}, timeout=120)
        print(f"daemon.replace replied: {reply!r}")
    except termmeshError as exc:
        # The daemon answers only a refusal; a replacement closes the socket.
        if "daemon RPC error" in str(exc):
            fail(f"daemon refused: {exc}")
    wait_for(lambda: (lambda s: s if s.get("adopted_surfaces") is not None else None)(
        dcall("daemon.status")), 30, "the new image")
    if int(dcall("daemon.status")["pid"]) != daemon_pid:
        fail("the daemon was restarted, not replaced")
    if image_path(daemon_pid) != str(new_image):
        fail(f"daemon image is {image_path(daemon_pid)!r}, expected {new_image}")
    wait_for(lambda: relay_generation(c, sid) > gen, 30, "the relay to reconnect after the replacement")
    check_input(c, sid, "AFTER-REPLACE")
    check_same(c, sid, reference, "after daemon.replace")

    print("PASS: a relay pane keeps its colors and scrollback across a dropped transport and daemon.replace")


if __name__ == "__main__":
    raise SystemExit(main())
