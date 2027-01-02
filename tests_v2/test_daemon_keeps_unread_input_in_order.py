#!/usr/bin/env python3
"""Input that a shell has not read yet stays whole and in order.

The pane's shell reads nothing for its first seconds, and then copies its input
to a file. Meanwhile more lines than a PTY holds go into the pane, its
connection is dropped or its daemon is replaced, and typing goes on. The file
must then hold every line once and in order.
"""

import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_daemon_live_replace_owned_pane import (
    DEFAULTS_DOMAIN, ENABLED_KEY, SOCKET_PATH, daemon_surfaces, dcall,
    defaults_read, defaults_restore, fail, image_path, wait_for,
)

PASTED_LINES = 400
SHELL_WAITS = 12


def open_late_reader(c, typed: Path) -> str:
    c.new_workspace()
    time.sleep(0.5)
    ws = c.current_workspace()
    count0 = daemon_surfaces()
    ids0 = {sid for _i, sid, _f in c.list_surfaces(ws)}
    c.activate_app()
    c.simulate_shortcut("cmd+t")
    sid = wait_for(
        lambda: next((s for _i, s, _f in c.list_surfaces(ws) if s not in ids0), None),
        10, "the Cmd+T pane")
    wait_for(lambda: daemon_surfaces() > count0, 15, "a daemon-owned shell")
    c.send_surface(sid, "echo READY-$((40+2))\n")
    wait_for(lambda: "READY-42" in c.read_terminal_text(sid), 15, "the shell to answer")
    c.send_surface(sid, f"stty raw -echo; touch {typed}; sleep {SHELL_WAITS}; exec cat > {typed}\n")
    wait_for(typed.exists, 10, "the shell to stop reading")
    time.sleep(0.3)
    return sid


def drop(c, sid: str) -> None:
    res = c._call("debug.peer.pane_relay", {"surface_id": sid, "action": "drop"}) or {}
    if not res.get("ok"):
        fail(f"drop: {res!r}")


def replace(pid: int, images: list) -> None:
    target = next(str(image) for image in images if str(image) != image_path(pid))
    try:
        dcall("daemon.replace", {"binary": target}, timeout=60)
    except termmeshError as exc:
        # A replacement that works ends this connection without an answer.
        if "Expecting value" not in str(exc):
            raise
    wait_for(lambda: image_path(pid) == target, 20, "the new image", 0.05)
    wait_for(lambda: dcall("daemon.status", timeout=3), 20, "the new image to answer", 0.05)


def check(c, name: str, typed: Path, interrupt) -> None:
    sid = open_late_reader(c, typed)
    started = time.time()
    sent: list = []

    def type_lines(count: int) -> None:
        lines = [f"L{n:06d}" for n in range(len(sent), len(sent) + count)]
        c.send_surface(sid, "".join(f"{line}\n" for line in lines))
        sent.extend(lines)

    for _ in range(2):
        type_lines(PASTED_LINES)
        time.sleep(0.2)
        interrupt(sid)
        for _ in range(25):
            type_lines(1)
            time.sleep(0.02)
    if typed.stat().st_size or time.time() - started > SHELL_WAITS - 1:
        fail(f"{name}: the shell read before every interruption was over")
    want = "".join(f"{line}\n" for line in sent)
    try:
        wait_for(lambda: typed.stat().st_size >= len(want), 30, "all input")
    except termmeshError as exc:
        print(exc)
    # One more look: input that arrives twice comes after the rest.
    time.sleep(0.5)
    text = typed.read_text(errors="replace")
    if text != want:
        got = text.split("\n")
        at = next((n for n, pair in enumerate(zip(got, sent)) if pair[0] != pair[1]), min(len(got), len(sent)))
        fail(f"{name}: {len(text)} bytes arrived of {len(want)}, {len(set(sent) - set(got))} lines missing; "
             f"first difference at line {at}: {got[at:at + 3]!r}")
    print(f"{name}: {len(sent)} lines arrived once and in order")


def main() -> int:
    pid = int(dcall("daemon.status")["pid"])
    original = image_path(pid)
    if not original:
        fail(f"cannot read the image of daemon pid {pid}")
    old_setting = defaults_read()
    scratch = Path(os.path.realpath(tempfile.mkdtemp(prefix="unread-e2e-")))
    images = [scratch / name / "term-meshd" for name in ("a", "b")]
    for image in images:
        image.parent.mkdir()
        shutil.copy2(original, image)
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
        with termmesh(SOCKET_PATH) as c:
            check(c, "dropped connection", scratch / "dropped", lambda sid: drop(c, sid))
            check(c, "replaced daemon", scratch / "replaced", lambda _sid: replace(pid, images))
        print("PASS: unread input stayed whole and in order")
    finally:
        defaults_restore(old_setting)
        shutil.rmtree(scratch, ignore_errors=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
