#!/usr/bin/env python3
"""A failed restore keeps an app shell's Claude session for the next launch.

test_claude_resume_app_shell_after_relaunch.py covers the launch that works:
the tab gets a daemon shell that reopens the session. When the daemon cannot
take the shell, the tab runs one of the app's own again and Claude is not
reopened. That launch must not use the record up.

The app relaunches with a plain file over the daemon's peer socket, as
test_daemon_fallback_new_terminal.py does, so the restored tab falls back to an
app shell. The file goes away, the app relaunches again, and the session must
come back then.
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_claude_resume_after_daemon_restart import (
    DAEMON_PANES_KEY, FAKE_CLAUDE_C, RESUME_KEY, SOCKET_PATH, argv_lines, defaults_read,
    defaults_restore, defaults_write_bool, fail, outcome_for, recorded, wait_for,
)
from test_daemon_fallback_new_terminal import DAEMON_SOCKET, is_socket, unblock

SID = "8f1c2a4e-4444-4b2c-9d3e-0a1b2c3d4e5f"
# A restore waits for the daemon through 60 attempts, half a second apart,
# each with its own connect.
FALLBACK_BOUND_S = 420
PEER = (DAEMON_SOCKET[:-len(".sock")] if DAEMON_SOCKET.endswith(".sock") else DAEMON_SOCKET) + "-peer.sock"


def block_peer() -> None:
    blocker = PEER + ".blocker-by-test"
    Path(blocker).write_text("not a socket\n")
    os.rename(blocker, PEER)


def main() -> int:
    if not is_socket(PEER):
        fail(f"E2E daemon peer socket missing: {PEER!r}")
    fake_dir = Path(tempfile.mkdtemp(prefix="tm-e2e-fakeclaude-app-", dir="/tmp")).resolve()
    (fake_dir / "fake.c").write_text(FAKE_CLAUDE_C)
    subprocess.run(["cc", "-O0", "-o", str(fake_dir / "claude"), str(fake_dir / "fake.c")], check=True)
    fake = str(fake_dir / "claude")
    options = ["--model", "opus", "--dangerously-skip-permissions"]

    old_daemon_panes = defaults_read(DAEMON_PANES_KEY)
    old_resume = defaults_read(RESUME_KEY)
    ws = None
    try:
        defaults_write_bool(RESUME_KEY, True)
        defaults_write_bool(DAEMON_PANES_KEY, False)
        with termmesh(SOCKET_PATH) as c:
            ws = c.new_workspace()
            pane = c.list_surfaces(ws)[0][1]
            c.wait_for_terminal_text(pane, timeout_s=15)
            state = c._call("debug.daemon_fallback_banner", {"surface_id": pane}) or {}
            if state.get("daemon_owned"):
                fail(f"a terminal opened with the setting off is daemon-owned: {state!r}")

            defaults_write_bool(DAEMON_PANES_KEY, True)
            (fake_dir / "next-sid").write_text(SID + "\n")
            c.send_surface(pane, f"{fake} {' '.join(options)} 'first prompt'\n")
            record = wait_for(lambda: recorded(c, SID), 20, "the app shell's session to be recorded")
            if record.get("flags") != options or record.get("command") != fake:
                fail(f"recorded the wrong command: {record!r}")

            c.relaunch(while_stopped=block_peer)
            c.select_workspace(ws)

            def fell_back():
                for _i, sid, _f in c.list_surfaces(ws):
                    state = c._call("debug.daemon_fallback_banner", {"surface_id": sid}) or {}
                    if state.get("showing") and not state.get("daemon_owned"):
                        return state
                return None

            started = time.time()
            state = wait_for(fell_back, FALLBACK_BOUND_S, "the restored tab to fall back to an app shell")
            print(f"fallback after {time.time() - started:.0f}s: {state!r}")
            if len(argv_lines(fake_dir)) != 1:
                fail(f"Claude started without a daemon shell: {argv_lines(fake_dir)!r}")
            unblock(PEER)

            c.relaunch()
            c.select_workspace(ws)
            want = [fake, "--resume", SID, *options]
            wait_for(lambda: len(argv_lines(fake_dir)) == 2, 90, "the resumed claude to start")
            if argv_lines(fake_dir)[1] != want:
                fail(f"resumed with {argv_lines(fake_dir)[1]!r}, want {want!r}")

            def restored():
                for _i, sid, _f in c.list_surfaces(ws):
                    got = outcome_for(c, sid)
                    if got:
                        return sid, got
                return None

            sid, got = wait_for(restored, 30, "the restore outcome")
            if got.get("state") != "resumed" or got.get("session_id") != SID:
                fail(f"outcome after the relaunch: {got!r}")
            state = c._call("debug.daemon_fallback_banner", {"surface_id": sid}) or {}
            if not state.get("daemon_owned") or state.get("showing"):
                fail(f"the restored tab does not run a daemon shell: {state!r}")

            c.close_workspace(ws)
            ws = None
    finally:
        unblock(PEER)
        if ws is not None:
            try:
                with termmesh(SOCKET_PATH) as c:
                    c.close_workspace(ws)
            except termmeshError:
                pass
        defaults_restore(DAEMON_PANES_KEY, old_daemon_panes)
        defaults_restore(RESUME_KEY, old_resume)
        pid_file = fake_dir / "pid"
        if pid_file.exists():
            subprocess.run(["kill", pid_file.read_text().strip()], capture_output=True)
        subprocess.run(["rm", "-rf", str(fake_dir)], check=False)
    print("PASS: a session whose restore fell back to an app shell came back on the next launch")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
