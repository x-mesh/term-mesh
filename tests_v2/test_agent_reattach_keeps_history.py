#!/usr/bin/env python3
"""A daemon-owned agent pane keeps its earlier turns across an app relaunch.

A first attach used to ask the host for a fresh view, and for an agent surface
the host answers that with only the last 64 KiB of its ring. An agent that had
written more than that came back after a relaunch with every earlier turn gone.

The runner's daemon gets a terminal leader, an agent surface and a Project
presentation naming both, so `SessionHostPanes.reconcile` opens the agent as a
native AgentPanel. The agent is a fake that speaks Claude's stream-json with a
token and a line number in every text.

1. Short turns, then one turn of about 390 KB, then a relaunch: every line of
   the first turn is back, once, and the pane takes a new turn.
2. The time from the relaunch to the reopened pane showing the last line is
   printed, for comparing against the build without the change.
"""

from __future__ import annotations

import os
import re
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import peer_client as pc
from peer_client import PeerClient, PeerClientError, pb
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
CAPS = [
    pc.WORKSPACE_LIFECYCLE_CAPABILITY,
    pc.SURFACE_ENSURE_CAPABILITY,
    pc.SURFACE_TERMINATE_CAPABILITY,
    "surface.agent.v1",
    "project.presentation.v1",
    "team.roster.v1",
]
# Past the 64 KiB a fresh attach replays, and under the 2,000 entries an
# AgentSession keeps, so a missing first turn can only be the replay's fault.
BIG_LINES = 1500
FAKE = r"""
tok="$TOK"
pad=$(head -c 180 /dev/zero | tr '\0' p)
say() { printf '{"type":"assistant","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$1"; }
printf '{"type":"system","subtype":"init","session_id":"fake-%s"}\n' "$$"
say "$tok-ready"
t=0
while IFS= read -r line; do
  t=$((t+1))
  case "$line" in
    *big*) i=1; while [ $i -le $BIG ]; do say "$tok-T$t-L$i-$pad"; i=$((i+1)); done ;;
    *) i=1; while [ $i -le 20 ]; do say "$tok-T$t-L$i"; i=$((i+1)); done ;;
  esac
  printf '{"type":"result","subtype":"success","is_error":false,"result":"%s","num_turns":1}\n' "$tok-T$t-done"
done
"""


def fail(message: str) -> None:
    raise termmeshError(message)


def peer() -> PeerClient:
    client = PeerClient(DAEMON_SOCKET[:-len(".sock")] + "-peer.sock",
                        display_name="agent-reattach-e2e", capabilities=CAPS)
    client.connect()
    client.handshake()
    return client


def ensure(client: PeerClient, key: str, args: list[str], kind: str, env: dict):
    seq = client._send(ensure_surface_request=pb.EnsureSurfaceRequest(
        request_id=os.urandom(16), key=key, cwd="/tmp", executable="/bin/sh", args=args,
        restart_policy=pb.ENSURE_SURFACE_RESTART_POLICY_NEVER, kind=kind, env=env,
    ))
    reply = client._read_until(
        lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "ensure_surface_response", 15
    ).ensure_surface_response
    if reply.result not in (pb.ENSURE_SURFACE_RESULT_CREATED, pb.ENSURE_SURFACE_RESULT_REUSED):
        fail(f"ensure {key} failed: result={reply.result}")
    return reply


def upsert(client: PeerClient, project=None, delete_id: str = "") -> None:
    request_id = uuid.uuid4().bytes
    seq = client._send(upsert_project_presentation_request=pb.UpsertProjectPresentationRequest(
        request_id=request_id, project=project, delete_project_id=delete_id,
    ))
    reply = client._read_until(
        lambda e: e.correlation_id == seq
        and e.WhichOneof("payload") == "upsert_project_presentation_response", 10
    ).upsert_project_presentation_response
    if not reply.ok:
        fail(f"project presentation refused: {reply.error_code} {reply.error_message}")


def send_turn(client: PeerClient, sid: bytes, text: str) -> None:
    seq = client._send(attach_surface=pb.AttachSurface(
        surface_id=sid, mode=pb.ATTACH_MODE_CO_WRITE, client_cols=80, client_rows=24))
    client._read_until(lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "attach_result", 10)
    client._send(input=pb.Input(surface_id=sid, keys=f"{text}\n".encode()))
    client._send(detach_surface=pb.DetachSurface(surface_id=sid))


def pane_texts(app: termmesh, tok: str) -> list[str]:
    reply = app._call("debug.agent.transcript", {}) or {}
    texts = []
    for agent in reply.get("agents", []):
        text = "\n".join(str(e.get("text", "")) for e in agent.get("entries", []))
        if tok in text:
            texts.append(text)
    return texts


def turn_lines(text: str, tok: str, turn: int) -> list[int]:
    return [int(n) for n in re.findall(rf"{tok}-T{turn}-L(\d+)\b", text)]


def wait_for(pred, timeout_s: float, what: str, step_s: float = 0.5):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        value = pred()
        if value:
            return value
        time.sleep(step_s)
    fail(f"timed out after {timeout_s:.0f}s waiting for {what}")


def one_pane(app: termmesh, tok: str, must_contain: str):
    def check():
        texts = pane_texts(app, tok)
        if len(texts) > 1:
            fail(f"{len(texts)} panes show the agent, expected one")
        return texts[0] if texts and must_contain in texts[0] else None
    return check


def main() -> int:
    if not DAEMON_SOCKET:
        fail("TERMMESH_DAEMON_UNIX_PATH is not set; run through scripts/run-tests-v2.sh")
    tok = "ar" + uuid.uuid4().hex[:8]
    project_id = f"agent-reattach-{tok}"
    client = peer()
    leader = ensure(client, f"agent-reattach/{tok}/leader", ["-c", "exec sleep 100000"], "", {})
    agent = ensure(client, f"termmesh/team/{tok}/agent/a1", ["-c", FAKE], "agent",
                   {"TOK": tok, "BIG": str(BIG_LINES)})
    leader_sid, agent_sid = bytes(leader.surface_id), bytes(agent.surface_id)
    try:
        upsert(client, pb.Team(
            name=project_id, project_id=project_id, team_uuid=str(uuid.uuid4()).upper(),
            working_directory="/tmp", created_at_unix_secs=int(time.time()),
            leader_surface_id=leader_sid,
            members=[pb.TeamMember(name="agent1", agent_instance_id=str(uuid.uuid4()), cli="claude",
                                   surface_id=agent_sid, surface_type="agent", working_directory="/tmp")],
        ))
        with termmesh(SOCKET_PATH) as app:
            wait_for(one_pane(app, tok, f"{tok}-ready"), 60, "the agent pane to open")
            send_turn(client, agent_sid, "go")
            wait_for(one_pane(app, tok, f"{tok}-T1-L20"), 20, "the first turn in the pane")
            send_turn(client, agent_sid, "big")
            wait_for(one_pane(app, tok, f"{tok}-T2-L{BIG_LINES}-"), 120, "the large turn in the pane", 1)
            print(f"wrote about {BIG_LINES * 260 // 1024} KiB before the relaunch")

            started = time.time()
            app.relaunch()
            # The reopened pane can show a tail before the host's replay lands,
            # so wait for the earliest turn rather than for the last line.
            try:
                text = wait_for(one_pane(app, tok, f"{tok}-T1-L20"), 60,
                                "the reopened pane to show the first turn", 0.25)
                print(f"reopened pane showed the first turn {time.time() - started:.2f}s after the relaunch began")
            except termmeshError:
                texts = pane_texts(app, tok)
                text = texts[0] if texts else ""
                print(f"reopened pane never showed the first turn; it holds {len(turn_lines(text, tok, 2))} "
                      f"lines of the large turn")
                reply = app._call("debug.agent.transcript", {}) or {}
                for agent in reply.get("agents", []):
                    entries = agent.get("entries", [])
                    kinds = {}
                    for e in entries:
                        kinds[e.get("kind")] = kinds.get(e.get("kind"), 0) + 1
                    print(f"  agent={agent.get('agent')} entries={len(entries)} kinds={kinds}")
                    for e in entries[:3] + entries[-2:]:
                        print(f"    {e.get('kind')}: {str(e.get('text', ''))[:90]!r}")
            time.sleep(2)
            text = wait_for(one_pane(app, tok, f"{tok}-T2-L{BIG_LINES}-"), 30, "the last line after the replay")

            first = turn_lines(text, tok, 1)
            if first != list(range(1, 21)):
                fail(f"the first turn after the relaunch is {first[:5]}..{first[-5:]} "
                     f"({len(first)} lines), expected lines 1-20 once")
            big = turn_lines(text, tok, 2)
            if len(big) != BIG_LINES or len(set(big)) != BIG_LINES:
                fail(f"the large turn after the relaunch has {len(big)} lines, {len(set(big))} distinct")
            print("PASS 1: every earlier line is back once after the relaunch")

            send_turn(client, agent_sid, "go")
            text = wait_for(one_pane(app, tok, f"{tok}-T3-L20"), 30, "a new turn after the relaunch")
            if turn_lines(text, tok, 3) != list(range(1, 21)):
                fail(f"the turn after the relaunch is {turn_lines(text, tok, 3)}")
            print("PASS 2: the reopened pane takes a new turn")
    finally:
        for step in (lambda: upsert(client, delete_id=project_id),
                     lambda: client.terminate_surface(agent_sid),
                     lambda: client.terminate_surface(leader_sid)):
            try:
                step()
            except (PeerClientError, termmeshError) as exc:
                print(f"cleanup: {exc}")
        client.close()
    print("PASS: a daemon-owned agent pane keeps its earlier turns across an app relaunch")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except termmeshError as exc:
        print(f"FAIL: {exc}")
        sys.exit(1)
