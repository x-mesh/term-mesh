#!/usr/bin/env python3
"""A native Claude agent of a This-Mac Project can run under this Mac's daemon.

With `localProjectDaemonAgents` set, the app asks its own daemon to start the
agent instead of starting it as a child process, and shows it in the same
native pane. This test checks the first slice of that path with a real turn:

1. the agent's claude process descends from term-meshd, not from the app;
2. `TERMMESH_SOCKET` inside it is the app socket, so `tm-agent` reaches the
   team (the daemon answers no team methods);
3. a turn sent with `team.send` reaches it and its session id comes back into
   the team's live snapshot, so the output stream flows to the pane;
4. `team.destroy` stops the daemon's agent: no process outlives the team.

The test Mac must have a logged-in `claude`.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
FEATURE_KEY = "localProjectDaemonAgents"
DAEMON_PANES_KEY = "terminal.daemonOwnedPanes.enabled"
HEADLESS_ROOT = Path.home() / ".term-mesh" / "headless"
ROLE = "tester"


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


def defaults_read(key: str):
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, key], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def defaults_restore(key: str, old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, key], capture_output=True)
    else:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, key, "-bool", old], check=True)


def app_pid() -> int:
    pid_file = os.environ.get("TERMMESH_E2E_APP_PID_FILE")
    if not pid_file:
        fail("needs TERMMESH_E2E_APP_PID_FILE; run through scripts/run-tests-v2.sh")
    return int(Path(pid_file).read_text().strip())


def pid_alive(pid: int) -> bool:
    stat = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return bool(stat) and not stat.startswith("Z")


def native_claude(work: str) -> list[int]:
    """Claude processes speaking stream-json whose working directory is `work`."""
    out = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True, check=True).stdout
    found = []
    for line in out.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) != 2 or "--input-format stream-json" not in parts[1] or "claude" not in parts[1]:
            continue
        pid = int(parts[0])
        cwd = subprocess.run(["lsof", "-a", "-p", str(pid), "-d", "cwd", "-Fn"], capture_output=True, text=True).stdout
        if any(entry == "n" + work for entry in cwd.splitlines()):
            found.append(pid)
    return found


def ancestors(pid: int) -> list[tuple[int, str]]:
    chain = []
    while pid > 1 and len(chain) < 16:
        row = subprocess.run(["ps", "-o", "ppid=,comm=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
        if not row:
            break
        ppid, comm = row.split(None, 1)
        pid = int(ppid)
        chain.append((pid, os.path.basename(comm)))
    return chain


def process_env(pid: int, name: str):
    """One variable of a process this user owns (`ps eww` prints them after
    the command)."""
    out = subprocess.run(["ps", "eww", "-o", "command=", "-p", str(pid)], capture_output=True, text=True).stdout
    for token in out.split():
        if token.startswith(name + "="):
            return token.split("=", 1)[1]
    return None


def team_row(client: termmesh, name: str):
    for team in client._call("team.list") or []:
        if team.get("team_name") == name or team.get("name") == name:
            return team
    return None


def snapshot_sid(team_uuid: str, agent: str):
    path = HEADLESS_ROOT / team_uuid.lower() / "agents" / f"{agent}.json"
    if not path.exists():
        return None
    return json.loads(path.read_text()).get("session_id")


def main() -> int:
    old_feature = defaults_read(FEATURE_KEY)
    old_daemon = defaults_read(DAEMON_PANES_KEY)
    team_name = None
    client = None
    agent_pid = None
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, FEATURE_KEY, "-bool", "true"], check=True)
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, DAEMON_PANES_KEY, "-bool", "true"], check=True)
        with tempfile.TemporaryDirectory(prefix="daemon-agent-") as temp_dir:
            work = str(Path(temp_dir).resolve() / ("da" + uuid.uuid4().hex[:8]))
            Path(work).mkdir()
            subprocess.run(["git", "init", "-q", work], check=True)
            team_name = Path(work).name
            client = termmesh(SOCKET_PATH)
            client.connect()

            created = client._call("debug.project.create", {
                "directory": work, "roles": [ROLE], "leader_cli": "claude",
            }, timeout_s=30)
            if created.get("team") != team_name:
                fail(f"debug.project.create did not make {team_name}: {created!r}")
            team = wait_for(lambda: team_row(client, team_name), 30, "the team in team.list")
            team_uuid = team["team_uuid"]
            agent = (team.get("agents") or [{}])[0].get("name") or ROLE
            agent_pid = wait_for(lambda: native_claude(work), 60, "the agent's claude")[0]

            # 1. The daemon, not the app, is its ancestor.
            chain = ancestors(agent_pid)
            names = [comm for _, comm in chain]
            if app_pid() in [pid for pid, _ in chain]:
                fail(f"the agent's claude descends from the app: {chain}")
            if "term-meshd" not in names:
                fail(f"the agent's claude does not descend from term-meshd: {chain}")
            print(f"1. claude pid={agent_pid} ancestors={names}")

            # 2. tm-agent inside it reaches the app.
            socket = process_env(agent_pid, "TERMMESH_SOCKET")
            if socket != SOCKET_PATH:
                fail(f"TERMMESH_SOCKET inside the agent is {socket!r}, expected the app socket {SOCKET_PATH}")
            print(f"2. TERMMESH_SOCKET={socket}")

            # 3. A turn goes in and the session id comes back out.
            client._call("team.send", {
                "team_name": team_name, "agent_name": agent,
                "text": "Reply with exactly the word READY and do nothing else.",
            }, timeout_s=30)
            sid = wait_for(lambda: snapshot_sid(team_uuid, agent), 180, "the session id in the live snapshot", 2)
            print(f"3. live snapshot session_id={sid}")

            # 4. Destroying the team stops the daemon's agent.
            client._call("team.destroy", {"team_name": team_name}, timeout_s=30)
            team_name = None
            wait_for(lambda: not pid_alive(agent_pid), 30, f"the agent's claude pid {agent_pid} to exit")
            agent_pid = None
            print("4. team.destroy stopped the daemon's agent")
    finally:
        if client is not None and team_name:
            try:
                if team_row(client, team_name):
                    client._call("team.destroy", {"team_name": team_name}, timeout_s=30)
            except termmeshError as exc:
                print(f"cleanup: team.destroy failed: {exc}")
        if agent_pid is not None and pid_alive(agent_pid):
            print(f"cleanup: stopping leftover claude pid {agent_pid}")
            subprocess.run(["kill", str(agent_pid)], capture_output=True)
        if client is not None:
            client.close()
        defaults_restore(FEATURE_KEY, old_feature)
        defaults_restore(DAEMON_PANES_KEY, old_daemon)

    print("PASS: a This-Mac native agent runs under the daemon, takes a turn, and ends with its team")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except termmeshError as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        raise SystemExit(1)
