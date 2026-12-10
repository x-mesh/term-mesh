#!/usr/bin/env python3
"""A peer-owned worker's `tm-agent reply` reaches the owning app as its own report.

Guards #1255: `team.report` rides the worker's scoped route grant to the app
that owns the Project. The app makes the grant's agent the author, so:

1. a reply that names another agent (`--from`) or another team (`--team`)
   through the worker's route is refused with `forged_agent` / `forged_team`,
   exits non-zero, leaves the worker's task open, and leaves nothing on the
   result board, in the team's message queue or on the leader request board;
2. the worker's own reply then lands on the result board exactly once,
   authored by that worker and its instance, and closes the task.

The worker's LLM is never asked anything: the replies are sent by the fixture
`tm-agent` over SSH with the worker's own route file, which is what the worker
process itself would read.

Runner-only. Skips unless TERMMESH_E2E_REQUIRE_REMOTE_PROJECT=1 with the
staged fixture env from scripts/run-tests-v2.sh. Run it from mac-sub2 (mac-sub
could not reach jw11 over SSH on 2026-12-10). REATTACH_PHASE=full is what
stages the fixture; do not set TERMMESH_E2E_REMOTE_FAKE_CLAUDE, whose fake
claude answers only the lifecycle test and makes Project creation (G2) time
out:

    ssh mac-sub2 'cd /Users/jinwoo/work/term-mesh && \
      TERMMESH_E2E_REQUIRE_REMOTE_PROJECT=1 \
      TERMMESH_E2E_REATTACH_PHASE=full \
      TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1 \
      TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET=root@jw11 \
      TERMMESH_E2E_CANDIDATE_SHA=<full sha under test> \
      ./scripts/awake-run.sh -- ./scripts/run-tests-v2.sh \
        tests_v2/test_remote_agent_report_route.py'
"""
from __future__ import annotations

import json
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_remote_project_restart_reattach import _ssh_target, _wait
from test_remote_leader_owner_wake import (
    FIXTURE_TM_AGENT, bring_up_gated_project, delete_project, fixture_root,
    fixture_topology_or_skip, gate_g1_rust_fixture, shell_quote,
)


REPLY_TIMEOUT_S = 90
ARRIVAL_TIMEOUT_S = 30
# A refused report has no event to wait on; hold long enough that a late
# write would show up before asserting it never did.
REFUSAL_HOLD_S = 10
REPORT_FAILED_MARKER = "team.report failed"
OPEN_STATUSES = {"assigned", "in_progress"}


def worker_route_file_name(agent_instance_id: str) -> str:
    """Mirror of `remoteAgentRouteFileName(agentInstanceID:)`."""
    safe = "".join(
        ch for ch in agent_instance_id.lower() if ch.isascii() and (ch.isalnum() or ch == "-")
    )
    return safe[:48] + ".json"


def remote_reply(
    host: str, remote_dir: str, route_name: str, team: str, sender: str, task_id: str, text: str
) -> subprocess.CompletedProcess:
    control = f"{fixture_root(remote_dir)}/term-meshd.sock"
    command = (
        f"route=\"$HOME/.term-mesh/agent-routes/{route_name}\"; "
        f"[ -r \"$route\" ] || exit 70; [ -x {FIXTURE_TM_AGENT} ] || exit 72; "
        f"exec timeout {REPLY_TIMEOUT_S} env TERMMESH_SOCKET={shell_quote(control)} "
        f"TERMMESH_SOCKET_PATH={shell_quote(control)} TERMMESH_TEAM={shell_quote(team)} "
        f"TERMMESH_AGENT_NAME={shell_quote(sender)} "
        f"TERMMESH_LEADER_ROUTE_FILE=\"$route\" TERMMESH_RPC_TIMEOUT=20 "
        f"{FIXTURE_TM_AGENT} --team {shell_quote(team)} reply --from {shell_quote(sender)} "
        f"--task-id {shell_quote(task_id)} {shell_quote(text)}"
    )
    result = subprocess.run(
        ["ssh", "-T", "-o", "BatchMode=yes", _ssh_target(host), command],
        stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=REPLY_TIMEOUT_S + 30,
    )
    if result.returncode == 70:
        raise termmeshError(f"worker route file is not staged: {route_name}")
    if result.returncode == 72:
        raise termmeshError(f"fixture tm-agent missing: {FIXTURE_TM_AGENT}")
    return result


def assign_task(c, team: str, name: str, instance_id: str) -> str:
    """A task on the board for the worker, written to the store only: no input
    reaches the worker, so its LLM never takes a turn."""
    created = c._call("team.task.create", {
        "team_name": team, "title": f"report route {uuid.uuid4().hex[:6]}",
        "assignee": name, "agent_instance_id": instance_id,
    }) or {}
    task_id = str(created.get("id") or (created.get("task") or {}).get("id") or "")
    if not task_id:
        raise termmeshError(f"task create returned no id: {created!r}")
    return task_id


def board_entries(c, team: str, nonce: str) -> list[dict]:
    collected = c._call("team.result.collect", {"team_name": team}) or {}
    results = collected.get("results") if isinstance(collected, dict) else None
    entries = results.values() if isinstance(results, dict) else (results or [])
    return [
        entry for entry in entries
        if isinstance(entry, dict) and nonce in str(entry.get("content") or "")
    ]


def message_entries(c, team: str, nonce: str) -> list[dict]:
    listed = c._call("team.message.list", {"team_name": team}) or {}
    return [
        message for message in listed.get("messages") or []
        if nonce in str(message.get("content") or "")
    ]


def leader_requests(c, team: str) -> list[dict]:
    listed = c._call("debug.leader_request.status", {"team": team}) or {}
    return list(listed.get("requests") or [])


def task_status(c, team: str, task_id: str) -> str:
    task = next((t for t in c.team_task_list(team) if t.get("id") == task_id), None)
    if task is None:
        raise termmeshError(f"task {task_id} vanished from {team}")
    return str(task.get("status") or "")


def assert_refused(
    c, label: str, code: str, reply: subprocess.CompletedProcess,
    teams: list[str], nonce: str, team: str, task_id: str, baseline_requests: set[str],
) -> dict:
    if reply.returncode == 0:
        raise termmeshError(
            f"{label}: a refused report still exited 0: stdout={reply.stdout!r} stderr={reply.stderr!r}"
        )
    if REPORT_FAILED_MARKER not in reply.stderr or f"[{code}]" not in reply.stderr:
        raise termmeshError(
            f"{label}: the owner did not refuse with {code} "
            f"(rc={reply.returncode}): stdout={reply.stdout!r} stderr={reply.stderr!r}"
        )
    hold_until = time.monotonic() + REFUSAL_HOLD_S
    while time.monotonic() < hold_until:
        for name in teams:
            if leaked := board_entries(c, name, nonce):
                raise termmeshError(f"{label}: forged report reached {name}'s board: {leaked!r}")
            if leaked := message_entries(c, name, nonce):
                raise termmeshError(f"{label}: forged report reached {name}'s messages: {leaked!r}")
        if added := [r for r in leader_requests(c, team)
                     if str(r.get("request_id")) not in baseline_requests]:
            raise termmeshError(f"{label}: a leader request appeared: {added!r}")
        if (status := task_status(c, team, task_id)) not in OPEN_STATUSES:
            raise termmeshError(f"{label}: a refused report moved the task to {status!r}")
        time.sleep(1)
    return {"rc": reply.returncode, "stderr_tail": reply.stderr.strip().splitlines()[-3:]}


def main() -> int:
    topology = fixture_topology_or_skip("remote agent report route")
    if topology is None:
        return 0
    host, remote_dir = topology
    team = f"report-route-e2e-{uuid.uuid4().hex[:8]}"
    other_team = f"report-route-other-{uuid.uuid4().hex[:8]}"
    evidence: dict = {"team": team, "other_team": other_team}
    with termmesh() as c:
        gate_g1_rust_fixture(c, host, remote_dir)
        try:
            row, _ = bring_up_gated_project(c, host, remote_dir, team, ["executor"])
            agent = row["agents"][0]
            name = str(agent["name"])
            instance_id = str(agent["agent_instance_id"])
            route_name = worker_route_file_name(instance_id)
            task_id = assign_task(c, team, name, instance_id)
            evidence.update({"agent": name, "agent_instance_id": instance_id, "task_id": task_id})
            baseline_requests = {str(r.get("request_id")) for r in leader_requests(c, team)}

            forged_agent = f"REPORT-AGENT-{uuid.uuid4().hex[:10]}"
            evidence["forged_agent"] = assert_refused(
                c, "forged agent name", "forged_agent",
                remote_reply(host, remote_dir, route_name, team, f"intruder-{uuid.uuid4().hex[:6]}",
                             task_id, f"STATUS: DONE\n{forged_agent}"),
                [team], forged_agent, team, task_id, baseline_requests,
            )

            forged_team = f"REPORT-TEAM-{uuid.uuid4().hex[:10]}"
            evidence["forged_team"] = assert_refused(
                c, "forged team", "forged_team",
                remote_reply(host, remote_dir, route_name, other_team, name,
                             task_id, f"STATUS: DONE\n{forged_team}"),
                [team, other_team], forged_team, team, task_id, baseline_requests,
            )
            own = f"REPORT-OWN-{uuid.uuid4().hex[:10]}"
            reply = remote_reply(host, remote_dir, route_name, team, name, task_id,
                                 f"STATUS: DONE\n{own}")
            if reply.returncode != 0 or REPORT_FAILED_MARKER in reply.stderr:
                raise termmeshError(
                    f"own reply failed (rc={reply.returncode}): "
                    f"stdout={reply.stdout!r} stderr={reply.stderr!r}"
                )
            arrived = _wait(lambda: board_entries(c, team, own) or None,
                            timeout_s=ARRIVAL_TIMEOUT_S, interval_s=0.5)
            if not arrived:
                raise termmeshError(f"own reply never reached the owner's board: {reply.stderr!r}")
            time.sleep(2)
            arrived = board_entries(c, team, own)
            if len(arrived) != 1:
                raise termmeshError(f"own reply landed {len(arrived)} times, expected 1: {arrived!r}")
            entry = arrived[0]
            if entry.get("agent") != name:
                raise termmeshError(f"own reply authored by {entry.get('agent')!r}, expected {name!r}")
            if entry.get("agent_instance_id") != instance_id:
                raise termmeshError(f"own reply is not authored by instance {instance_id}: {entry!r}")
            if entry.get("result_path"):
                raise termmeshError(f"a worker-side result_path reached the owner: {entry!r}")
            evidence["own"] = {"agent": entry.get("agent"),
                               "agent_instance_id": entry.get("agent_instance_id")}

            # `STATUS: DONE` completes the task; any other way out of the open
            # states (cancelled, failed, unknown) is a wrong close.
            closed = _wait(lambda: task_status(c, team, task_id) not in OPEN_STATUSES or None,
                           timeout_s=ARRIVAL_TIMEOUT_S, interval_s=0.5)
            final_status = task_status(c, team, task_id)
            if not closed:
                raise termmeshError(f"own reply did not close task {task_id}: {final_status!r}")
            if final_status != "completed":
                raise termmeshError(
                    f"own reply left task {task_id} {final_status!r}, expected 'completed'")
            evidence["own"]["task_status"] = final_status
            print("EVIDENCE: " + json.dumps(evidence, sort_keys=True, default=str))
        finally:
            delete_project(c, team)
            subprocess.run(
                ["ssh", "-o", "BatchMode=yes", _ssh_target(host),
                 f"rm -rf \"$HOME/.term-mesh/results/{team}\" \"$HOME/.term-mesh/results/{other_team}\""],
                capture_output=True, timeout=30,
            )

    print("PASS: the worker's own reply reached the owner once; forged agent and team reports were refused")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
