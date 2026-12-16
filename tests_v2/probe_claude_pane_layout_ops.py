#!/usr/bin/env python3
"""Experiment, not a regression test: which layout operation makes a
daemon-owned pane running Claude Code differ from the daemon's screen."""

import os
import re
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
DAEMON_ID = re.compile(r"\bSID=([0-9a-f]{32})\b")
TRUSTED_DIR = os.path.expanduser("~/work")


def tm_agent() -> str:
    cli = os.environ.get("TERMMESH_CLI", "")
    for cand in (Path(cli).parent / "tm-agent", Path(cli).parent.parent / "Resources/bin/tm-agent"):
        if cand.exists():
            return str(cand)
    found = subprocess.run(["/usr/bin/find", str(Path(cli).parents[2]), "-name", "tm-agent"], capture_output=True, text=True)
    path = found.stdout.splitlines()[0] if found.stdout else ""
    if not path:
        raise termmeshError(f"tm-agent not found near {cli!r}")
    return path


def rows(text: str) -> list:
    out = [line.rstrip() for line in text.split("\n")]
    while out and not out[-1]:
        out.pop()
    return out


def daemon_rows(agent: str, peer: str, daemon_sid: str) -> list:
    r = subprocess.run(
        [agent, "peer", "snapshot", "--socket", peer, "--surface-id", daemon_sid],
        capture_output=True, text=True, timeout=20,
    )
    if r.returncode != 0:
        raise termmeshError(f"peer snapshot failed: {r.stderr[:200]}")
    return rows(r.stdout)


def app_rows(c, sid: str) -> list:
    res = c.read_grid(sid)
    if not res.get("ok"):
        raise termmeshError(f"read_grid failed: {res}")
    return rows(str(res.get("grid_text") or ""))


def differences(c, sid, agent, peer, daemon_sid) -> list:
    """Rows where the app and the daemon differ, compared from the bottom."""
    best = None
    for _ in range(4):
        a, d = app_rows(c, sid), daemon_rows(agent, peer, daemon_sid)
        n = min(len(a), len(d), 90)
        diff = [(i, a[len(a) - n + i], d[len(d) - n + i]) for i in range(n) if a[len(a) - n + i] != d[len(d) - n + i]]
        if best is None or len(diff) < len(best):
            best = diff
        if not diff:
            break
        time.sleep(0.7)
    return best


def main() -> int:
    base = DAEMON_SOCKET[:-len(".sock")] if DAEMON_SOCKET.endswith(".sock") else DAEMON_SOCKET
    peer = base + "-peer.sock"
    agent = tm_agent()
    old = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
    broken = []
    try:
        with termmesh(SOCKET_PATH) as c:
            ws = c.new_workspace()
            first = c.list_surfaces(ws)[0][1]
            c.wait_for_terminal_text(first, timeout_s=15)
            res = c._call("surface.split", {"surface_id": first, "direction": "right", "focus": True}) or {}
            sid = res["surface_id"]
            c.send_surface(sid, "echo SID=$TERMMESH_SURFACE_ID\n")
            deadline = time.time() + 20
            daemon_sid = None
            while time.time() < deadline and not daemon_sid:
                m = DAEMON_ID.search(c.read_terminal_text(sid))
                daemon_sid = m.group(1) if m else None
                time.sleep(0.2)
            if not daemon_sid:
                raise termmeshError("no daemon-owned shell")
            pane = [p for p in c.list_panes() if p[3]][0][1]
            c.send_surface(sid, f"cd {TRUSTED_DIR} && ~/.local/bin/claude\n")
            deadline = time.time() + 90
            while time.time() < deadline:
                text = c.read_terminal_text(sid)
                if "shift+tab to cycle" in text or "shortcuts" in text:
                    break
                time.sleep(0.5)
            else:
                raise termmeshError("claude did not start:\n" + "\n".join(rows(c.read_terminal_text(sid))[-12:]))
            time.sleep(3)
            grid = c.read_grid(sid)
            print(f"claude up: grid {grid.get('rows')}x{grid.get('cols')}")
            print("bottom rows:\n" + "\n".join(app_rows(c, sid)[-6:]))

            def split_close(direction, hold):
                r = c._call("surface.split", {"surface_id": sid, "direction": direction, "focus": False}) or {}
                time.sleep(hold)
                c.close_surface(r["surface_id"])

            def tab_in_pane(hold):
                other = c.new_surface(pane=pane)
                time.sleep(hold)
                c.close_surface(other)
                c.focus_surface(sid)

            def other_workspace(hold):
                ws2 = c.new_workspace()
                time.sleep(hold)
                c.select_workspace(ws)
                c.close_workspace(ws2)

            def resize_back(direction, back, amount):
                c.resize_pane(pane, direction, amount)
                c.resize_pane(pane, back, amount)

            def wait_idle(timeout=150):
                deadline = time.time() + timeout
                last, since = None, time.time()
                while time.time() < deadline:
                    text = "\n".join(app_rows(c, sid))
                    if text != last or "esc to interrupt" in text:
                        last, since = text, time.time()
                    elif time.time() - since >= 4:
                        return
                    time.sleep(0.5)
                print("  (wait_idle timed out)")

            def turn(n):
                c.send_surface(sid, f"Reply with the numbers 1 to {n}, one per line, nothing else. Do not use any tool.")
                time.sleep(0.5)
                c.send_surface(sid, "\r")
                time.sleep(3)

            def wheel(up, times):
                for _ in range(times):
                    r = c._call("debug.peer.browse_wheel", {"surface_id": sid, "up": up}) or {}
                    time.sleep(0.15)
                return r

            def turn_plain():
                turn(150); wait_idle()

            def wheel_up_down():
                print("  wheel up:", wheel(True, 6)); time.sleep(1); print("  wheel down:", wheel(False, 10))

            def help_esc():
                c.send_surface(sid, "/help"); time.sleep(0.5); c.send_surface(sid, "\r"); time.sleep(2.5)
                c.send_key_surface(sid, "escape"); time.sleep(1)

            def long_input():
                c.send_surface(sid, "word " * 120); time.sleep(1.5)
                c.send_key_surface(sid, "ctrl+c"); time.sleep(1)

            def turn_with_layout():
                turn(300)
                for i in range(8):
                    split_close("down" if i % 2 else "right", 0.0); time.sleep(0.4)
                wait_idle()

            def turn_with_wheel():
                turn(300)
                for _ in range(4):
                    wheel(True, 3); time.sleep(0.3); wheel(False, 5); time.sleep(0.3)
                wait_idle()

            def turn_with_workspace():
                turn(300)
                for _ in range(3):
                    other_workspace(0.8); time.sleep(0.3)
                wait_idle()

            ops = [
                ("turn: 150 lines", turn_plain),
                ("wheel up 6 + down 10", wheel_up_down),
                ("/help + escape", help_esc),
                ("long input + ctrl+c", long_input),
                ("turn 300 lines + split/close while streaming", turn_with_layout),
                ("turn 300 lines + wheel while streaming", turn_with_wheel),
                ("turn 300 lines + other workspace while streaming", turn_with_workspace),
                ("tab in the pane + close hold=1.0", lambda: tab_in_pane(1.0)),
            ]

            base_diff = differences(c, sid, agent, peer, daemon_sid)
            print(f"baseline differing rows: {len(base_diff)}")
            for i, a, d in base_diff:
                print(f"  row {i}: app={a[:90]!r}\n          dmn={d[:90]!r}")

            for name, op in ops:
                try:
                    op()
                except termmeshError as exc:
                    print(f"OP {name}: could not run: {exc}")
                    continue
                time.sleep(2.0)
                diff = differences(c, sid, agent, peer, daemon_sid)
                grid = c.read_grid(sid)
                print(f"OP {name}: differing rows {len(diff)} (grid {grid.get('rows')}x{grid.get('cols')})")
                if diff:
                    broken.append(name)
                    for i, a, d in diff[:6]:
                        print(f"  row {i}: app={a[:90]!r}\n          dmn={d[:90]!r}")
                    c.send_surface(sid, "\x0c")
                    time.sleep(2.0)
                    print(f"  after Ctrl+L: differing rows {len(differences(c, sid, agent, peer, daemon_sid))}")

            c.send_surface(sid, "/exit\n")
            time.sleep(2)
            c.close_workspace(ws)
    finally:
        if old.returncode != 0:
            subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
        else:
            subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true" if old.stdout.strip() == "1" else "false"])
    print(f"PROBE RESULT: broken by {broken or 'nothing'}")
    return 1 if broken else 0


if __name__ == "__main__":
    raise SystemExit(main())
