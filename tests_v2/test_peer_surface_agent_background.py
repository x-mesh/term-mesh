#!/usr/bin/env python3
"""Live daemon E2E for surface.agent_background on a daemon host.

The Review Board reads the background commands of a codex in a remote pane
through surface.agent_background: the host answers with the codex rollout
lines that report them and the commands codex is running. Covers the
capability, the attachment check, a codex that holds its own rollout, paging
from an offset, and a codex TUI served by a shared app-server, which the host
pairs with the pane by directory and start time and declines once a second
thread there (as `/new` starts) takes its place.

The command list and the shared-server path need the host's process reader,
which exists on Linux and macOS.
"""

from __future__ import annotations

import json
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from contextlib import closing
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import peer_client as pc
from peer_client import PeerClient, PeerClientError, TermMeshDaemon

AGENT_BACKGROUND = "surface.agent_background"
PROCESSES = sys.platform.startswith("linux") or sys.platform == "darwin"
# A child in a session of its own, as codex starts each command.
DETACHED_SLEEP = "python3 -c 'import os; os.setsid(); os.execvp(\"sleep\", [\"sleep\", \"300\"])' &"
# Records the pid of what was just started in $2, so the test can end it.
RECORD = 'echo $! >>"$2"'
# A fake codex TUI with nothing open.
IDLE = f'sleep 3600 & {RECORD}; wait'
# A fake codex holding the rollout ($1) open, running one command.
HOLDER = f'exec 3<"$1"; {DETACHED_SLEEP} {RECORD}; {IDLE}'


def require(condition: bool, message: str) -> None:
    if not condition:
        raise PeerClientError(message)


def answer(client: PeerClient, params: dict) -> dict | None:
    response = client.team_call(AGENT_BACKGROUND, params)
    require(response.ok, f"refused: {response.error_code} {response.error_message}")
    return json.loads(response.result_json)


def wait_for(client: PeerClient, params: dict, ready, what: str, timeout_s: float = 20.0) -> dict:
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        last = answer(client, params)
        if ready(last):
            return last
        time.sleep(0.25)
    raise PeerClientError(f"{what}: last answer {last}")


def write_rollout(home: Path, cwd: Path, markers: list[str]) -> tuple[Path, str]:
    session = str(uuid.uuid4())
    now = datetime.now(timezone.utc)
    day = home / ".codex" / "sessions" / now.strftime("%Y/%m/%d")
    day.mkdir(parents=True, exist_ok=True)
    path = day / f"rollout-{now.strftime('%Y-%m-%dT%H-%M-%S')}-{session}.jsonl"
    stamp = now.strftime("%Y-%m-%dT%H:%M:%S.") + f"{now.microsecond // 1000:03d}Z"
    meta = {"timestamp": stamp, "type": "session_meta",
            "payload": {"id": session, "timestamp": stamp, "cwd": str(cwd), "originator": "codex-tui"}}
    filler = json.dumps({"type": "response_item", "payload": {"type": "message", "content": "x" * 64}})
    with open(path, "w") as f:
        f.write(json.dumps(meta) + "\n" + filler + "\n")
        for line in markers:
            f.write(line + "\n" + filler + "\n")
    return path, session


def exec_line(n: int) -> str:
    return json.dumps({"type": "response_item", "payload": {"type": "function_call", "name": "exec_command",
                       "call_id": f"call_{n}", "arguments": json.dumps({"cmd": f"sleep {n}"})}},
                      separators=(",", ":"))


def main() -> int:
    fixture = Path(tempfile.mkdtemp(prefix="tm-agentbg-e2e-", dir="/tmp")).resolve()
    daemon = TermMeshDaemon()
    extra: list[subprocess.Popen] = []
    detached = fixture / "detached.pids"
    try:
        bin_dir = fixture / "bin"
        bin_dir.mkdir()
        # The pane tracker names a pane's CLI by its process name.
        codex = bin_dir / "codex"
        # Not /bin/sh: on macOS it re-executes bash, which renames the process.
        shutil.copy("/bin/bash", codex)
        own_dir = fixture / "own"
        shared_dir = fixture / "shared"
        own_dir.mkdir()
        shared_dir.mkdir()
        home = daemon.home_dir
        markers = [exec_line(n) for n in range(3)]
        own_rollout, own_session = write_rollout(home, own_dir, markers)

        daemon.start()
        with closing(PeerClient(str(daemon.peer_socket_path), display_name="agent-bg-e2e")) as client:
            client.connect()
            client.handshake()
            require(pc.SURFACE_AGENT_BACKGROUND_CAPABILITY in client.host_capabilities,
                    f"host omitted {pc.SURFACE_AGENT_BACKGROUND_CAPABILITY}: {client.host_capabilities}")

            own = client.ensure_surface(
                key="agent-bg-own", cwd=str(own_dir), executable="/bin/sh",
                args=["-c", f"exec {shlex.quote(str(codex))} -c {shlex.quote(HOLDER)} codex "
                      f"{shlex.quote(str(own_rollout))} {shlex.quote(str(detached))}"])
            own_hex = own.surface_id.hex()
            refused = client.team_call(AGENT_BACKGROUND, {"surface_id": own_hex})
            require(not refused.ok and refused.error_code == "not_attached", f"before attach: {refused}")
            client.attach_surface(own.surface_id)

            first = wait_for(client, {"surface_id": own_hex},
                             lambda a: (a.get("codex") or {}).get("session_id") == own_session
                             and (not PROCESSES or a["codex"]["execs"]),
                             "the host never paired the pane with its own rollout")["codex"]
            require(first["lines"] == markers, f"sent {first['lines']!r}, want only the exec lines")
            require(first["offset"] == own_rollout.stat().st_size and not first["more"], f"first read: {first}")
            if PROCESSES:
                require([e["argv"] for e in first["execs"]] == [["sleep", "300"]],
                        f"execs: {first['execs']}")

            more = [exec_line(10)]
            with open(own_rollout, "a") as f:
                f.write(more[0] + "\n")
            nxt = answer(client, {"surface_id": own_hex, "session_id": own_session, "offset": first["offset"]})
            require(nxt["codex"]["lines"] == more, f"continued read: {nxt}")
            over = answer(client, {"surface_id": own_hex, "session_id": "other", "offset": nxt["codex"]["offset"]})
            require(over["codex"]["lines"] == markers + more, "another session id must start the read over")

            if PROCESSES:
                # A TUI that holds nothing: its thread runs in an app-server
                # outside the pane.
                tui = client.ensure_surface(key="agent-bg-tui", cwd=str(shared_dir), executable="/bin/sh",
                                            args=["-c", f"exec {shlex.quote(str(codex))} -c {shlex.quote(IDLE)} codex - "
                                                  f"{shlex.quote(str(detached))}"])
                tui_hex = tui.surface_id.hex()
                client.attach_surface(tui.surface_id)
                time.sleep(1.5)
                shared_rollout, shared_session = write_rollout(home, shared_dir, markers)
                extra.append(subprocess.Popen([str(codex), "-c", HOLDER, "codex", str(shared_rollout), str(detached)],
                                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
                shared = wait_for(client, {"surface_id": tui_hex},
                                  lambda a: (a.get("codex") or {}).get("session_id") == shared_session
                                  and a["codex"]["execs"],
                                  "the host never paired the TUI with the shared server's rollout")["codex"]
                require(shared["lines"] == markers, f"shared lines: {shared['lines']!r}")
                require([e["argv"] for e in shared["execs"]] == [["sleep", "300"]], f"shared execs: {shared['execs']}")

                # `/new`: the server starts another thread there and keeps the
                # first one's rollout open. The pane shows the newer one.
                time.sleep(1.1)
                renewed, renewed_session = write_rollout(home, shared_dir, markers)
                extra.append(subprocess.Popen([str(codex), "-c", HOLDER, "codex", str(renewed), str(detached)],
                                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
                wait_for(client, {"surface_id": tui_hex},
                         lambda a: (a.get("codex") or {}).get("session_id") == renewed_session,
                         "the newer thread in the directory must take the pane")
        print("PASS: surface.agent_background (process checks: %s)" % PROCESSES)
        return 0
    finally:
        for proc in extra:
            proc.kill()
        daemon.stop()
        if detached.exists():
            for pid in detached.read_text().split():
                subprocess.run(["kill", pid], check=False, stderr=subprocess.DEVNULL)
        shutil.rmtree(fixture, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
