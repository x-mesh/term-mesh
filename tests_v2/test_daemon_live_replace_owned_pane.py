#!/usr/bin/env python3
"""A daemon-owned pane survives `daemon.replace`, and the app reattaches.

With `terminal.daemonOwnedPanes.enabled`, Cmd+T asks the E2E daemon for a
shell and shows it through the relay. The test replaces the daemon with a copy
of its own binary while that shell prints a numbered counter, then checks:

- the daemon keeps its pid, runs the new image, and reports the pane as adopted;
- the shell keeps its pid and a variable set before the replacement;
- the counter has no gap or repeat on screen across the replacement;
- the pane takes input again without the user doing anything;
- the daemon pid is the same 15 s later (the app did not restart it);
- a refused replacement (`/usr/bin/true`) changes nothing.
"""

import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError, daemon_call

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"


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


def counter_values(text: str):
    return [int(m) for m in re.findall(r"^CNT-(\d+)$", text, re.M)]


def check_counter(text: str) -> int:
    vals = counter_values(text)
    if len(vals) < 5:
        fail(f"counter lines on screen: {len(vals)}\n{text[-1500:]}")
    for a, b in zip(vals, vals[1:]):
        if b != a + 1:
            fail(f"counter gap or repeat: {a} -> {b}\n{text[-1500:]}")
    return vals[-1]


def main() -> int:
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    # Every RPC below goes to the runner's own daemon, named by its socket.
    before = dcall("daemon.status")
    daemon_pid = int(before["pid"])
    old_image = image_path(daemon_pid)
    if not old_image:
        fail(f"cannot read the image of daemon pid {daemon_pid}")
    print(f"daemon pid={daemon_pid} version={before.get('version')} image={old_image}")

    old_setting = defaults_read()
    scratch = Path(os.path.realpath(tempfile.mkdtemp(prefix="lu-e2e-")))
    new_image = scratch / "term-meshd"
    shutil.copy2(old_image, new_image)
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
        with termmesh(SOCKET_PATH) as c:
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
            count1 = daemon_surfaces()
            print(f"pane={sid} daemon surfaces {count0} -> {count1}")

            c.send_surface(sid, "export LU_TOKEN=lu$((40+2)); echo PID=$$ TOK=$LU_TOKEN\n")
            m = wait_for(lambda: re.search(r"^PID=(\d+) TOK=lu42$", c.read_terminal_text(sid), re.M),
                         15, "the shell to answer")
            shell_pid = int(m.group(1))
            print(f"shell pid={shell_pid}")

            c.send_surface(sid, "clear; i=0; while :; do echo CNT-$i; i=$((i+1)); sleep 0.1; done\n")
            wait_for(lambda: len(counter_values(c.read_terminal_text(sid))) >= 5, 10, "the counter")

            t0 = time.time()
            try:
                reply = dcall("daemon.replace", {"binary": str(new_image)}, timeout=120)
                print(f"daemon.replace replied: {reply!r}")
            except termmeshError as exc:
                # The daemon answers only a refusal; a replacement closes the socket.
                if "daemon RPC error" in str(exc):
                    fail(f"daemon refused: {exc}")
                print(f"daemon.replace closed the connection: {exc}")

            after = wait_for(lambda: (lambda s: s if s.get("adopted_surfaces") is not None else None)(
                dcall("daemon.status")), 30, "the new image")
            print(f"replaced in {time.time() - t0:.2f}s: {after}")
            if int(after["pid"]) != daemon_pid:
                fail(f"daemon pid changed {daemon_pid} -> {after['pid']}")
            if image_path(daemon_pid) != str(new_image):
                fail(f"daemon image is {image_path(daemon_pid)!r}, expected {new_image}")
            if int(after["adopted_surfaces"]) < count1:
                fail(f"adopted_surfaces={after['adopted_surfaces']} < {count1}")

            # The counter keeps running through the replacement and the reattach.
            last = wait_for(lambda: (lambda v: v[-1] if v else None)(counter_values(c.read_terminal_text(sid))),
                            5, "counter lines")
            wait_for(lambda: counter_values(c.read_terminal_text(sid))[-1] >= last + 30, 20,
                     "the counter to advance after the replacement")
            last = check_counter(c.read_terminal_text(sid))
            print(f"counter consecutive up to {last}")

            c.send_key_surface(sid, "ctrl-c")
            time.sleep(0.3)
            c.send_surface(sid, "clear; echo PID2=$$ TOK2=$LU_TOKEN\n")
            m = wait_for(lambda: re.search(r"^PID2=(\d+) TOK2=(\S*)$", c.read_terminal_text(sid), re.M),
                         15, "the shell to answer after the replacement")
            if int(m.group(1)) != shell_pid or m.group(2) != "lu42":
                fail(f"shell state changed: pid {shell_pid}->{m.group(1)} token={m.group(2)!r}")
            print("shell kept pid and variable")

            time.sleep(15)
            later = dcall("daemon.status")
            if int(later["pid"]) != daemon_pid:
                fail(f"daemon pid changed within 15s: {later['pid']}")
            c.send_surface(sid, "echo LATE-$LU_TOKEN\n")
            wait_for(lambda: "LATE-lu42" in c.read_terminal_text(sid), 10, "input 15s later")

            # A binary that cannot read the handoff is refused and changes nothing.
            refused = None
            try:
                refused = dcall("daemon.replace", {"binary": "/usr/bin/true"}, timeout=60)
            except termmeshError as exc:
                refused = exc
            print(f"refusal: {refused!r}")
            if not (isinstance(refused, termmeshError) and "daemon RPC error" in str(refused)):
                fail(f"/usr/bin/true was not refused: {refused!r}")
            status = dcall("daemon.status")
            if int(status["pid"]) != daemon_pid or image_path(daemon_pid) != str(new_image):
                fail(f"refused replacement changed the daemon: {status}")
            c.send_surface(sid, "echo AFTER-REFUSAL-$$\n")
            wait_for(lambda: f"AFTER-REFUSAL-{shell_pid}" in c.read_terminal_text(sid), 10,
                     "input after the refusal")
            print("PASS")
    finally:
        defaults_restore(old_setting)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
