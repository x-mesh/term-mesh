#!/usr/bin/env python3
"""A native Claude agent of a This-Mac Project resumes its own session.

A native agent is a child process of the app, so a relaunch ends it and the
team comes back as new processes: Restore Fleet after a crash, the Resume Team
picker after a quit. Either way the agent continues only through
`claude --resume <sid>`, and that needs the session id on disk.

The native agent never recorded one: the id it states on its first `init`
event was dropped, the archive written at quit held no id at all, and the
daemon's gc deleted it as unresumable. The resume path also put `--resume` on
a command string that a native agent never runs.

This test checks the whole path with a real Claude turn:

1. after one turn the live snapshot holds the agent's session id;
2. after a crash (SIGKILL) Restore Fleet re-creates the team under the same
   uuid and the new native agent runs `--resume` with that id;
3. an update preserves the live snapshot, workspace, team and session ids;
4. after a normal quit the archive still holds the id, so the daemon's gc
   keeps it for the Resume Team picker.

The test Mac must have a logged-in `claude`.
"""

from __future__ import annotations

import glob
import json
import os
import signal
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
FLEET_KEY = "fleetRestoreMode"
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


def defaults_set(key: str, value) -> None:
    if value is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, key], capture_output=True)
    else:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, key, value], check=True)


def app_pid() -> int:
    pid_file = os.environ.get("TERMMESH_E2E_APP_PID_FILE")
    if not pid_file:
        fail("needs TERMMESH_E2E_APP_PID_FILE; run through scripts/run-tests-v2.sh")
    return int(Path(pid_file).read_text().strip())


def pid_alive(pid: int) -> bool:
    stat = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return bool(stat) and not stat.startswith("Z")


def native_claude(work: str) -> list[tuple[int, str]]:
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
            found.append((pid, parts[1]))
    return found


def team_row(client: termmesh, name: str):
    for team in client._call("team.list") or []:
        if team.get("team_name") == name or team.get("name") == name:
            return team
    return None


def snapshot_sid(team_uuid: str, agent: str):
    """The session id in the team's live snapshot. `headless.list_live_pane`
    reports only `has_session`, so read the agent file the snapshot wrote."""
    path = HEADLESS_ROOT / team_uuid.lower() / "agents" / f"{agent}.json"
    if not path.exists():
        return None
    return json.loads(path.read_text()).get("session_id")


def archived_sid(team_uuid: str, agent: str):
    for d in sorted(glob.glob(str(HEADLESS_ROOT / f"{team_uuid.lower()}.archived.*"))):
        path = Path(d) / "agents" / f"{agent}.json"
        if path.exists():
            sid = json.loads(path.read_text()).get("session_id")
            if sid:
                return sid
    return None


def stop_pid(pid: int) -> None:
    """End a native claude this test started, if it outlived its app."""
    try:
        wait_for(lambda: not pid_alive(pid), 30, f"claude pid {pid} to exit after its app")
    except termmeshError:
        os.kill(pid, signal.SIGTERM)
        wait_for(lambda: not pid_alive(pid), 10, f"claude pid {pid} to stop")


def main() -> int:
    old_fleet = defaults_read(FLEET_KEY)
    daemon_key = "terminal.daemonOwnedPanes.enabled"
    old_daemon = defaults_read(daemon_key)
    marker = Path(os.environ["TERMMESH_E2E_STATE_DIR"]) / "simulate-update-quit"
    team_name = None
    client = None
    try:
        defaults_set(FLEET_KEY, "always")
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, daemon_key, "-bool", "true"], check=True)
        with tempfile.TemporaryDirectory(prefix="native-resume-") as temp_dir:
            work = str(Path(temp_dir).resolve() / ("nr" + uuid.uuid4().hex[:8]))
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
            first_pid, _cmd = wait_for(lambda: native_claude(work), 60, "the native claude")[0]
            print(f"team={team_name} uuid={team_uuid} agent={agent} pid={first_pid}")

            # 1. One turn records the session id in the live snapshot.
            client._call("team.send", {
                "team_name": team_name, "agent_name": agent,
                "text": "Reply with exactly the word READY and do nothing else.",
            }, timeout_s=30)
            sid = wait_for(lambda: snapshot_sid(team_uuid, agent), 180, "the session id in the live snapshot", 2)
            print(f"1. live snapshot session_id={sid}")

            # 2. A crash leaves the snapshot live; Restore Fleet resumes it.
            os.kill(app_pid(), signal.SIGKILL)
            stop_pid(first_pid)
            client.relaunch()
            restored = wait_for(lambda: team_row(client, team_name), 90, "Restore Fleet to bring the team back", 1)
            if str(restored.get("team_uuid", "")).lower() != team_uuid.lower():
                fail(f"restored under {restored.get('team_uuid')}, expected {team_uuid}")
            second_pid, cmd = wait_for(lambda: native_claude(work), 60, "the restored native claude")[0]
            if f"--resume {sid}" not in cmd:
                fail(f"the restored native agent does not resume {sid}: {cmd[:400]}")
            print(f"2. restored pid={second_pid} resumes {sid}")

            workspace_id = restored["workspace_id"]

            def check_update_snapshot():
                marker.unlink(missing_ok=True)
                if not (marker.parent / "session.json.before-update").is_file():
                    fail("update did not checkpoint the session")
                if snapshot_sid(team_uuid, agent) != sid:
                    fail("update did not retain a live snapshot with the native session")
                if archived_sid(team_uuid, agent):
                    fail("update archived the Project")

            marker.touch()
            client.relaunch(while_stopped=check_update_snapshot)
            stop_pid(second_pid)
            restored = wait_for(lambda: team_row(client, team_name), 90, "update to restore the Project", 1)
            if str(restored.get("team_uuid", "")).lower() != team_uuid.lower():
                fail("update changed the Project UUID")
            if restored["workspace_id"].lower() != workspace_id.lower():
                fail("update changed the Project workspace UUID")
            second_pid, cmd = wait_for(lambda: native_claude(work), 60, "the updated native claude")[0]
            if f"--resume {sid}" not in cmd:
                fail("update lost the native session")
            print(f"update restored team={team_uuid} session={sid}")

            # 4. A normal quit archives the team with the id, so gc keeps it.
            client.relaunch()
            stop_pid(second_pid)
            kept = wait_for(lambda: archived_sid(team_uuid, agent), 30, "the session id in the quit archive")
            print(f"4. quit archive session_id={kept}")
    finally:
        if client is not None and team_name:
            try:
                if team_row(client, team_name):
                    client._call("team.destroy", {"team_name": team_name}, timeout_s=30)
            except termmeshError as exc:
                print(f"cleanup: team.destroy failed: {exc}")
        if client is not None:
            client.close()
        defaults_set(FLEET_KEY, old_fleet)
        marker.unlink(missing_ok=True)
        if old_daemon is None:
            defaults_set(daemon_key, None)
        else:
            subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, daemon_key, "-bool", old_daemon], check=True)

    print("PASS: a native Claude agent resumes its session after a crash and keeps it through a quit")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except termmeshError as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        raise SystemExit(1)
