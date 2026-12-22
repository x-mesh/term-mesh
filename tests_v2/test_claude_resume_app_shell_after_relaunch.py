#!/usr/bin/env python3
"""A Claude session in a shell the app runs comes back after the app restarts.

With terminal.daemonOwnedPanes.enabled on, a restore starts a daemon shell in
every tab whose shell ran in the app. That shell ended with the app, and so did
the Claude session in it: on 2026-12-22 an update ended three such sessions and
none came back, because only a daemon shell's session was recorded.

A workspace is opened with the setting off, so its terminal runs in the app.
The setting is turned on, a fake `claude` (the one
test_claude_resume_after_daemon_restart.py builds) starts there with options
and a first prompt, and the app relaunches. The restored tab must run a daemon
shell that started `claude --resume <id> <options>` without the prompt, and the
app must say `resumed` for it.
"""
from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_claude_resume_after_daemon_restart import (
    DAEMON_PANES_KEY, FAKE_CLAUDE_C, RESUME_KEY, SOCKET_PATH, argv_lines, defaults_read,
    defaults_restore, defaults_write_bool, fail, outcome_for, recorded, wait_for,
)

SID = "8f1c2a4e-3333-4b2c-9d3e-0a1b2c3d4e5f"


def main() -> int:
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
    print("PASS: a Claude session in an app shell came back in a daemon shell after the relaunch")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
