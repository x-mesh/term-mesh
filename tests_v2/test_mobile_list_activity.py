#!/usr/bin/env python3
"""The mobile pane list says whether a daemon pane's Claude is working.

The app lists such a pane under its own panel id, while the Claude process in
it is tagged with the daemon's surface id. A fake `claude` that leaves a stale
spinner in its title stands in for Claude Code, and this test writes the
record and the log Claude Code keeps.

Asserted on `/api/targets`:
1. `busy` reads as working, with the session's name and its last answer time.
2. `idle` ends it, although the title still has the spinner.
3. The listed title has no spinner frame.
4. The title and directory keep following the pane after its workspace goes
   off screen, where the app itself no longer reads them.
"""

import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_claude_resume_after_daemon_restart import (
    DAEMON_PANES_KEY, defaults_read, defaults_restore, defaults_write_bool,
)
from test_mobile_remote_control import MOBILE_ADDR, targets_by_id, wait_for
from test_mobile_show_all_panes import DOMAIN, KEY, set_show_all

ANSWERED_AT = "2026-12-29T09:20:00.000Z"
FAKE_CLAUDE_C = r"""
#include <stdio.h>
#include <unistd.h>
int main(int argc, char **argv) {
    FILE *f = fopen(argv[1], "w");
    fprintf(f, "%d", (int)getpid());
    fclose(f);
    printf("\033]2;\xe2\x97\x90 stale spinner\007");
    fflush(stdout);
    for (;;) pause();
}
"""


def started_utc(pid: int) -> str:
    out = subprocess.run(["ps", "-o", "lstart=", "-p", str(pid)], capture_output=True, text=True,
                         env={**os.environ, "TZ": "UTC", "LC_ALL": "C"}, check=True).stdout
    return out.strip()


def main() -> int:
    if not MOBILE_ADDR:
        raise termmeshError("TERMMESH_E2E_MOBILE_ADDR is not set")
    work = Path(tempfile.mkdtemp(prefix="tm-e2e-activity-", dir="/tmp")).resolve()
    (work / "fake.c").write_text(FAKE_CLAUDE_C)
    subprocess.run(["cc", "-O0", "-o", str(work / "claude"), str(work / "fake.c")], check=True)
    session = str(uuid.uuid4())
    claude_home = Path.home() / ".claude"
    project = claude_home / "projects" / f"-tm-e2e-{session}"
    record_path = None
    pid = 0
    show_all_before = subprocess.run(
        ["defaults", "read", DOMAIN, KEY], capture_output=True, text=True).stdout.strip()
    daemon_panes_before = defaults_read(DAEMON_PANES_KEY)
    try:
        defaults_write_bool(DAEMON_PANES_KEY, False)
        with termmesh() as c:
            ws = c.new_workspace()
            other = None
            try:
                seed = wait_for(lambda: next((s for _, s, _ in c.list_surfaces(ws)), None), 15, "a pane")
                c.focus_surface(seed)
                c.wait_for_terminal_text(seed, timeout_s=15)
                defaults_write_bool(DAEMON_PANES_KEY, True)
                c.new_split("right")
                pane = wait_for(lambda: next((s for _, s, _ in c.list_surfaces(ws) if s != seed), None),
                                15, "the daemon pane")
                c.wait_for_terminal_text(pane, timeout_s=20)
                set_show_all(True)
                listed = wait_for(lambda: targets_by_id().get(pane), 20, "the pane on the page")
                if not listed["this_host"] or listed["activity"] is not None:
                    raise termmeshError(f"unexpected entry before Claude runs: {listed}")

                pid_file = work / "pid"
                c.send_surface(pane, f"{work}/claude {pid_file}\n")
                pid = int(wait_for(lambda: pid_file.exists() and pid_file.read_text(), 15, "the fake claude"))
                project.mkdir(parents=True)
                (project / f"{session}.jsonl").write_text(json.dumps({
                    "type": "assistant", "sessionId": session, "timestamp": ANSWERED_AT,
                    "message": {"content": [{"type": "text", "text": "done"}]},
                }) + "\n")
                claude_home.joinpath("sessions").mkdir(exist_ok=True)
                record_path = claude_home / "sessions" / f"{pid}.json"
                started = started_utc(pid)

                def report(status: str) -> None:
                    record_path.write_text(json.dumps({
                        "pid": pid, "sessionId": session, "procStart": started,
                        "name": "Fix login", "nameSource": "auto", "status": status,
                    }))

                def in_state(state: str):
                    target = targets_by_id().get(pane) or {}
                    return target if (target.get("activity") or {}).get("state") == state else None

                report("busy")
                target = wait_for(lambda: in_state("working"), 20, "the pane to read as working")
                if target["session_name"] != "Fix login" or target["activity"]["answered_at"] != ANSWERED_AT:
                    raise termmeshError(f"unexpected working entry: {target}")
                report("idle")
                wait_for(lambda: in_state("idle"), 10, "the pane to read as idle")
                wait_for(lambda: (targets_by_id().get(pane) or {}).get("title") == "stale spinner",
                         15, "the title without its spinner frame")

                os.kill(pid, signal.SIGKILL)
                other = c.new_workspace()
                c.select_workspace(other)
                time.sleep(2)
                c.send_surface(pane, f"cd {work} && printf '\\033]2;off screen\\007' && sleep 60\n")
                wait_for(lambda: (targets_by_id().get(pane) or {}).get("cwd") == str(work),
                         15, "the directory of a pane that is off screen")
                wait_for(lambda: (targets_by_id().get(pane) or {}).get("title") == "off screen",
                         15, "the title of a pane that is off screen")
            finally:
                if pid:
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    time.sleep(0.5)
                for workspace in filter(None, (ws, other)):
                    c._call("workspace.close", {"workspace_id": workspace})
    finally:
        if record_path:
            record_path.unlink(missing_ok=True)
        subprocess.run(["rm", "-rf", str(work), str(project)], check=False)
        defaults_restore(DAEMON_PANES_KEY, daemon_panes_before)
        if show_all_before:
            set_show_all(show_all_before == "1")
        else:
            subprocess.run(["defaults", "delete", DOMAIN, KEY], capture_output=True)
    print("PASS: the mobile list follows the turn of a daemon pane's Claude")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
