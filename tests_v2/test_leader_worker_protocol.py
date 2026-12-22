#!/usr/bin/env python3
"""Leader/worker protocol over a native agent session.

The worker is a stand-in for claude that speaks the same stream-json the app
drives a native claude worker with. It is installed as the app's claude
through `cliPath.claude`, so `tm-agent delegate` and `tm-agent send` reach it
through the native session, exactly as they reach a real worker. It logs when
each message arrives and when each turn ends.

Checks, each reported as PASS or FAIL:

A1 a send to a worker that is running a turn reports delivery_scope=queued_local
A2 that response does not claim the text was delivered
A3 tm-agent says on stderr that the text is queued; stdout stays JSON
B  the queued text reaches the worker only after the running turn ends
C1 the running task is in_progress and has started_at
C2 the running task is the worker's active_task_id
C3 a second task for the same worker stays assigned meanwhile
D  each printed reply settles its own task
E  an empty or whitespace-only delegate is refused and creates no task
F  wait on an unknown task id fails at once and names the id

Run it against a tagged Debug app with its own socket and daemon:

    TERMMESH_SOCKET=/tmp/term-mesh-debug-<tag>.sock \
    TERMMESH_TAG=<tag> python3 tests_v2/test_leader_worker_protocol.py
"""

from __future__ import annotations

import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "")
TAG = os.environ.get("TERMMESH_TAG", "")
ROLE = os.environ.get("TERMMESH_PROTOCOL_ROLE", "executor")
BUSY_SECONDS = 20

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
        body = ("Work notes above the header.\n"
                "STATUS: DONE\nATTEMPT: 1\nFILES: none\nVERIFY: n/a\nNEXT: NONE\n"
                "FULL_REPORT: n/a\nfake finished " + task_id)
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


def delegate(client: termmesh, team: str, agent: str, text: str) -> str:
    before = {t["id"] for t in task_list(client, team)}
    r = tm_agent(team, "delegate", agent, text)
    if r.returncode != 0:
        fail(f"delegate failed rc={r.returncode}: {r.stderr.strip()} {r.stdout.strip()}")
    new = wait_for(lambda: [t for t in task_list(client, team) if t["id"] not in before], 15, "the new task")
    return new[0]["id"]


def main() -> int:
    if not SOCKET_PATH or "debug" not in SOCKET_PATH:
        fail(f"TERMMESH_SOCKET must name a tagged Debug app socket, got {SOCKET_PATH!r}")
    old_cli = defaults_read("cliPath.claude")
    client = None
    team = None
    tok = uuid.uuid4().hex[:8]
    with tempfile.TemporaryDirectory(prefix="proto-") as temp_dir:
        root = Path(temp_dir).resolve()
        fake = root / "bin" / "claude"
        fake.parent.mkdir()
        fake.write_text(FAKE)
        fake.chmod(fake.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        log = fake.parent / "events.jsonl"
        work = root / f"proto{tok}"
        work.mkdir()
        subprocess.run(["git", "init", "-q", str(work)], check=True)
        subprocess.run(["git", "-C", str(work), "commit", "-q", "--allow-empty", "-m", "init"], check=True)
        try:
            subprocess.run(["defaults", "write", defaults_domain(), "cliPath.claude", str(fake)], check=True)
            client = termmesh(SOCKET_PATH)
            client.connect()
            created = client._call("debug.project.create", {
                "directory": str(work), "roles": [ROLE], "leader_cli": "claude",
            }, timeout_s=30)
            team = created.get("team") or work.name
            agent = (created.get("rows") or [ROLE])[0]
            pid = wait_for(lambda: worker_pids(fake), 60, "the native worker process")[0]
            wait_for(lambda: first(log, "start"), 30, "the worker's start event")
            argv = subprocess.run(["ps", "-o", "command=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
            print(f"native worker pid={pid} argv={argv}", flush=True)

            # One busy task, then a second for the same worker.
            task1 = delegate(client, team, agent, f"BUSY={BUSY_SECONDS} first task {tok}")
            recv1 = wait_for(lambda: first(log, "recv", task_id=task1), 30, "task 1 at the worker")
            print(f"task1={task1} reached the worker through the native session", flush=True)
            task2 = delegate(client, team, agent, f"second task {tok}")

            marker = f"PROTO-{tok}-PING"
            sent_at = time.time()
            r = tm_agent(team, "send", agent, f"{marker} a note for after your turn")
            try:
                send = json.loads(r.stdout)
            except ValueError:
                send = {}
            result = send.get("result", send) if isinstance(send, dict) else {}
            scope = result.get("delivery_scope")
            check("A1 send reports queued_local", scope == "queued_local",
                  f"rc={r.returncode} delivery_scope={scope!r}")
            claimed = {k: result.get(k) for k in ("sent", "text_delivered", "transport_dispatched")}
            check("A2 send does not claim delivery", result.get("text_delivered") is not True,
                  f"{claimed}")
            check("A3 stderr says queued", "queued" in r.stderr.lower() and bool(send),
                  f"stderr={r.stderr.strip()!r} stdout_json={'yes' if send else 'no'}")

            t1 = task_get(client, team, task1)
            t2 = task_get(client, team, task2)
            row = agent_status(client, team, agent)
            busy_still = first(log, "done", task_id=task1) is None
            check("C1 running task is in_progress with started_at",
                  t1.get("status") == "in_progress" and bool(t1.get("started_at")),
                  f"status={t1.get('status')!r} started_at={t1.get('started_at')!r} busy={busy_still}")
            check("C2 running task is active_task_id", row.get("active_task_id") == task1,
                  f"active_task_id={row.get('active_task_id')!r} task1={task1} task2={task2}")
            check("C3 second task stays assigned", t2.get("status") == "assigned",
                  f"status={t2.get('status')!r}")

            done1 = wait_for(lambda: first(log, "done", task_id=task1), BUSY_SECONDS + 60, "task 1 to end")
            ping = wait_for(lambda: first(log, "recv", marker=marker), 60, "the queued note at the worker")
            check("B queued text arrives after the turn", ping["t"] >= done1["t"],
                  f"sent={sent_at - recv1['t']:+.1f}s turn_end={done1['t'] - recv1['t']:+.1f}s "
                  f"written={ping['t'] - recv1['t']:+.1f}s (relative to task 1 start)")

            wait_for(lambda: first(log, "done", task_id=task2), 90, "task 2 to end")

            def settled():
                a, b = task_get(client, team, task1), task_get(client, team, task2)
                return (a, b) if a.get("status") not in ("assigned", "in_progress") and \
                    b.get("status") not in ("assigned", "in_progress") else None
            try:
                a, b = wait_for(settled, 30, "both tasks to settle")
            except termmeshError:
                a, b = task_get(client, team, task1), task_get(client, team, task2)
            own = lambda t, tid: tid in json.dumps(t.get("result") or t.get("result_text") or t)
            check("D replies settle their own tasks",
                  a.get("status") == "completed" and b.get("status") == "completed" and own(a, task1) and own(b, task2),
                  f"task1={a.get('status')!r} task2={b.get('status')!r}")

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
            if client is not None and team:
                try:
                    client._call("team.destroy", {"team_name": team}, timeout_s=30)
                except termmeshError as exc:
                    print(f"cleanup: team.destroy failed: {exc}")
            for pid in worker_pids(fake):
                subprocess.run(["kill", str(pid)], capture_output=True)
            if client is not None:
                client.close()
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
