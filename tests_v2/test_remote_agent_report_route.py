#!/usr/bin/env python3
"""A peer-owned worker's `tm-agent reply` reaches the owning app as its own report.

Guards #1255: `team.report` rides the worker's scoped route grant to the app
that owns the Project. The app makes the grant's agent the author, so:

1. a reply sent through the worker's route lands on the owning app's result
   board exactly once, authored by that worker;
2. a reply that names another agent (`--from`) or another team (`--team`)
   through the same route is refused and lands nowhere.

The worker's LLM is never asked anything: the replies are sent by the fixture
`tm-agent` over SSH with the worker's own route file, which is what the worker
process itself would read.

Runner-only. Skips unless TERMMESH_E2E_REQUIRE_REMOTE_PROJECT=1 with the
staged fixture env from scripts/run-tests-v2.sh.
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


def assert_refused(c, label: str, reply: subprocess.CompletedProcess, teams: list[str], nonce: str) -> dict:
    if REPORT_FAILED_MARKER not in reply.stderr:
        raise termmeshError(
            f"{label}: the forged report was not refused by the owner "
            f"(rc={reply.returncode}): stdout={reply.stdout!r} stderr={reply.stderr!r}"
        )
    hold_until = time.monotonic() + REFUSAL_HOLD_S
    while time.monotonic() < hold_until:
        for team in teams:
            if leaked := board_entries(c, team, nonce):
                raise termmeshError(f"{label}: forged report reached {team}'s board: {leaked!r}")
        time.sleep(1)
    return {
        "rc": reply.returncode,
        "forged_code_in_stderr": "forged_" in reply.stderr,
        "stderr_tail": reply.stderr.strip().splitlines()[-3:],
    }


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
            if entry.get("agent_instance_id") not in (None, instance_id):
                raise termmeshError(f"own reply carries another instance: {entry!r}")
            if entry.get("result_path"):
                raise termmeshError(f"a worker-side result_path reached the owner: {entry!r}")
            evidence["own"] = {"agent": entry.get("agent"),
                               "agent_instance_id": entry.get("agent_instance_id")}

            forged_agent = f"REPORT-AGENT-{uuid.uuid4().hex[:10]}"
            evidence["forged_agent"] = assert_refused(
                c, "forged agent name",
                remote_reply(host, remote_dir, route_name, team, f"intruder-{uuid.uuid4().hex[:6]}",
                             task_id, f"STATUS: DONE\n{forged_agent}"),
                [team], forged_agent,
            )

            forged_team = f"REPORT-TEAM-{uuid.uuid4().hex[:10]}"
            evidence["forged_team"] = assert_refused(
                c, "forged team",
                remote_reply(host, remote_dir, route_name, other_team, name,
                             task_id, f"STATUS: DONE\n{forged_team}"),
                [team, other_team], forged_team,
            )
            if len(board_entries(c, team, own)) != 1:
                raise termmeshError("a refused report replaced the worker's own result")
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
