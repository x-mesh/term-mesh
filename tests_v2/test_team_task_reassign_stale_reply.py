#!/usr/bin/env python3
"""v2 regression: a reassigned task's old assignee cannot close or overwrite it.

After `team.task.reassign` moves a task from alpha to beta, alpha's late
`tm-agent reply --task-id <id>` used to complete the task, overwrite its result,
or overwrite `<task>.md` (with or without an agent instance id), while printing
"closed task". Now the reply is kept in alpha's own alias file and the leader's
inbox only, and the CLI exits 2 with `task_not_owned`. Alpha's
`tm-agent task done <id>` is refused too; the leader's still closes any task.

Names cannot tell two deliveries to the same agent apart: after
alpha -> beta -> alpha, the reply of alpha's first turn closed the third
attempt. Each reassignment now raises the task's `attempt`, the capsule asks
for `ATTEMPT: <n>` in the header, and a reply quoting an older attempt exits 2
with `task_attempt_stale` while one quoting the current attempt still closes.
"""

import json
import os
import subprocess
import sys
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

REPO = Path(__file__).resolve().parents[1]
TM_AGENT = REPO / "daemon" / "target" / "release" / "tm-agent"
# A leader pane's route or pane identity would point tm-agent elsewhere.
INHERITED = (
    "TERMMESH_LEADER_GRANT_ID", "TERMMESH_LEADER_PROJECT_ID", "TERMMESH_LEADER_TEAM_UUID",
    "TERMMESH_LEADER_EXPIRES_AT", "TERMMESH_LEADER_PEER_ID", "TERMMESH_LEADER_ROUTE_FILE",
    "TERMMESH_PEER_SOCKET", "TERMMESH_DAEMON_SOCKET", "TERMMESH_DAEMON_UNIX_PATH",
    "TERMMESH_PANEL_ID", "TERMMESH_WORKSPACE_ID", "TERMMESH_AGENT_INSTANCE_ID",
    "TERMMESH_AGENT_NAME",
)
BETA_RESULT = "STATUS: DONE\nBETA-RESULT"
ALPHA_RESULT = "STATUS: DONE\nALPHA-STALE-RESULT"


def _tm_agent(client, team, agent, instance, args):
    env = os.environ.copy()
    for key in INHERITED:
        env.pop(key, None)
    env["TERMMESH_SOCKET"] = client.socket_path
    env["TERMMESH_SOCKET_PATH"] = client.socket_path
    env["TERMMESH_TEAM"] = team
    if agent:
        env["TERMMESH_AGENT_NAME"] = agent
    if instance:
        env["TERMMESH_AGENT_INSTANCE_ID"] = instance
    proc = subprocess.run(
        [str(TM_AGENT), *args],
        cwd=REPO, env=env, text=True, capture_output=True, timeout=60,
    )
    return proc.returncode, proc.stdout + proc.stderr


def _reply(client, team, agent, instance, task_id, text):
    return _tm_agent(client, team, agent, instance, ["reply", text, "--task-id", task_id])


def _task(client, team, task_id):
    return client._call("team.task.get", {"team_name": team, "task_id": task_id})


def _results_dir(team):
    return Path.home() / ".term-mesh" / "results" / team


def _task_file(team, task_id):
    path = _results_dir(team) / f"{task_id}.md"
    return path.read_text().strip() if path.exists() else None


def _alias_texts(team, agent):
    return [p.read_text().strip() for p in _results_dir(team).glob(f"{agent}*-reply.md")]


def _expect_refused(label, rc, out):
    if rc != 2 or "task_not_owned" not in out or "closed task" in out:
        raise termmeshError(f"{label}: expected exit 2 with task_not_owned, got rc={rc}:\n{out}")


def _case(client, name, alpha_has_instance, beta_finishes_first):
    team = f"test-stale-reply-{name}-{uuid.uuid4().hex[:6]}"
    client.team_create(team, [
        {"name": "alpha", "cli": "claude", "model": "sonnet", "agent_type": "worker", "color": "green"},
        {"name": "beta", "cli": "claude", "model": "sonnet", "agent_type": "worker", "color": "blue"},
    ])
    try:
        task_id = client._call("team.task.create", {
            "team_name": team, "title": "stale reply", "description": "stale reply",
            "assignee": "alpha",
        })["id"]
        alpha_instance = _task(client, team, task_id).get("agent_instance_id")
        client._call("team.task.reassign", {"team_name": team, "task_id": task_id, "assignee": "beta"})
        moved = _task(client, team, task_id)
        if moved.get("assignee") != "beta":
            raise termmeshError(f"{name}: reassign did not move the task: {moved!r}")
        beta_instance = moved.get("agent_instance_id")

        if beta_finishes_first:
            rc, out = _reply(client, team, "beta", beta_instance, task_id, BETA_RESULT)
            if rc != 0:
                raise termmeshError(f"{name}: beta's reply failed rc={rc}:\n{out}")

        rc, out = _reply(client, team, "alpha", alpha_instance if alpha_has_instance else None,
                         task_id, ALPHA_RESULT)
        _expect_refused(name, rc, out)
        if ALPHA_RESULT not in _alias_texts(team, "alpha"):
            raise termmeshError(f"{name}: alpha's reply was not kept in its alias file")

        # `tm-agent task done` from alpha is refused before it writes <task>.md.
        file_before = _task_file(team, task_id)
        rc, out = _tm_agent(client, team, "alpha", None, ["task", "done", task_id, "ALPHA-DONE"])
        if rc != 1 or "task_identity_mismatch" not in out:
            raise termmeshError(f"{name}: alpha's task done was not refused rc={rc}:\n{out}")
        if _task_file(team, task_id) != file_before:
            raise termmeshError(f"{name}: alpha's refused task done rewrote {task_id}.md")

        after = _task(client, team, task_id)
        if beta_finishes_first:
            if (after.get("status"), after.get("result")) != ("completed", BETA_RESULT):
                raise termmeshError(f"{name}: beta's result changed: {after!r}")
            if _task_file(team, task_id) != BETA_RESULT:
                raise termmeshError(f"{name}: {task_id}.md overwritten: {_task_file(team, task_id)!r}")
        else:
            if after.get("status") == "completed" or after.get("result"):
                raise termmeshError(f"{name}: alpha closed beta's task: {after!r}")
            if _task_file(team, task_id) is not None:
                raise termmeshError(f"{name}: alpha wrote {task_id}.md for beta's task")
            rc, out = _reply(client, team, "beta", beta_instance, task_id, BETA_RESULT)
            if rc != 0 or _task(client, team, task_id).get("status") != "completed":
                raise termmeshError(f"{name}: beta could not close its task afterwards rc={rc}:\n{out}")

        # The socket refuses a stale owner directly, too.
        try:
            client._call("team.task.update", {
                "team_name": team, "task_id": task_id, "status": "blocked",
                "expected_assignee": "alpha",
            })
        except termmeshError as exc:
            if "task_identity_mismatch" not in str(exc):
                raise
        else:
            raise termmeshError(f"{name}: team.task.update accepted expected_assignee=alpha")
        # The leader names no owner and may still close any task.
        leader_task = client._call("team.task.create", {
            "team_name": team, "title": "leader closes", "description": "leader closes",
            "assignee": "beta",
        })["id"]
        rc, out = _tm_agent(client, team, None, None, ["task", "done", leader_task, "LEADER-DONE"])
        if rc != 0 or _task(client, team, leader_task).get("status") != "completed":
            raise termmeshError(f"{name}: the leader's task done failed rc={rc}:\n{out}")
        print(json.dumps({"case": name, "status": _task(client, team, task_id).get("status")}))
    finally:
        try:
            client.team_destroy(team)
        except termmeshError:
            pass


def _same_agent_case(client):
    team = f"test-stale-attempt-{uuid.uuid4().hex[:6]}"
    client.team_create(team, [
        {"name": "alpha", "cli": "claude", "model": "sonnet", "agent_type": "worker", "color": "green"},
        {"name": "beta", "cli": "claude", "model": "sonnet", "agent_type": "worker", "color": "blue"},
    ])
    try:
        task_id = client._call("team.task.create", {
            "team_name": team, "title": "stale attempt", "description": "stale attempt",
            "assignee": "alpha",
        })["id"]
        first = _task(client, team, task_id)
        if first.get("attempt") != 1:
            raise termmeshError(f"same-agent: a new task is not on attempt 1: {first!r}")
        client._call("team.task.reassign", {"team_name": team, "task_id": task_id, "assignee": "beta"})
        client._call("team.task.reassign", {"team_name": team, "task_id": task_id, "assignee": "alpha"})
        back = _task(client, team, task_id)
        if (back.get("assignee"), back.get("attempt")) != ("alpha", 3):
            raise termmeshError(f"same-agent: expected alpha on attempt 3: {back!r}")
        instance = back.get("agent_instance_id")

        stale = "STATUS: DONE\nATTEMPT: 1\nFILES: none\nVERIFY: n/a\nNEXT: NONE\nFULL_REPORT: n/a\n\nFIRST-ATTEMPT"
        rc, out = _reply(client, team, "alpha", instance, task_id, stale)
        if rc != 2 or "task_attempt_stale" not in out or "closed task" in out:
            raise termmeshError(f"same-agent: the first attempt's reply was not refused rc={rc}:\n{out}")
        after = _task(client, team, task_id)
        if after.get("status") == "completed" or after.get("result") or _task_file(team, task_id) is not None:
            raise termmeshError(f"same-agent: the first attempt's reply closed or wrote attempt 3: {after!r}")
        if not any("FIRST-ATTEMPT" in text for text in _alias_texts(team, "alpha")):
            raise termmeshError("same-agent: the first attempt's reply was not kept in alpha's alias file")

        try:
            client._call("team.task.update", {
                "team_name": team, "task_id": task_id, "status": "blocked", "expected_attempt": 1,
            })
        except termmeshError as exc:
            if "task_attempt_mismatch" not in str(exc):
                raise
        else:
            raise termmeshError("same-agent: team.task.update accepted expected_attempt=1")

        current = stale.replace("ATTEMPT: 1", "ATTEMPT: 3").replace("FIRST-ATTEMPT", "THIRD-ATTEMPT")
        rc, out = _reply(client, team, "alpha", instance, task_id, current)
        done = _task(client, team, task_id)
        if rc != 0 or done.get("status") != "completed" or "THIRD-ATTEMPT" not in (done.get("result") or ""):
            raise termmeshError(f"same-agent: the current attempt could not close rc={rc} {done!r}:\n{out}")
        print(json.dumps({"case": "same-agent", "status": done.get("status"), "attempt": done.get("attempt")}))
    finally:
        try:
            client.team_destroy(team)
        except termmeshError:
            pass


def main() -> int:
    if not TM_AGENT.is_file():
        raise termmeshError(f"tm-agent binary not found: {TM_AGENT}")
    with termmesh() as client:
        _case(client, "instance-after-done", True, True)
        _case(client, "noinstance-after-done", False, True)
        _case(client, "noinstance-inflight", False, False)
        _same_agent_case(client)
    print("PASS: a reassigned task's old assignee cannot close or overwrite it")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
