#!/usr/bin/env python3
"""Leader/worker protocol over a native agent session.

The worker is a stand-in for claude that speaks the same stream-json the app
drives a native claude worker with. It is installed as the app's claude
through `cliPath.claude`, so `tm-agent delegate` and `tm-agent send` reach it
through the native session, exactly as they reach a real worker. It logs when
each message arrives and when each turn ends.

Checks, each reported as PASS or FAIL:

A1 a send to a worker that is running a turn says it is queued behind the turn
A2 send and delegate responses carry queued_behind_turn and queue_position
   (1 = next); sent and text_delivered keep their meaning
A3 tm-agent says on stderr that the text is queued; stdout stays JSON
B  the queued text reaches the worker only after the running turn ends
C1 the running task is in_progress and has started_at
C2 the running task is the worker's active_task_id
C3 a second task for the same worker stays assigned meanwhile
D  each printed reply settles its own task
E  an empty or whitespace-only delegate is refused and creates no task
F  wait on an unknown task id fails at once and names the id
G  no task is delivered or started twice, and the note is delivered once
H  each queued task, one answered at once and one that runs a few seconds,
   ends completed with started_at <= completed_at, and the longer one is seen
   in_progress

The test also prints a timeline: when each message reached the worker, and
the status, started_at and active_task_id of both tasks over time.

Run it against a tagged Debug app with its own socket and daemon:

    TERMMESH_SOCKET=/tmp/term-mesh-debug-<tag>.sock \
    TERMMESH_TAG=<tag> python3 tests_v2/test_leader_worker_protocol.py

Remote worker: the leader stays in the tagged app on this Mac and one real
claude worker runs on another host, created as New Project does. Set
TERMMESH_PROTOCOL_AGENT_HOST (host key), TERMMESH_PROTOCOL_GIT_URL (origin as
both Macs reach it), TERMMESH_PROTOCOL_SSH (ssh target, to read the worker's
claude transcript there) and optionally TERMMESH_PROTOCOL_AGENT_DIR. When the
remote host runs this stand-in as its claude, set TERMMESH_PROTOCOL_REMOTE_LOG
to the stand-in's events.jsonl there; the test then drives it like the local
one. Checks E and F do not depend on the worker and run in the local mode only.
"""

from __future__ import annotations

import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "")
TAG = os.environ.get("TERMMESH_TAG", "")
ROLE = os.environ.get("TERMMESH_PROTOCOL_ROLE", "executor")
BUSY_SECONDS = 20
THIRD_SECONDS = 5
AGENT_HOST = os.environ.get("TERMMESH_PROTOCOL_AGENT_HOST", "")
GIT_URL = os.environ.get("TERMMESH_PROTOCOL_GIT_URL", "")
SSH_TARGET = os.environ.get("TERMMESH_PROTOCOL_SSH", "")
AGENT_DIR = os.environ.get("TERMMESH_PROTOCOL_AGENT_DIR", "")
REMOTE_LOG = os.environ.get("TERMMESH_PROTOCOL_REMOTE_LOG", "")
REMOTE = bool(AGENT_HOST)

FAKE = r'''#!/usr/bin/python3
import json, os, re, sys, time, uuid
args = sys.argv[1:]
if "--version" in args or "-v" in args:
    print("2.1.0 (Claude Code)")
    sys.exit(0)
if "--input-format" not in args:
    while True:
        time.sleep(3600)
LOG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "events.jsonl")
def log(event, **fields):
    with open(LOG, "a") as f:
        f.write(json.dumps(dict(t=time.time(), pid=os.getpid(), event=event, **fields)) + "\n")
def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()
sid = str(uuid.uuid4())
emit({"type": "system", "subtype": "init", "session_id": sid, "cwd": os.getcwd(),
      "tools": [], "model": "fake"})
log("start", cwd=os.getcwd(), argv=args)
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except ValueError:
        continue
    if msg.get("type") != "user":
        continue
    content = (msg.get("message") or {}).get("content")
    if isinstance(content, list):
        text = "".join(c.get("text", "") for c in content if isinstance(c, dict))
    else:
        text = str(content or "")
    task = re.search(r"TASK_ID:\s*([0-9A-Za-z-]+)", text)
    task_id = task.group(1) if task else None
    marker = re.search(r"PROTO-[0-9a-f]+-[A-Z0-9]+", text)
    log("recv", task_id=task_id, marker=marker.group(0) if marker else None)
    emit(msg)
    busy = re.search(r"BUSY=(\d+)", text)
    if task_id and busy:
        time.sleep(int(busy.group(1)))
    if task_id:
        word = re.search(r"(?:ALPHA|BRAVO)-[0-9a-f]+", text)
        body = ("Work notes above the header.\n"
                "STATUS: DONE\nATTEMPT: 1\nFILES: none\nVERIFY: n/a\nNEXT: NONE\n"
                "FULL_REPORT: n/a\nfake finished " + task_id + " " + (word.group(0) if word else ""))
    else:
        body = "noted"
    emit({"type": "assistant", "session_id": sid,
          "message": {"role": "assistant", "content": [{"type": "text", "text": body}]}})
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": sid,
          "result": body, "num_turns": 1, "duration_ms": 1, "total_cost_usd": 0})
    log("done", task_id=task_id, marker=marker.group(0) if marker else None)
'''

results: list[tuple[str, bool, str]] = []


def check(name: str, ok: bool, detail: str) -> None:
    results.append((name, ok, detail))
    print(f"{'PASS' if ok else 'FAIL'} {name}: {detail}", flush=True)


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wait_for(pred, timeout_s: float, what: str, step_s: float = 0.5):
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


def tm_agent_path() -> str:
    explicit = os.environ.get("TERMMESH_TM_AGENT")
    if explicit:
        return explicit
    built = Path(f"/tmp/term-mesh-{TAG}/Build/Products/Debug/term-mesh DEV {TAG}.app/Contents/Resources/bin/tm-agent")
    if built.exists():
        return str(built)
    fail("set TERMMESH_TAG or TERMMESH_TM_AGENT to the tagged app's tm-agent")


def tm_agent(team: str, *args: str, timeout: float = 60) -> subprocess.CompletedProcess:
    """The tagged app's tm-agent, with no production TERMMESH_* variable."""
    env = {
        "HOME": os.environ["HOME"],
        "PATH": "/usr/bin:/bin:/opt/homebrew/bin",
        "TERMMESH_SOCKET": SOCKET_PATH,
    }
    return subprocess.run([tm_agent_path(), "--team", team, *args],
                          capture_output=True, text=True, env=env, timeout=timeout)


def defaults_domain() -> str:
    return f"com.termmesh.app.debug.{TAG}" if TAG else "com.termmesh.app.debug"


def defaults_read(key: str):
    r = subprocess.run(["defaults", "read", defaults_domain(), key], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def defaults_restore(key: str, old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", defaults_domain(), key], capture_output=True)
    else:
        subprocess.run(["defaults", "write", defaults_domain(), key, old], check=True)


def events(log: Path) -> list[dict]:
    if not log.exists():
        return []
    return [json.loads(line) for line in log.read_text().splitlines() if line.strip()]


def first(log: Path, event: str, **match):
    for e in events(log):
        if e["event"] == event and all(e.get(k) == v for k, v in match.items()):
            return e
    return None


def worker_pids(fake: Path) -> list[int]:
    out = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True, check=True).stdout
    found = []
    for line in out.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) == 2 and str(fake) in parts[1] and "--input-format stream-json" in parts[1]:
            found.append(int(parts[0]))
    return found


def task_list(client: termmesh, team: str) -> list[dict]:
    res = client._call("team.task.list", {"team_name": team}, timeout_s=15)
    if isinstance(res, dict):
        res = res.get("tasks", [])
    return res or []


def task_get(client: termmesh, team: str, task_id: str) -> dict:
    res = client._call("team.task.get", {"team_name": team, "task_id": task_id}, timeout_s=15)
    return res.get("task", res) if isinstance(res, dict) else {}


def agent_status(client: termmesh, team: str, agent: str) -> dict:
    res = client._call("team.status", {"team_name": team}, timeout_s=15) or {}
    for row in res.get("agents", []):
        if row.get("name") == agent:
            return row
    return {}


def delegate(client: termmesh, team: str, agent: str, text: str):
    """Delegate through tm-agent; returns the new task id and the parsed stdout."""
    before = {t["id"] for t in task_list(client, team)}
    r = tm_agent(team, "delegate", agent, text)
    if r.returncode != 0:
        fail(f"delegate failed rc={r.returncode}: {r.stderr.strip()} {r.stdout.strip()}")
    new = wait_for(lambda: [t for t in task_list(client, team) if t["id"] not in before], 15, "the new task")
    return new[0]["id"], parse_json(r.stdout)


def parse_json(text: str) -> dict:
    try:
        value = json.loads(text)
    except ValueError:
        return {}
    if isinstance(value, dict) and isinstance(value.get("result"), dict):
        return value["result"]
    return value if isinstance(value, dict) else {}


def parse_ts(value: str) -> float:
    from datetime import datetime
    return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()


def queue_fields(result: dict) -> dict:
    if isinstance(result.get("send"), dict):
        result = result["send"].get("result", result["send"])
    keys = ("queued_behind_turn", "queue_position", "delivery_scope", "sent", "text_delivered")
    return {k: result.get(k) for k in keys if k in result}


class Timeline:
    """Samples both tasks and the worker's active task until stopped."""

    def __init__(self, team: str, agent: str, t0: float):
        self.team, self.agent, self.t0 = team, agent, t0
        self.task_ids: list[str] = []
        self.rows: list[tuple[float, tuple]] = []
        self.started: dict[str, set] = {}
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._run, daemon=True)

    def start(self):
        self._thread.start()

    def stop(self):
        self._stop.set()
        self._thread.join(timeout=10)

    def _run(self):
        client = termmesh(SOCKET_PATH)
        client.connect()
        try:
            while not self._stop.is_set():
                try:
                    states = []
                    for tid in list(self.task_ids):
                        t = task_get(client, self.team, tid)
                        if t.get("started_at"):
                            self.started.setdefault(tid, set()).add(str(t["started_at"]))
                        states.append((tid, t.get("status"), bool(t.get("started_at"))))
                    active = agent_status(client, self.team, self.agent).get("active_task_id")
                    row = (tuple(states), active)
                    if not self.rows or self.rows[-1][1] != row:
                        self.rows.append((time.time() - self.t0, row))
                except termmeshError:
                    pass
                time.sleep(0.5)
        finally:
            client.close()

    def print(self, names: dict[str, str]):
        print("timeline (seconds from task 1 delegate):")
        for at, (states, active) in self.rows:
            parts = [f"{names.get(tid, tid)}={status}{'+started_at' if started else ''}" for tid, status, started in states]
            print(f"  {at:6.1f}s  {'  '.join(parts)}  active={names.get(active, active)}")


REMOTE_EVENTS = r"""
import glob, json, os, sys, time
tok = sys.argv[1]
out = []
for path in glob.glob(os.path.expanduser("~/.claude/projects/*/*.jsonl")):
    if time.time() - os.path.getmtime(path) > 3600:
        continue
    lines = open(path, errors="replace").read().splitlines()
    if not any(tok in l for l in lines):
        continue
    for l in lines:
        try:
            e = json.loads(l)
        except ValueError:
            continue
        if e.get("type") not in ("user", "assistant"):
            continue
        c = (e.get("message") or {}).get("content")
        text = c if isinstance(c, str) else " ".join(x.get("text", "") for x in (c or []) if isinstance(x, dict) and x.get("type") == "text")
        if text:
            out.append({"type": e["type"], "ts": e.get("timestamp"), "text": text[:4000]})
print(json.dumps(out))
"""


def remote_events(tok: str) -> list[dict]:
    """User and assistant text entries of the remote worker's claude transcript."""
    r = subprocess.run(["ssh", "-o", "BatchMode=yes", SSH_TARGET, "python3", "-", tok],
                       input=REMOTE_EVENTS, capture_output=True, text=True, timeout=60)
    if r.returncode != 0:
        fail(f"reading the remote transcript failed: {r.stderr.strip()}")
    from datetime import datetime
    events = []
    for e in json.loads(r.stdout or "[]"):
        ts = datetime.fromisoformat(e["ts"].replace("Z", "+00:00")).timestamp() if e.get("ts") else None
        events.append({**e, "t": ts})
    return sorted(events, key=lambda e: e["t"] or 0)


def remote_log() -> list[dict]:
    r = subprocess.run(["ssh", "-o", "BatchMode=yes", SSH_TARGET, "cat", REMOTE_LOG],
                       capture_output=True, text=True, timeout=60)
    if r.returncode != 0:
        fail(f"reading the remote stand-in log failed: {r.stderr.strip()}")
    return [json.loads(line) for line in r.stdout.splitlines() if line.strip()]


def first_remote(event: str, **match):
    for e in remote_log():
        if e["event"] == event and all(e.get(k) == v for k, v in match.items()):
            return e
    return None


def remote_project(client: termmesh, root: Path, tok: str) -> tuple[str, str]:
    name = f"proto{tok}"
    params = {
        "name": name, "directory": str(root / name), "roles": [ROLE],
        "git_url": GIT_URL, "isolate": True, "agent_host": AGENT_HOST,
    }
    if AGENT_DIR:
        params["agent_directory"] = AGENT_DIR
    op = client._call("debug.project.creation_attempt", params, timeout_s=30)["operation_id"]

    def done():
        st = client._call("debug.project.creation_status", {"operation_id": op}, timeout_s=15)
        return st if st.get("state") != "running" else None
    st = wait_for(done, 300, "the project creation", 2)
    if st.get("state") != "created":
        fail(f"project creation ended as {st.get('state')}: {st}")
    print(f"remote project created: {json.dumps(st.get('checkouts'))}", flush=True)
    return name, ROLE


def main() -> int:
    if not SOCKET_PATH or "debug" not in SOCKET_PATH:
        fail(f"TERMMESH_SOCKET must name a tagged Debug app socket, got {SOCKET_PATH!r}")
    if REMOTE and not (GIT_URL and SSH_TARGET):
        fail("the remote mode needs TERMMESH_PROTOCOL_GIT_URL and TERMMESH_PROTOCOL_SSH")
    old_cli = defaults_read("cliPath.claude")
    client = None
    team = None
    timeline = None
    tok = uuid.uuid4().hex[:8]
    alpha, bravo, charlie = f"ALPHA-{tok}", f"BRAVO-{tok}", f"CHARLIE-{tok}"
    marker = f"PROTO-{tok}-PING"
    with tempfile.TemporaryDirectory(prefix="proto-") as temp_dir:
        root = Path(temp_dir).resolve()
        fake = root / "bin" / "claude"
        log = fake.parent / "events.jsonl"
        try:
            client = termmesh(SOCKET_PATH)
            client.connect()
            if REMOTE and REMOTE_LOG:
                team, agent = remote_project(client, root, tok)
                busy_text = f"BUSY={BUSY_SECONDS} first task {alpha}"
                second_text = f"second task {bravo}"
                third_text = f"BUSY={THIRD_SECONDS} third task {charlie}"
                note_text = f"{marker} a note for after your turn"
            elif REMOTE:
                team, agent = remote_project(client, root, tok)
                busy_text = (f"{alpha}: use the Bash tool to run exactly `sleep {BUSY_SECONDS}`, then report. "
                             f"Do not edit any file. Put the word {alpha} below the header.")
                second_text = (f"{bravo}: do not run any command and do not edit any file. "
                               f"Report at once with the word {bravo} below the header.")
                third_text = (f"{charlie}: use the Bash tool to run exactly `sleep {THIRD_SECONDS}`, then report. "
                              f"Do not edit any file. Put the word {charlie} below the header.")
                note_text = f"{marker} no action needed and no task: reply with the single word noted."
            else:
                fake.parent.mkdir()
                fake.write_text(FAKE)
                fake.chmod(fake.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
                work = root / f"proto{tok}"
                work.mkdir()
                subprocess.run(["git", "init", "-q", str(work)], check=True)
                subprocess.run(["git", "-C", str(work), "commit", "-q", "--allow-empty", "-m", "init"], check=True)
                subprocess.run(["defaults", "write", defaults_domain(), "cliPath.claude", str(fake)], check=True)
                created = client._call("debug.project.create", {
                    "directory": str(work), "roles": [ROLE], "leader_cli": "claude",
                }, timeout_s=30)
                team = created.get("team") or work.name
                agent = (created.get("rows") or [ROLE])[0]
                pid = wait_for(lambda: worker_pids(fake), 60, "the native worker process")[0]
                wait_for(lambda: first(log, "start"), 30, "the worker's start event")
                argv = subprocess.run(["ps", "-o", "command=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
                print(f"native worker pid={pid} argv={argv}", flush=True)
                busy_text = f"BUSY={BUSY_SECONDS} first task {alpha}"
                second_text = f"second task {bravo}"
                third_text = f"BUSY={THIRD_SECONDS} third task {charlie}"
                note_text = f"{marker} a note for after your turn"

            t0 = time.time()
            timeline = Timeline(team, agent, t0)
            task1, d1 = delegate(client, team, agent, busy_text)
            timeline.task_ids.append(task1)
            timeline.start()
            names = {task1: "task1"}
            if REMOTE and REMOTE_LOG:
                wait_for(lambda: first_remote("recv", task_id=task1), 60, "task 1 at the remote worker", 1)
            elif REMOTE:
                wait_for(lambda: agent_status(client, team, agent).get("agent_state") == "running"
                         or task_get(client, team, task1).get("status") == "in_progress",
                         120, "task 1 to start on the remote worker", 1)
                time.sleep(3)
            else:
                wait_for(lambda: first(log, "recv", task_id=task1), 30, "task 1 at the worker")
            print(f"task1={task1} delegate={queue_fields(d1)}", flush=True)

            task2, d2 = delegate(client, team, agent, second_text)
            timeline.task_ids.append(task2)
            names[task2] = "task2"
            delegated2_at = time.time()
            print(f"task2={task2} delegate={queue_fields(d2)}", flush=True)
            task3, d3 = delegate(client, team, agent, third_text)
            timeline.task_ids.append(task3)
            names[task3] = "task3"
            print(f"task3={task3} delegate={queue_fields(d3)}", flush=True)

            sent_at = time.time()
            r = tm_agent(team, "send", agent, note_text)
            send = parse_json(r.stdout)
            print(f"note send={queue_fields(send)}", flush=True)
            check("A1 send says it is queued behind the turn",
                  send.get("queued_behind_turn") is True or send.get("delivery_scope") == "queued_local",
                  f"rc={r.returncode} {queue_fields(send)}")
            q2, q3 = queue_fields(d2), queue_fields(d3)
            check("A2 send and delegate carry queued_behind_turn and queue_position",
                  send.get("queued_behind_turn") is True and q2.get("queued_behind_turn") is True
                  and q3.get("queued_behind_turn") is True
                  and q2.get("queue_position") == 1 and q3.get("queue_position") == 2
                  and send.get("queue_position") == 3 and send.get("text_delivered") is True,
                  f"delegate2={q2} delegate3={q3} send={queue_fields(send)}")
            check("A3 stderr says queued", "queued" in r.stderr.lower() and bool(send),
                  f"stderr={r.stderr.strip()!r} stdout_json={'yes' if send else 'no'}")

            t1 = task_get(client, team, task1)
            t2 = task_get(client, team, task2)
            t3 = task_get(client, team, task3)
            row = agent_status(client, team, agent)
            check("C1 running task is in_progress with started_at",
                  t1.get("status") == "in_progress" and bool(t1.get("started_at")),
                  f"status={t1.get('status')!r} started_at={t1.get('started_at')!r}")
            check("C2 running task is active_task_id", row.get("active_task_id") == task1,
                  f"active_task_id={row.get('active_task_id')!r} task1={task1} task2={task2}")
            check("C3 queued tasks stay assigned",
                  t2.get("status") == "assigned" and t3.get("status") == "assigned",
                  f"task2={t2.get('status')!r} task3={t3.get('status')!r}")

            def settled():
                got = [task_get(client, team, tid) for tid in (task1, task2, task3)]
                return got if all(t.get("status") not in ("assigned", "in_progress") for t in got) else None
            try:
                a, b, c = wait_for(settled, BUSY_SECONDS + THIRD_SECONDS + 240, "all tasks to settle", 1)
            except termmeshError:
                a, b, c = [task_get(client, team, tid) for tid in (task1, task2, task3)]
            time.sleep(5 if not REMOTE else 30)
            timeline.stop()

            text_of = lambda t: json.dumps(t.get("result") or "") + json.dumps(t.get("result_text") or "")
            ids = {task1: alpha, task2: bravo, task3: charlie}

            def own(t, tid):
                body = text_of(t)
                others = [x for k, w in ids.items() if k != tid for x in (k, w)]
                return (ids[tid] in body or tid in body) and not any(x in body for x in others)
            check("D replies settle their own tasks",
                  all(t.get("status") == "completed" for t in (a, b, c))
                  and own(a, task1) and own(b, task2) and own(c, task3),
                  f"task1={a.get('status')!r} task2={b.get('status')!r} task3={c.get('status')!r}")

            def stamps(t):
                return t.get("started_at"), t.get("completed_at")
            seen_running = any(tid == task3 and status == "in_progress"
                               for _, (states, _) in timeline.rows for tid, status, _ in states)
            ordered = lambda t: bool(t.get("started_at")) and bool(t.get("completed_at")) \
                and parse_ts(t["started_at"]) <= parse_ts(t["completed_at"])
            check("H queued tasks get started_at <= completed_at; the longer one is seen in_progress",
                  ordered(b) and ordered(c) and seen_running,
                  f"task2 (answers at once) {stamps(b)} task3 (runs {THIRD_SECONDS}s) {stamps(c)} "
                  f"task3 seen in_progress={seen_running}")

            if REMOTE and REMOTE_LOG:
                ev = [e for e in remote_log() if e["t"] >= t0 - 5]
                recv = {"task1": [e for e in ev if e["event"] == "recv" and e.get("task_id") == task1],
                        "task2": [e for e in ev if e["event"] == "recv" and e.get("task_id") == task2],
                        "task3": [e for e in ev if e["event"] == "recv" and e.get("task_id") == task3],
                        "note": [e for e in ev if e["event"] == "recv" and e.get("marker") == marker]}
                end = next((e for e in ev if e["event"] == "done" and e.get("task_id") == task1), None)
                turn_end = end["t"] if end else None
            elif REMOTE:
                ev = remote_events(tok)
                users = [e for e in ev if e["type"] == "user"]
                cap1 = [e for e in users if f"TASK_ID: {task1}" in e["text"]]
                cap2 = [e for e in users if f"TASK_ID: {task2}" in e["text"]]
                cap3 = [e for e in users if f"TASK_ID: {task3}" in e["text"]]
                notes = [e for e in users if marker in e["text"]]
                end1 = [e for e in ev if e["type"] == "assistant" and alpha in e["text"] and "STATUS:" in e["text"]]
                recv = {"task1": cap1, "task2": cap2, "task3": cap3, "note": notes}
                turn_end = end1[0]["t"] if end1 else None
            else:
                ev = events(log)
                recv = {"task1": [e for e in ev if e["event"] == "recv" and e.get("task_id") == task1],
                        "task2": [e for e in ev if e["event"] == "recv" and e.get("task_id") == task2],
                        "task3": [e for e in ev if e["event"] == "recv" and e.get("task_id") == task3],
                        "note": [e for e in ev if e["event"] == "recv" and e.get("marker") == marker]}
                end = first(log, "done", task_id=task1)
                turn_end = end["t"] if end else None
            print("written at the worker (seconds from task 1 delegate):")
            print(f"  task2/task3 delegated {delegated2_at - t0:+.1f}s, note sent {sent_at - t0:+.1f}s, "
                  f"task 1 turn ended {turn_end - t0 if turn_end else float('nan'):+.1f}s")
            for what, rows in recv.items():
                print(f"  {what}: " + ", ".join(f"{e['t'] - t0:+.1f}s" for e in rows if e.get("t")))
            note_rows = recv["note"]
            check("B queued text arrives after the turn",
                  bool(note_rows) and turn_end is not None and note_rows[0]["t"] >= turn_end,
                  f"note={note_rows[0]['t'] - t0 if note_rows else None} turn_end={turn_end - t0 if turn_end else None}")
            twice_started = {names[k]: v for k, v in timeline.started.items() if len(v) > 1}
            check("G nothing delivered or started twice",
                  all(len(recv[k]) == 1 for k in ("task1", "task2", "task3", "note")) and not twice_started,
                  f"deliveries " + " ".join(f"{k}={len(v)}" for k, v in recv.items()) + " "
                  f"started_at values={ {names[k]: sorted(v) for k, v in timeline.started.items()} }")
            timeline.print(names)

            if not REMOTE:
                before = len(task_list(client, team))
                refusals = []
                for text in ("", "   \t"):
                    r = tm_agent(team, "delegate", agent, text, timeout=30)
                    refusals.append((repr(text), r.returncode, r.stderr.strip()[:120]))
                time.sleep(2)
                after = len(task_list(client, team))
                check("E empty delegate refused, no task",
                      all(rc != 0 for _, rc, _ in refusals) and after == before,
                      f"{refusals} tasks {before}->{after}")

                unknown = "deadbeef"
                started = time.time()
                r = tm_agent(team, "wait", "--task", unknown, "--timeout", "30", timeout=60)
                took = time.time() - started
                check("F wait on unknown id fails at once",
                      r.returncode != 0 and took < 10 and unknown in (r.stderr + r.stdout),
                      f"rc={r.returncode} took={took:.1f}s stderr={r.stderr.strip()[-160:]!r}")
                started = time.time()
                r = tm_agent(team, "wait", "--tasks", f"{task1},{unknown}", "--timeout", "30", timeout=60)
                took = time.time() - started
                check("F2 wait --tasks with one unknown id fails at once",
                      r.returncode != 0 and took < 10 and unknown in (r.stderr + r.stdout),
                      f"rc={r.returncode} took={took:.1f}s stderr={r.stderr.strip()[-160:]!r}")
        finally:
            if timeline is not None:
                timeline.stop()
            if client is not None and team:
                try:
                    if REMOTE:
                        client._call("debug.project.delete", {"team": team}, timeout_s=60)
                    else:
                        client._call("team.destroy", {"team_name": team}, timeout_s=30)
                except termmeshError as exc:
                    print(f"cleanup: removing {team} failed: {exc}")
            for pid in worker_pids(fake):
                subprocess.run(["kill", str(pid)], capture_output=True)
            if client is not None:
                client.close()
            if not REMOTE:
                defaults_restore("cliPath.claude", old_cli)

    failed = [name for name, ok, _ in results if not ok]
    print(f"{len(results) - len(failed)}/{len(results)} checks passed" + (f"; failed: {', '.join(failed)}" if failed else ""))
    return 1 if failed else 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except termmeshError as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        raise SystemExit(1)
