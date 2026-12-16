#!/usr/bin/env python3
"""Review Board load bench — informational, always passes when it measures.

Eight native Claude agents (a fake CLI) stream text deltas at 20 Hz with the
Review Board open on one task per agent. Every agent reports one running
background shell whose output file grows by a line every 0.1 s, under claude's
task directory so the Background tab's log view reads it.
scripts/perf-sample.sh then samples the app's main thread.

Environment:
  RBLOAD_LABEL   label for the PERF lines and the raw-sample directory
  RBLOAD_OUT     where raw samples are copied (default /tmp/rbload)
  RBLOAD_BG_TAB  1 = show the Background tab (via debug.reviewboard.tab)
                 while sampling; otherwise the Review Board tab

Compare runs with the A/B/A2 rule of scripts/perf-sample.sh: two checkouts
(base vs branch, base again) with the same RBLOAD_BG_TAB, or one checkout with
RBLOAD_BG_TAB 0 / 1 / 0. Check the SHOT screenshot for the tab that was shown.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

TEAM_NAME = f"rbload-{uuid.uuid4().hex[:8]}"
AGENTS = [f"rbl{i}-{uuid.uuid4().hex[:4]}" for i in range(1, 9)]
DOMAIN = "com.termmesh.app.debug"
KEYS = {"cliPath.claude": ("-string", None)}
BG_TAB = os.environ.get("RBLOAD_BG_TAB") == "1"
# Under claude's task directory so the Background tab reads it; per run so two
# runs never share or delete each other's logs.
LOG_DIR = f"/tmp/claude-{os.getuid()}/rbload-bench-{TEAM_NAME}"
LABEL = os.environ.get("RBLOAD_LABEL", "run")
FRAMES = ["BackgroundTaskLogTail", "BackgroundTasksTabView", "backgroundBoard", "backgroundCounts", "nativeAgentSession",
          "refreshWhileWorkIsRunning", "BackgroundTasksBoard", "ReviewBoardPanelView"]

FAKE_CLAUDE = r'''#!/usr/bin/env python3
import json, os, sys, threading, time, uuid
SID = str(uuid.uuid4())
LOG_DIR = @LOG_DIR@
def out(o):
    o.setdefault("session_id", SID)
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def finish(text):
    out({"type": "assistant", "message": {"id": "m-" + uuid.uuid4().hex, "role": "assistant",
         "content": [{"type": "text", "text": text}]}})
    out({"type": "result", "subtype": "success", "is_error": False, "result": text,
         "duration_ms": 1, "num_turns": 1, "total_cost_usd": 0})
out({"type": "system", "subtype": "init", "cwd": os.getcwd(), "tools": [], "model": "fake"})
for raw in sys.stdin:
    try:
        msg = json.loads(raw)
    except ValueError:
        continue
    if msg.get("type") != "user":
        continue
    out(msg)
    content = msg.get("message", {}).get("content")
    text = content if isinstance(content, str) else json.dumps(content)
    if "BENCHSTREAM" not in text:
        finish("STATUS: DONE\nFILES: none\nVERIFY: n/a\nNEXT: NONE\nFULL_REPORT: n/a\n\npong")
        continue
    tid = "b" + uuid.uuid4().hex[:8]
    out({"type": "system", "subtype": "task_started", "task_id": tid, "tool_use_id": "t-" + tid,
         "is_backgrounded": True, "task_type": "local_bash", "description": "bench loop"})
    out({"type": "system", "subtype": "background_tasks_changed",
         "tasks": [{"task_id": tid, "run_id": "r-" + tid, "task_type": "local_bash", "description": "bench loop"}]})
    logdir = os.path.join(LOG_DIR, "tasks")
    os.makedirs(logdir, exist_ok=True)
    logpath = os.path.join(logdir, tid + ".output")
    def grow(path=logpath):
        n = 0
        with open(path, "a", buffering=1) as f:
            while True:
                f.write("bench line %d\n" % n); n += 1
                time.sleep(0.1)
    threading.Thread(target=grow, daemon=True).start()
    out({"type": "user", "message": {"role": "user", "content": [{"type": "tool_result",
         "tool_use_id": "t-" + tid, "content": "started in background"}]},
         "tool_use_result": {"backgroundTaskId": tid, "backgroundOutputPath": logpath}})
    out({"type": "stream_event", "event": {"type": "message_start", "message": {"id": "m-" + tid}}})
    out({"type": "stream_event", "event": {"type": "content_block_start", "index": 0,
         "content_block": {"type": "text", "text": ""}}})
    end = time.time() + 900
    i = 0
    while time.time() < end:
        out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
             "delta": {"type": "text_delta", "text": "tok%d " % i + ("\n" if i % 12 == 11 else "")}}})
        i += 1
        time.sleep(0.05)
    out({"type": "stream_event", "event": {"type": "content_block_stop", "index": 0}})
    out({"type": "stream_event", "event": {"type": "message_stop"}})
    finish("done")
'''


_SAMPLE_LINE = re.compile(r"^([\s+!:|]*)(\d+)\s+(.*)$")


def _frame_samples(text):
    """Samples under each frame, counting only its outermost occurrence in a
    call stack so recursion and nested matches are not added twice."""
    totals = {frame: 0 for frame in FRAMES}
    open_depths = {frame: [] for frame in FRAMES}
    for line in text.splitlines():
        match = _SAMPLE_LINE.match(line)
        if not match:
            continue
        depth, samples, symbol = len(match.group(1)), int(match.group(2)), match.group(3)
        for frame in FRAMES:
            depths = open_depths[frame]
            while depths and depths[-1] >= depth:
                depths.pop()
            if frame in symbol:
                if not depths:
                    totals[frame] += samples
                depths.append(depth)
    return totals


def _wait_board(client, pred, what, timeout_s=10.0):
    deadline = time.time() + timeout_s
    state = None
    while time.time() < deadline:
        state = client._call("debug.reviewboard.state") or {}
        if pred(state):
            return
        time.sleep(0.1)
    raise termmeshError(f"timed out waiting for {what}; last={state}")


def _read(key):
    p = subprocess.run(["defaults", "read", DOMAIN, key], text=True, capture_output=True)
    return p.returncode == 0, p.stdout.rstrip("\n")


def _write(key, kind, value):
    subprocess.run(["defaults", "write", DOMAIN, key, kind, value], check=True)


def _restore(saved):
    for key, (existed, value) in saved.items():
        if existed:
            kind = KEYS[key][0]
            if kind == "-bool":
                value = "true" if value in ("1", "true", "YES") else "false"
            _write(key, kind, value)
        else:
            subprocess.run(["defaults", "delete", DOMAIN, key],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def main() -> int:
    repo = Path(__file__).resolve().parents[1]
    tm_agent = repo / "daemon" / "target" / "release" / "tm-agent"
    if not tm_agent.is_file():
        raise termmeshError(f"tm-agent binary not found: {tm_agent}")
    pid_file = os.environ.get("TERMMESH_E2E_APP_PID_FILE")
    if not pid_file:
        raise termmeshError("TERMMESH_E2E_APP_PID_FILE is not set; run through run-tests-v2.sh")
    app_pid = Path(pid_file).read_text().strip()

    saved = {key: _read(key) for key in KEYS}
    with tempfile.TemporaryDirectory(prefix="term-mesh-fake-claude-") as tmp:
        fake = Path(tmp) / "claude"
        fake.write_text(FAKE_CLAUDE.replace("@LOG_DIR@", json.dumps(LOG_DIR)))
        fake.chmod(fake.stat().st_mode | stat.S_IXUSR)
        try:
            _write("cliPath.claude", "-string", str(fake))
            with termmesh() as client:
                client.team_create(TEAM_NAME, [])
                try:
                    env = os.environ.copy()
                    for leaked in ("TERMMESH_LEADER_GRANT_ID", "TERMMESH_LEADER_PROJECT_ID",
                                   "TERMMESH_LEADER_TEAM_UUID", "TERMMESH_LEADER_EXPIRES_AT",
                                   "TERMMESH_LEADER_PEER_ID", "TERMMESH_LEADER_ROUTE_FILE",
                                   "TERMMESH_PEER_SOCKET", "TERMMESH_DAEMON_SOCKET",
                                   "TERMMESH_DAEMON_UNIX_PATH"):
                        env.pop(leaked, None)
                    env["TERMMESH_SOCKET"] = client.socket_path
                    env["TERMMESH_SOCKET_PATH"] = client.socket_path
                    env["TERMMESH_TEAM"] = TEAM_NAME
                    for agent in AGENTS:
                        add = subprocess.run(
                            [str(tm_agent), "add", "reviewer", "--name", agent, "--cli", "claude",
                             "--warmup", "--warmup-timeout", "30"],
                            cwd=repo, env=env, text=True, capture_output=True, timeout=60)
                        if add.returncode != 0:
                            raise termmeshError(f"add {agent} exited {add.returncode}:\n{add.stdout}{add.stderr}")
                    for agent in AGENTS:
                        client._call("team.task.create", {"team_name": TEAM_NAME,
                                     "title": f"bench work for {agent}", "assignee": agent, "priority": 2})
                    client._call("window.create", {})
                    time.sleep(3)
                    for agent in AGENTS:
                        send = subprocess.run([str(tm_agent), "send", agent, "BENCHSTREAM go", "--no-report"],
                                              cwd=repo, env=env, text=True, capture_output=True, timeout=30)
                        if send.returncode != 0:
                            raise termmeshError(f"send {agent} exited {send.returncode}:\n{send.stdout}{send.stderr}")
                    # Windows open with the board closed: the first call opens it,
                    # the second picks the tab in the panels that call mounted.
                    # Both ways: a reused app can still show the tab an earlier run chose.
                    tab = "background" if BG_TAB else "review"
                    windows = len(client.list_windows())
                    client._call("debug.reviewboard.tab", {"tab": tab})
                    _wait_board(client, lambda s: s.get("panels", 0) >= windows,
                                f"the board to open in all {windows} windows")
                    client._call("debug.reviewboard.tab", {"tab": tab})
                    _wait_board(client, lambda s: s.get("tabs") and all(t == tab for t in s["tabs"]),
                                f"every panel to show the {tab} tab")
                    time.sleep(8)
                    shot = client._call("debug.window.screenshot", {})
                    print(f"SHOT {shot.get('path') if isinstance(shot, dict) else shot}")

                    keep = Path(tmp) / "perf"
                    perf = subprocess.run(
                        ["bash", str(repo / "scripts" / "perf-sample.sh"), "--pid", app_pid,
                         "-n", "3", "-d", "8", "--label", LABEL, "--keep"],
                        cwd=repo, text=True, capture_output=True, timeout=180,
                        env={**os.environ, "TMPDIR": str(keep) + "/"})
                    print(f"PERF exit={perf.returncode}")
                    for line in (perf.stdout + perf.stderr).splitlines():
                        print("PERF " + line)
                    counts = {frame: 0 for frame in FRAMES}
                    for raw in keep.rglob("run-*-main.txt"):
                        for frame, samples in _frame_samples(raw.read_text(errors="replace")).items():
                            counts[frame] += samples
                    print("FRAMES " + json.dumps(counts))
                    out_dir = Path(os.environ.get("RBLOAD_OUT", "/tmp/rbload")) / LABEL
                    out_dir.mkdir(parents=True, exist_ok=True)
                    for raw in keep.rglob("run-*.txt"):
                        (out_dir / raw.name).write_bytes(raw.read_bytes())
                    print(f"RAW {out_dir}")
                finally:
                    client.team_destroy(TEAM_NAME)
        finally:
            _restore(saved)
            shutil.rmtree(LOG_DIR, ignore_errors=True)
    print("PASS: review board load bench recorded")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
