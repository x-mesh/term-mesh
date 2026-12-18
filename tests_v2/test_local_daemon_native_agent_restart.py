#!/usr/bin/env python3
"""A daemon-run native agent outlives its app and is not started twice.

With `localProjectDaemonAgents` on, this Mac's daemon runs the native Claude
agent of a Project. The app can stop in three ways, and each one has to leave
the agent running and bring the team back to that same process:

1. a crash (SIGKILL): Restore Fleet re-creates the team;
2. an update (`simulate-update-quit`): the Project comes back from the live
   snapshot;
3. a normal quit: the team is archived for the Resume Team picker, and
   resuming it from there reattaches too, and the reattached agent takes a
   new turn that reports.

A pane that reattaches replays the agent's whole stream. The turns in it were
reported by the app that ran then, so the member's reply file must not be
written again.

The test records what happens in every mode before it judges, so one run
shows the whole picture: whether the original pid survived the stop, which
claude processes run after the app returned, and what the snapshot or archive
kept. Then it checks that the original pid survived, that exactly one claude
serves the member afterwards and that it is the original one, and that
destroying the team leaves none. Last it replaces the daemon under the
attached pane and checks that the same agent takes a turn again.

The test Mac must have a logged-in `claude`.
"""

from __future__ import annotations

import glob
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError, daemon_call

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
FEATURE_KEY = "localProjectDaemonAgents"
DAEMON_PANES_KEY = "terminal.daemonOwnedPanes.enabled"
FLEET_KEY = "fleetRestoreMode"
HEADLESS_ROOT = Path.home() / ".term-mesh" / "headless"
RESULTS_ROOT = Path.home() / ".term-mesh" / "results"
ROLE = "tester"
SETTLE_S = 20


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


def defaults_restore(key: str, old, kind: str) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, key], capture_output=True)
    else:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, key, kind, old], check=True)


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
    return sorted(found)


def parent_names(pid: int) -> list[str]:
    names = []
    while pid > 1 and len(names) < 16:
        row = subprocess.run(["ps", "-o", "ppid=,comm=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
        if not row:
            break
        ppid, comm = row.split(None, 1)
        pid = int(ppid)
        names.append(os.path.basename(comm))
    return names


def team_row(client: termmesh, name: str):
    for team in client._call("team.list") or []:
        if team.get("team_name") == name or team.get("name") == name:
            return team
    return None


def live_agent(team_uuid: str, agent: str) -> dict:
    path = HEADLESS_ROOT / team_uuid.lower() / "agents" / f"{agent}.json"
    return json.loads(path.read_text()) if path.exists() else {}


def archived_agent(team_uuid: str, agent: str) -> dict:
    for d in sorted(glob.glob(str(HEADLESS_ROOT / f"{team_uuid.lower()}.archived.*")), reverse=True):
        path = Path(d) / "agents" / f"{agent}.json"
        if path.exists():
            return json.loads(path.read_text())
    return {}


def reply_mtime(team_name: str, agent: str) -> float:
    """Newest write to the member's reply file (`TeamOrchestrator.fileReport`)."""
    files = glob.glob(str(RESULTS_ROOT / team_name / f"{agent}*reply.md"))
    return max((os.path.getmtime(f) for f in files), default=0.0)


def dcall(method: str, params=None, timeout: float = 10.0):
    return daemon_call(method, params or {}, timeout=timeout, daemon_socket=DAEMON_SOCKET)


def daemon_image(pid: int) -> str:
    out = subprocess.run(["lsof", "-a", "-p", str(pid), "-d", "txt", "-Fn"],
                         capture_output=True, text=True).stdout
    for line in out.splitlines():
        if line.startswith("n") and "term-meshd" in line:
            return os.path.realpath(line[1:])
    return ""


def member_panel(client: termmesh, team_name: str, agent: str):
    team = team_row(client, team_name) or {}
    for row in team.get("agents") or []:
        if row.get("name") == agent:
            return row.get("panel_id") or row.get("panelId")
    return None


def kept(record: dict) -> dict:
    return {k: record.get(k) for k in ("session_id", "daemon_surface_id")}


def main() -> int:
    old = {
        FEATURE_KEY: defaults_read(FEATURE_KEY),
        DAEMON_PANES_KEY: defaults_read(DAEMON_PANES_KEY),
        FLEET_KEY: defaults_read(FLEET_KEY),
    }
    marker = Path(os.environ["TERMMESH_E2E_STATE_DIR"]) / "simulate-update-quit"
    observations: list[dict] = []
    seen_pids: set[int] = set()
    team_name = None
    client = None
    work = None
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, FEATURE_KEY, "-bool", "true"], check=True)
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, DAEMON_PANES_KEY, "-bool", "true"], check=True)
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, FLEET_KEY, "always"], check=True)
        with tempfile.TemporaryDirectory(prefix="daemon-agent-restart-") as temp_dir:
            work = str(Path(temp_dir).resolve() / ("dr" + uuid.uuid4().hex[:8]))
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
            first_pid = wait_for(lambda: native_claude(work), 60, "the agent's claude")[0]
            seen_pids.add(first_pid)
            if "term-meshd" not in parent_names(first_pid):
                fail(f"claude {first_pid} does not run under the daemon: {parent_names(first_pid)}")

            client._call("team.send", {
                "team_name": team_name, "agent_name": agent,
                "text": "Reply with exactly the word READY and do nothing else.",
            }, timeout_s=30)
            wait_for(lambda: live_agent(team_uuid, agent).get("session_id"), 180,
                     "the session id in the live snapshot", 2)
            wait_for(lambda: live_agent(team_uuid, agent).get("daemon_surface_id"), 30,
                     "the daemon surface id in the live snapshot", 1)
            reported_at = wait_for(lambda: reply_mtime(team_name, agent), 30, "the member's reply file")
            print(f"start: pid={first_pid} snapshot={kept(live_agent(team_uuid, agent))}")

            def observe(mode: str, stopped_alive: bool, record: dict) -> None:
                time.sleep(SETTLE_S)
                pids = native_claude(work)
                seen_pids.update(pids)
                row = {
                    "mode": mode,
                    "original_alive_while_stopped": stopped_alive,
                    "kept_while_stopped": kept(record),
                    "claude_after_return": pids,
                    "original_pid": first_pid,
                    "team_back": bool(team_row(client, team_name)),
                    "reply_rewritten": reply_mtime(team_name, agent) != reported_at,
                }
                observations.append(row)
                print("observe: " + json.dumps(row))

            # 1. Crash.
            os.kill(app_pid(), signal.SIGKILL)
            time.sleep(3)
            crash_alive = pid_alive(first_pid)
            crash_record = live_agent(team_uuid, agent)
            client.relaunch()
            wait_for(lambda: team_row(client, team_name), 90, "Restore Fleet to bring the team back", 1)
            observe("crash", crash_alive, crash_record)

            # 2. Update.
            stopped: dict = {}

            def during_update() -> None:
                marker.unlink(missing_ok=True)
                stopped["alive"] = pid_alive(first_pid)
                stopped["record"] = live_agent(team_uuid, agent)

            marker.touch()
            client.relaunch(while_stopped=during_update)
            wait_for(lambda: team_row(client, team_name), 90, "update to restore the Project", 1)
            observe("update", stopped.get("alive", False), stopped.get("record", {}))

            # 3. Normal quit.
            def during_quit() -> None:
                stopped["alive"] = pid_alive(first_pid)
                stopped["record"] = archived_agent(team_uuid, agent) or live_agent(team_uuid, agent)

            client.relaunch(while_stopped=during_quit)
            observe("quit", stopped.get("alive", False), stopped.get("record", {}))

            # 4. Resume Team brings the archived team back to the same agent.
            client._call("debug.team.restore_fleet", {"team_uuid": team_uuid}, timeout_s=10)
            wait_for(lambda: team_row(client, team_name), 90, "Resume Team to bring the team back", 1)
            observe("resume", stopped.get("alive", False), stopped.get("record", {}))

            # 5. The reattached agent still takes a turn, and that turn reports.
            client._call("team.send", {
                "team_name": team_name, "agent_name": agent,
                "text": "Reply with exactly the word AGAIN and do nothing else.",
            }, timeout_s=30)
            answered_at = wait_for(
                lambda: (m := reply_mtime(team_name, agent)) != reported_at and m, 180,
                "the reattached agent to report a new turn", 2,
            )
            replies = [Path(f).read_text() for f in glob.glob(str(RESULTS_ROOT / team_name / f"{agent}*reply.md"))]
            if not any("AGAIN" in r for r in replies):
                fail(f"the new turn's reply is not AGAIN: {replies!r}")
            if native_claude(work) != [first_pid]:
                fail(f"the new turn ran outside pid {first_pid}: {native_claude(work)}")
            print(f"turn after reattach: reported at {answered_at}")

            # 6. Replacing the daemon under an attached pane keeps the agent,
            # and the member's pane takes a turn again without help.
            if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
                fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
            daemon_pid = int(dcall("daemon.status")["pid"])
            image = daemon_image(daemon_pid)
            if not image:
                fail(f"cannot read the image of daemon pid {daemon_pid}")
            copy = Path(temp_dir) / "term-meshd"
            shutil.copy2(image, copy)
            panel_before = member_panel(client, team_name, agent)
            try:
                dcall("daemon.replace", {"binary": str(copy)}, timeout=120)
            except termmeshError as exc:
                if "daemon RPC error" in str(exc):
                    fail(f"daemon refused the replacement: {exc}")
            wait_for(lambda: dcall("daemon.status").get("adopted_surfaces") is not None, 30, "the new daemon image")
            if native_claude(work) != [first_pid]:
                fail(f"daemon.replace changed the agent: {native_claude(work)} (was {first_pid})")
            time.sleep(SETTLE_S)
            panel_after = member_panel(client, team_name, agent)
            print(f"replace: daemon pid={daemon_pid} panel {panel_before} -> {panel_after}")
            before_turn = reply_mtime(team_name, agent)
            client._call("team.send", {
                "team_name": team_name, "agent_name": agent,
                "text": "Reply with exactly the word REPLACED and do nothing else.",
            }, timeout_s=30)
            wait_for(lambda: reply_mtime(team_name, agent) != before_turn, 180,
                     "the agent to report a turn after daemon.replace", 2)
            replies = [Path(f).read_text() for f in glob.glob(str(RESULTS_ROOT / team_name / f"{agent}*reply.md"))]
            if not any("REPLACED" in r for r in replies):
                fail(f"the turn after daemon.replace did not answer REPLACED: {replies!r}")
            if native_claude(work) != [first_pid]:
                fail(f"after daemon.replace claude is {native_claude(work)}, expected [{first_pid}]")
            print("replace: the same agent took a turn after the daemon was replaced")

            # 7. Destroying the team ends the agent.
            if team_row(client, team_name):
                client._call("team.destroy", {"team_name": team_name}, timeout_s=30)
            try:
                wait_for(lambda: not native_claude(work), 30, "no claude left after team.destroy")
                left = []
            except termmeshError:
                left = native_claude(work)
            print(f"destroy: claude left={left}")
            team_name = None

            problems = []
            for row in observations:
                mode = row["mode"]
                if not row["original_alive_while_stopped"]:
                    problems.append(f"{mode}: the original claude did not outlive the app")
                if not row["kept_while_stopped"].get("daemon_surface_id"):
                    problems.append(f"{mode}: the daemon surface id was not kept")
                if row["claude_after_return"] != [first_pid]:
                    problems.append(f"{mode}: expected only pid {first_pid}, saw {row['claude_after_return']}")
                if row["reply_rewritten"]:
                    problems.append(f"{mode}: the replayed turn was reported again")
            if left:
                problems.append(f"team.destroy left claude {left}")
            if problems:
                fail("; ".join(problems))
    finally:
        if client is not None and team_name:
            try:
                if team_row(client, team_name):
                    client._call("team.destroy", {"team_name": team_name}, timeout_s=30)
            except termmeshError as exc:
                print(f"cleanup: team.destroy failed: {exc}")
        if client is not None:
            client.close()
        if work:
            for pid in sorted(seen_pids):
                if pid_alive(pid):
                    print(f"cleanup: ending claude {pid} this test started")
                    os.kill(pid, signal.SIGTERM)
        marker.unlink(missing_ok=True)
        defaults_restore(FEATURE_KEY, old[FEATURE_KEY], "-bool")
        defaults_restore(DAEMON_PANES_KEY, old[DAEMON_PANES_KEY], "-bool")
        defaults_restore(FLEET_KEY, old[FLEET_KEY], "-string")

    print("PASS: a daemon-run native agent outlives every kind of app stop and is not started twice")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except termmeshError as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        raise SystemExit(1)
