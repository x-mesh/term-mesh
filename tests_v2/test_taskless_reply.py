#!/usr/bin/env python3
"""A reply to a message without a task must not close an unrelated task.

`tm-agent send` without --task and `tm-agent broadcast` append a block that
tells the worker to run `tm-agent reply '<header>'`. A bare reply closes the
worker's only open task, whatever message it answers. The fix adds a
`TASK: none` line to that header; a reply carrying it closes no task.

The worker is a stand-in claude on the native session, as in
test_leader_worker_protocol.py. On a native pane the app replaces that block
with a "[FINAL LINE]" header to print, so the stand-in answers a message
without a task in two modes, and every R check runs in both:

- runbook: it runs a bare `tm-agent reply` with the header lines the message
  gives (from the reply block, or from the FINAL LINE block), as the runbook
  tells a worker to do for a message without a task;
- message: it does what the message says, running the reply command when the
  message gives one and printing the header otherwise.

The command runs with the tm-agent and the environment the app gave the
worker, so the same test shows the defect with the old text and the fix with
the new one.

R1 a turn ended without STATUS leaves its task open; a plain send answered with
   the reply command leaves that task open with its status unchanged
R2 a note queued behind a busy turn, with a task delegated behind the note: the
   note's reply does not close that task, which later runs and is completed by
   its own answer
R3 the reply to the note still reaches the leader: a team message and the
   worker's reply alias file. In message mode this is a known gap: a printed
   header files only the alias file, so it is reported and not counted
R4 a bare reply without the line, answering a task capsule, still closes it
R5 same as R1 for a broadcast
R6 contract mode: the stand-in adds `TASK: none` after STATUS when the message
   does not carry it, runs the reply, and the open task stays open while the
   answer still reaches the leader. This checks the reply side on its own.

Remote worker (runbook cases R1, R2, R4 and R6): the leader stays in the tagged
app on this Mac and the worker runs on another host, created as in
test_leader_worker_protocol.py with the same TERMMESH_PROTOCOL_AGENT_HOST,
TERMMESH_PROTOCOL_GIT_URL, TERMMESH_PROTOCOL_SSH and optional
TERMMESH_PROTOCOL_AGENT_DIR. That host must run this test's stand-in as its
claude: write it with `python3 tests_v2/test_taskless_reply.py
--print-stand-in`, set it as that tagged app's cliPath.claude, and set
TERMMESH_PROTOCOL_REMOTE_LOG to the events.jsonl next to it. The test writes
the answering mode into a file named mode next to that log over ssh.

On the remote host the worker finds tm-agent on its own PATH, which is the
host's installed one, not the tagged app's; with an older installed tm-agent
the runbook checks show the mixed case (new leader, old worker host). To check
a new worker host without replacing that install, set
TERMMESH_TASKLESS_REMOTE_TM_AGENT to the tagged app's bundled tm-agent there;
the test writes it into tm-agent-path next to the stand-in, and the stand-in
logs the tm-agent and PATH it used.

Launch the tagged app with every TERMMESH_* variable unset. From inside a
term-mesh pane it otherwise inherits that pane's TERMMESH_LEADER_* route,
passes it to the worker, and the worker's tm-agent sends its reply there.

    TERMMESH_SOCKET=/tmp/term-mesh-debug-<tag>.sock \\
    TERMMESH_TAG=<tag> python3 tests_v2/test_taskless_reply.py
"""

from __future__ import annotations

import json
import os
import shlex
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import test_leader_worker_protocol as proto
from termmesh import termmesh, termmeshError

ROLE = proto.ROLE
BUSY_SECONDS = 15
REMOTE_TM_AGENT = os.environ.get("TERMMESH_TASKLESS_REMOTE_TM_AGENT", "")

FAKE = r'''#!/usr/bin/python3
import json, os, re, shutil, subprocess, sys, time, uuid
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
def say(text):
    emit({"type": "assistant", "session_id": sid,
          "message": {"role": "assistant", "content": [{"type": "text", "text": text}]}})
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": sid,
          "result": text, "num_turns": 1, "duration_ms": 1, "total_cost_usd": 0})
def fill(line):
    key, _, value = line.partition(":")
    value = value.strip()
    if key == "STATUS":
        return "STATUS: DONE"
    if value.startswith("<") and value.endswith(">"):
        return f"{key}: none" if key == "FILES" else (f"{key}: NONE" if key == "NEXT" else f"{key}: n/a")
    return f"{key}: {value}"
def tm_agent():
    try:
        pinned = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "tm-agent-path")).read().strip()
    except OSError:
        pinned = ""
    return pinned or shutil.which("tm-agent")
def reply(body):
    exe = tm_agent()
    r = subprocess.run([exe or "tm-agent", "reply", body], capture_output=True, text=True, timeout=60)
    log("reply", exe=exe, rc=r.returncode, stdout=r.stdout[-600:], stderr=r.stderr[-600:], body=body)
def mode():
    try:
        return open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "mode")).read().strip()
    except OSError:
        return "message"
def header_lines(text):
    block = re.search(r"tm-agent reply '(.*?)'\s*\n```", text, re.S)
    if block:
        return "command", block.group(1).split("\n\n")[0].strip().splitlines()
    lines = text.splitlines()
    for i, l in enumerate(lines):
        if l.startswith("[FINAL LINE"):
            out = []
            for h in lines[i + 1:]:
                if not re.match(r"^[A-Z_]+: ", h):
                    break
                out.append(h)
            return "final_line", out
    return None, []
sid = str(uuid.uuid4())
emit({"type": "system", "subtype": "init", "session_id": sid, "cwd": os.getcwd(), "tools": [], "model": "fake"})
log("start", tm_agent=tm_agent(), path=os.environ.get("PATH", ""),
    env={k: v for k, v in os.environ.items() if k.startswith("TERMMESH_") and "ENV" not in k})
for line in sys.stdin:
    try:
        msg = json.loads(line)
    except ValueError:
        continue
    if msg.get("type") != "user":
        continue
    content = (msg.get("message") or {}).get("content")
    text = "".join(c.get("text", "") for c in content if isinstance(c, dict)) if isinstance(content, list) else str(content or "")
    task = re.search(r"TASK_ID:\s*([0-9A-Za-z-]+)", text)
    task_id = task.group(1) if task else None
    marker = re.search(r"(?:ALPHA|BRAVO|CHARLIE|DELTA|ECHO|NOTE\d)-[0-9a-f]+", text)
    marker = marker.group(0) if marker else None
    log("recv", task_id=task_id, marker=marker, tail=text[-300:])
    emit(msg)
    busy = re.search(r"BUSY=(\d+)", text)
    if busy:
        time.sleep(int(busy.group(1)))
    if task_id and "NOSTATUS" in text:
        say(f"still working on {marker}; no header yet")
    elif task_id and "REPLYCMD" in text:
        reply(f"STATUS: DONE\nATTEMPT: 1\nFILES: none\nVERIFY: n/a\nNEXT: NONE\nFULL_REPORT: n/a\n\n{marker} answered by tm-agent reply")
        say(f"sent the reply for {marker}")
    elif task_id:
        say("STATUS: DONE\nATTEMPT: 1\nFILES: none\nVERIFY: n/a\nNEXT: NONE\nFULL_REPORT: n/a\n"
            f"{marker} finished {task_id}")
    else:
        kind, header = header_lines(text)
        if mode() == "contract" and header and not any(h.startswith("TASK:") for h in header):
            header = header[:1] + ["TASK: none"] + header[1:]
        filled = "\n".join(fill(h) for h in header)
        log("taskless", marker=marker, kind=kind, mode=mode(), header=header)
        if header and (kind == "command" or mode() in ("runbook", "contract")):
            reply(filled + f"\n\n{marker} reply to a message without a task")
            say(f"replied to {marker}")
        elif header:
            say(filled + f"\n{marker} printed reply to a message without a task")
        else:
            say(f"noted {marker}")
    log("done", task_id=task_id, marker=marker)
'''


def update_task(client: termmesh, team: str, task_id: str, status: str) -> None:
    client._call("team.task.update", {"team_name": team, "task_id": task_id, "status": status}, timeout_s=15)


def messages(client: termmesh, team: str) -> list[dict]:
    res = client._call("team.message.list", {"team_name": team}, timeout_s=15) or {}
    return res.get("messages", []) if isinstance(res, dict) else res


def events(log: Path) -> list[dict]:
    return proto.remote_log() if proto.REMOTE else proto.events(log)


def first(log: Path, event: str, **match):
    for e in events(log):
        if e["event"] == event and all(e.get(k) == v for k, v in match.items()):
            return e
    return None


def set_mode(fake: Path, mode: str) -> None:
    """The stand-in reads its answering mode from a file next to its log."""
    if not proto.REMOTE:
        (fake.parent / "mode").write_text(mode)
        return
    target = str(Path(proto.REMOTE_LOG).parent / "mode")
    r = subprocess.run(["ssh", "-o", "BatchMode=yes", proto.SSH_TARGET, f"cat > {shlex.quote(target)}"],
                       input=mode, capture_output=True, text=True, timeout=60)
    if r.returncode != 0:
        proto.fail(f"writing the remote stand-in mode failed: {r.stderr.strip()}")


def pin_remote_tm_agent(path: str) -> None:
    """Write (or clear, with "") the tm-agent the remote stand-in runs."""
    target = str(Path(proto.REMOTE_LOG).parent / "tm-agent-path")
    command = f"cat > {shlex.quote(target)}" if path else f"rm -f {shlex.quote(target)}"
    r = subprocess.run(["ssh", "-o", "BatchMode=yes", proto.SSH_TARGET, command],
                       input=path, capture_output=True, text=True, timeout=60)
    if r.returncode != 0:
        proto.fail(f"pinning the remote tm-agent failed: {r.stderr.strip()}")


def reply_event(log: Path, marker: str):
    for e in events(log):
        if e["event"] == "reply" and marker in e.get("body", ""):
            return e
    return None


def snapshot(t: dict) -> tuple:
    return t.get("status"), t.get("started_at"), t.get("completed_at")


def open_task_without_status(client, team, agent, log, word) -> str:
    """A task whose turn ends without STATUS, so it stays open."""
    tid, _ = proto.delegate(client, team, agent, f"NOSTATUS work on {word}")
    proto.wait_for(lambda: first(log, "done", task_id=tid), 30, f"the turn of {word} to end")
    time.sleep(2)
    return tid


# A printed header for a message without a task files only the alias file on a
# native pane and sends the leader nothing. That older defect is reported, not
# counted, until it is fixed on its own.
known_gaps: list[tuple[str, bool, str]] = []


def answered(log: Path, marker: str):
    """The worker's answer to a message without a task: its reply or its turn end."""
    return reply_event(log, marker) or first(log, "done", marker=marker)


def describe(e: dict) -> str:
    if e.get("event") == "reply":
        return f"ran tm-agent reply rc={e['rc']} stderr={e['stderr'].strip()[-160:]!r}"
    return "printed the header"


def settled_task(client, team, task_id):
    t = proto.task_get(client, team, task_id)
    return t if t.get("status") not in ("assigned", "in_progress") else None


def scenario(client, team, agent, log: Path, tok: str, mode: str) -> None:
    """R1, R3, R5 and R2. The remote mode runs R1 and R2: R3 reads the alias file
    on this Mac and R5 broadcasts to every agent, so both stay local."""
    tag = f"[{mode}]"
    # R1: a plain send while a task is open after a turn without STATUS.
    note1, alpha = f"NOTE1-{tok}", f"ALPHA-{tok}"
    task_a = open_task_without_status(client, team, agent, log, alpha)
    before = snapshot(proto.task_get(client, team, task_a))
    proto.tm_agent(team, "send", agent, f"{note1} what is your state?")
    ans1 = proto.wait_for(lambda: answered(log, note1), 60, f"{tag} the answer to note 1")
    proto.wait_for(lambda: first(log, "done", marker=note1), 60, f"{tag} the note 1 turn to end")
    time.sleep(2)
    after = snapshot(proto.task_get(client, team, task_a))
    taskless = first(log, "taskless", marker=note1) or {}
    proto.check(f"R1{tag} send reply leaves the open task as it was", after == before,
                f"task {task_a} before={before} after={after}; worker {describe(ans1)}; "
                f"message gave {taskless.get('kind')} header={taskless.get('header')}")

    if proto.REMOTE:
        if settled_task(client, team, task_a) is None:
            update_task(client, team, task_a, "completed")
        scenario_queued(client, team, agent, log, tok, mode)
        return

    # R3: that answer still reaches the leader.
    time.sleep(1)
    msg = [m for m in messages(client, team) if note1 in json.dumps(m)]
    alias = list((Path.home() / ".term-mesh" / "results" / team).glob(f"{agent}*-reply.md"))
    in_alias = [p.name for p in alias if note1 in p.read_text(errors="replace")]
    name = f"R3{tag} the answer reaches the leader (message and alias file)"
    detail = f"messages={len(msg)} alias_with_note={in_alias}"
    if mode == "message":
        reached = bool(msg) and bool(in_alias)
        known_gaps.append((name, reached, detail))
        print(f"{'PASS' if reached else 'KNOWN GAP'} {name}: {detail}", flush=True)
    else:
        proto.check(name, bool(msg) and bool(in_alias), detail)
    if settled_task(client, team, task_a) is None:
        update_task(client, team, task_a, "completed")

    # R5: the same for a broadcast.
    note5, echo = f"NOTE5-{tok}", f"ECHO-{tok}"
    task_e = open_task_without_status(client, team, agent, log, echo)
    before = snapshot(proto.task_get(client, team, task_e))
    r = proto.tm_agent(team, "broadcast", f"{note5} report your state")
    ans5 = proto.wait_for(lambda: answered(log, note5), 60, f"{tag} the answer to the broadcast")
    proto.wait_for(lambda: first(log, "done", marker=note5), 60, f"{tag} the broadcast turn to end")
    time.sleep(2)
    after = snapshot(proto.task_get(client, team, task_e))
    taskless = first(log, "taskless", marker=note5) or {}
    proto.check(f"R5{tag} broadcast reply leaves the open task as it was", after == before,
                f"task {task_e} before={before} after={after}; worker {describe(ans5)}; "
                f"message gave {taskless.get('kind')} header={taskless.get('header')} broadcast_rc={r.returncode}")
    if settled_task(client, team, task_e) is None:
        update_task(client, team, task_e, "completed")

    scenario_queued(client, team, agent, log, tok, mode)


def scenario_queued(client, team, agent, log: Path, tok: str, mode: str) -> None:
    tag = f"[{mode}]"
    # R2: busy turn, a note queued, then a task queued behind the note.
    note2, bravo, charlie = f"NOTE2-{tok}", f"BRAVO-{tok}", f"CHARLIE-{tok}"
    t0 = time.time()
    timeline = proto.Timeline(team, agent, t0)
    task_b, _ = proto.delegate(client, team, agent, f"BUSY={BUSY_SECONDS} busy task {bravo}")
    timeline.task_ids.append(task_b)
    timeline.start()
    proto.wait_for(lambda: first(log, "recv", task_id=task_b), 30, f"{tag} the busy task at the worker")
    r = proto.tm_agent(team, "send", agent, f"{note2} a note while you are busy")
    sent2 = proto.parse_json(r.stdout)
    task_c, d_c = proto.delegate(client, team, agent, f"queued task {charlie}")
    timeline.task_ids.append(task_c)
    print(f"R2{tag} note queue={proto.queue_fields(sent2)} task {task_c} queue={proto.queue_fields(d_c)}", flush=True)
    ans2 = proto.wait_for(lambda: answered(log, note2), BUSY_SECONDS + 60, f"{tag} the answer to note 2")
    at_note = snapshot(proto.task_get(client, team, task_c))
    proto.wait_for(lambda: first(log, "done", task_id=task_c), 60, f"{tag} the queued task's own turn")
    final_c = proto.wait_for(lambda: settled_task(client, team, task_c), 30, f"{tag} the queued task to settle")
    time.sleep(2)
    timeline.stop()
    result_c = json.dumps(final_c.get("result") or "")
    recv_c = first(log, "recv", task_id=task_c)
    proto.check(f"R2{tag} the note's answer does not close the queued task; its own answer does",
                final_c.get("status") == "completed"
                and charlie in result_c and note2 not in result_c,
                f"queued task at note answer={at_note} final={snapshot(final_c)} "
                f"own_result={charlie in result_c} note_in_result={note2 in result_c}; "
                f"note answered at {ans2['t'] - t0:+.1f}s, task capsule at "
                f"{(recv_c['t'] - t0) if recv_c else float('nan'):+.1f}s; worker {describe(ans2)}")
    timeline.print({task_b: "busy", task_c: "queued"})


def main() -> int:
    if "debug" not in proto.SOCKET_PATH:
        proto.fail(f"TERMMESH_SOCKET must name a tagged Debug app socket, got {proto.SOCKET_PATH!r}")
    old_cli = proto.defaults_read("cliPath.claude")
    client = None
    team = None
    tok = uuid.uuid4().hex[:8]
    if proto.REMOTE and not (proto.GIT_URL and proto.SSH_TARGET and proto.REMOTE_LOG):
        proto.fail("the remote mode needs TERMMESH_PROTOCOL_GIT_URL, TERMMESH_PROTOCOL_SSH and "
                   "TERMMESH_PROTOCOL_REMOTE_LOG, with this test's stand-in as claude on that host")
    with tempfile.TemporaryDirectory(prefix="taskless-") as temp_dir:
        root = Path(temp_dir).resolve()
        fake = root / "bin" / "claude"
        fake.parent.mkdir()
        fake.write_text(FAKE)
        fake.chmod(fake.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        log = fake.parent / "events.jsonl"
        work = root / f"taskless{tok}"
        work.mkdir()
        subprocess.run(["git", "init", "-q", str(work)], check=True)
        subprocess.run(["git", "-C", str(work), "commit", "-q", "--allow-empty", "-m", "init"], check=True)
        try:
            client = termmesh(proto.SOCKET_PATH)
            client.connect()
            if proto.REMOTE:
                set_mode(fake, "runbook")
                pin_remote_tm_agent(REMOTE_TM_AGENT)
                team, agent = proto.remote_project(client, root, tok)
            else:
                subprocess.run(["defaults", "write", proto.defaults_domain(), "cliPath.claude", str(fake)],
                               check=True)
                created = client._call("debug.project.create", {
                    "directory": str(work), "roles": [ROLE], "leader_cli": "claude",
                }, timeout_s=30)
                team = created.get("team") or work.name
                agent = (created.get("rows") or [ROLE])[0]
                proto.wait_for(lambda: proto.worker_pids(fake), 60, "the native worker process")
            start = proto.wait_for(lambda: first(log, "start"), 30, "the worker's start event")
            print(f"worker tm-agent={start.get('tm_agent')} env={json.dumps(start.get('env'))}", flush=True)

            for mode in ("runbook",) if proto.REMOTE else ("runbook", "message"):
                set_mode(fake, mode)
                scenario(client, team, agent, log, f"{tok}{'a' if mode == 'runbook' else 'b'}", mode)
            set_mode(fake, "contract")
            note6, foxtrot = f"NOTE6-{tok}", f"ALPHA-{tok}c"
            task_f = open_task_without_status(client, team, agent, log, foxtrot)
            before = snapshot(proto.task_get(client, team, task_f))
            proto.tm_agent(team, "send", agent, f"{note6} what is your state?")
            ans6 = proto.wait_for(lambda: reply_event(log, note6), 60, "the reply to note 6")
            time.sleep(2)
            after = snapshot(proto.task_get(client, team, task_f))
            msg6 = [m for m in messages(client, team) if note6 in json.dumps(m)]
            proto.check("R6 a reply whose header carries TASK: none closes nothing and still reaches the leader",
                        after == before and ans6["rc"] == 0 and bool(msg6)
                        and "no task to close" in ans6["stderr"],
                        f"task {task_f} before={before} after={after} rc={ans6['rc']} "
                        f"stderr={ans6['stderr'].strip()[-160:]!r} messages={len(msg6)}")
            if settled_task(client, team, task_f) is None:
                update_task(client, team, task_f, "completed")
            set_mode(fake, "message")

            # R4: a bare reply without the line, answering a task capsule.
            delta = f"DELTA-{tok}"
            task_d, _ = proto.delegate(client, team, agent, f"REPLYCMD answer with the command {delta}")
            rep4 = proto.wait_for(lambda: reply_event(log, delta), 60, "the reply for the capsule")
            final_d = proto.wait_for(
                lambda: (lambda t: t if t.get("status") not in ("assigned", "in_progress") else None)(
                    proto.task_get(client, team, task_d)), 30, "the capsule task to settle")
            proto.check("R4 a bare reply to a task capsule still closes that task",
                        final_d.get("status") == "completed" and delta in json.dumps(final_d.get("result") or ""),
                        f"status={final_d.get('status')!r} reply rc={rep4['rc']} stderr={rep4['stderr'].strip()[-160:]!r}")
        finally:
            kept = "\n".join(json.dumps(e) for e in events(log)) if proto.REMOTE or log.exists() else ""
            if kept:
                Path(f"/tmp/taskless-events-{tok}.jsonl").write_text(kept + "\n")
                print(f"worker log kept at /tmp/taskless-events-{tok}.jsonl")
            if client is not None and team:
                try:
                    client._call("team.destroy", {"team_name": team}, timeout_s=30)
                except termmeshError as exc:
                    print(f"cleanup: team.destroy failed: {exc}")
            for pid in [] if proto.REMOTE else proto.worker_pids(fake):
                subprocess.run(["kill", str(pid)], capture_output=True)
            if client is not None:
                client.close()
            if not proto.REMOTE:
                proto.defaults_restore("cliPath.claude", old_cli)

    for name, reached, _ in known_gaps:
        print(f"known gap {'now passes' if reached else 'still open'}: {name}")
    failed = [name for name, ok, _ in proto.results if not ok]
    print(f"{len(proto.results) - len(failed)}/{len(proto.results)} checks passed"
          + (f"; failed: {', '.join(failed)}" if failed else ""))
    return 1 if failed else 0


if __name__ == "__main__":
    if sys.argv[1:] == ["--print-stand-in"]:
        sys.stdout.write(FAKE)
        raise SystemExit(0)
    try:
        raise SystemExit(main())
    except termmeshError as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        raise SystemExit(1)
