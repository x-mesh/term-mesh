#!/usr/bin/env python3
"""Mesh-send to a GUI host's team agent and answer it, the way hosts really do.

A Mac GUI host advertises its daemon as the session owner, so the viewer's
`team.mesh.send` for that host lands on the daemon, which does not run the
GUI app's teams. The daemon must hand the host-proved send to the GUI app,
which delivers it as one framed native turn carrying the verified sender.
`test_mesh_send_gui_route.py` calls the GUI socket directly and never passes
through the daemon; this test does.

Then the reply leg: the GUI host learns the viewer as a host, the viewer's
leader sends a request that offers an answer, the GUI agent answers with
`tm-agent mesh-reply`, and the answer reaches the viewer leader's request
board. The GUI host reaches the viewer app's peer socket, which sends it on
to the viewer's daemon, the session owner the viewer advertises; the daemon
has to hand the answer to the viewer app.
"""
from __future__ import annotations

import json
import os
import plistlib
import re
import subprocess
import tempfile
import time
import uuid
from contextlib import ExitStack
from pathlib import Path

from termmesh import termmesh, termmeshError
from test_mesh_send_gui_route import fixture_default, stop_tunnel
from test_mesh_send_no_pane_input import start_raw_recorder
from test_mesh_send_remote_route import wait_for
from test_peer_ports_project_owner import _open_tunnel, _required_fixture
from test_remote_project_restart_reattach import _assert_session_owner_route, _connect
from test_team_send_native_return_skip import FAKE_CODEX


def dump_fixture_logs(target: str, fixture_root: Path) -> None:
    """Show what the fixture daemon and app logged about the mesh route."""
    probe = (
        f"grep -E 'mesh app route|mesh send (for|forwarded)|subscribe|app_route' "
        f"{str(fixture_root / 'daemon.log')!r} 2>&1 | tail -20; echo '== gui.log'; "
        f"grep -v Sentry {str(fixture_root / 'gui.log')!r} 2>&1 | grep -iE 'mesh|daemon|subscri' | tail -30; "
        f"echo '== gui ps'; ps -o pid,etime,command -p $(cat {str(fixture_root / 'gui.pid')!r}) 2>&1 | cut -c1-200"
    )
    out = subprocess.run(["ssh", "-o", "BatchMode=yes", target, probe],
                         text=True, capture_output=True, timeout=30, check=False)
    print("== fixture logs ==\n" + out.stdout + out.stderr)


def dump_reply_logs(target: str, fixture_root: Path, replied, board) -> None:
    """Show where the GUI agent's answer went on both hosts."""
    print("== mesh-reply stdout ==\n" + replied.stdout + "\n== mesh-reply stderr ==\n" + replied.stderr)
    print("== viewer leader board ==\n" + json.dumps(board, indent=1)[:4000])
    logs = sorted(Path("/tmp").glob("term-meshd-e2e-*.log"), key=lambda p: p.stat().st_mtime)
    if logs:
        lines = [line for line in logs[-1].read_text(errors="replace").splitlines()
                 if re.search(r"mesh|reply|app route", line, re.I)]
        print(f"== viewer daemon {logs[-1]} ==\n" + "\n".join(lines[-40:]))
    probe = (
        f"grep -iE 'mesh|reply' {str(fixture_root / 'daemon.log')!r} 2>&1 | tail -20; echo '== gui.log'; "
        f"grep -v Sentry {str(fixture_root / 'gui.log')!r} 2>&1 | grep -iE 'mesh|reply' | tail -30"
    )
    out = subprocess.run(["ssh", "-o", "BatchMode=yes", target, probe],
                         text=True, capture_output=True, timeout=30, check=False)
    print("== fixture reply logs ==\n" + out.stdout + out.stderr)


def leader_token(surface_id: str):
    """The leader pane's shell carries the board token in its environment."""
    out = subprocess.run(["ps", "-E", "-ax", "-o", "command="], capture_output=True, text=True).stdout
    for line in out.splitlines():
        if f"TERMMESH_SURFACE_ID={surface_id}" in line:
            match = re.search(r"TERMMESH_LEADER_REQUEST_TOKEN=(\S+)", line)
            if match:
                return match.group(1)
    return None


def main() -> int:
    if os.environ.get("TERMMESH_E2E_REQUIRE_SESSION_OWNER_REDIRECT") != "1":
        print("SKIP: strict localhost Project owner fixture was not requested")
        return 0
    host, _ = _required_fixture()
    target = host.removeprefix("ssh:")
    team = f"mesh-owner-{uuid.uuid4().hex[:8]}"
    with ExitStack() as cleanup:
        viewer = cleanup.enter_context(termmesh())
        route = _assert_session_owner_route(_connect(viewer, host))
        gui_socket = str(route["serving_socket"])
        daemon_socket = str(route["session_owner_socket"])
        assert gui_socket != daemon_socket, route

        fixture_root = Path(gui_socket).parent
        with (fixture_root / "gui.app/Contents/Info.plist").open("rb") as file:
            domain = plistlib.load(file)["CFBundleIdentifier"]
        assert domain.startswith("com.termmesh.e2e.release."), domain
        work = Path(cleanup.enter_context(tempfile.TemporaryDirectory(prefix="tm-mesh-own-", dir="/tmp")))
        transcript = work / "turns.jsonl"
        fake = work / "codex"
        hook = '    elif method == "turn/start":\n'
        assert FAKE_CODEX.count(hook) == 1
        fake.write_text(FAKE_CODEX.replace(hook, hook +
            f"        with open({str(transcript)!r}, 'a', encoding='utf-8') as out:\n"
            "            out.write(json.dumps(request['params']['input']) + '\\n')\n", 1))
        fake.chmod(0o700)
        for name, kind, setting in (
            ("cliPath.codex", "-string", str(fake)),
            ("agentPipeTransport.enabled", "-bool", "true"),
            ("agentPipeTransport.nativePanel", "-bool", "true"),
        ):
            fixture_default(cleanup, domain, name, kind, setting)

        gui_control_sock = work / "ctl.sock"
        cleanup.callback(stop_tunnel, _open_tunnel(
            target, str(fixture_root / "gui-control.sock"), gui_control_sock))
        gui = cleanup.enter_context(termmesh(str(gui_control_sock)))
        gui.team_create(team, [])
        cleanup.callback(gui.team_destroy, team)
        cli = Path(__file__).resolve().parents[1] / "daemon/target/release/tm-agent"
        env = {key: value for key, value in os.environ.items() if not key.startswith("TERMMESH_LEADER_")}
        env.update(
            TERMMESH_SOCKET=str(gui_control_sock),
            TERMMESH_SOCKET_PATH=str(gui_control_sock),
            TERMMESH_DAEMON_SOCKET=str(fixture_root / "term-meshd.sock"),
            TERMMESH_DAEMON_UNIX_PATH=str(fixture_root / "term-meshd.sock"),
        )
        add = subprocess.run(
            [str(cli), "--team", team, "add", "reviewer", "--name", "receiver",
             "--cli", "codex", "--warmup", "--warmup-timeout", "20"],
            env=env, text=True, capture_output=True, timeout=30, check=False,
        )
        assert add.returncode == 0, (add.stdout, add.stderr)
        rows = gui._call("team.recipients", {"team_name": team})["recipients"]
        [agent] = [row for row in rows if row["agent_name"] == "receiver"]
        assert agent["can_receive"] and agent["host_key"] is None, agent

        pane_input = work / "pane-input"
        observer = start_raw_recorder(gui, cleanup, pane_input)
        gui.focus_surface(observer)
        baseline = transcript.read_bytes() if transcript.exists() else b""
        message = f"GUI owner forward {uuid.uuid4().hex}"
        request_id = str(uuid.uuid4())
        try:
            receipt = viewer._call("team.mesh.send", {
                "team_name": team, "agent_id": agent["agent_id"], "host_key": host,
                "request_id": request_id, "text": message,
            }, timeout_s=30)
        except termmeshError as error:
            dump_fixture_logs(target, fixture_root)
            raise AssertionError(
                f"viewer mesh send through the daemon owner {daemon_socket} failed: {error}"
            ) from error
        assert receipt["state"] in {"submitted", "delivered"}, receipt
        assert receipt["request_id"] == request_id and receipt["agent_id"] == agent["agent_id"], receipt

        def recorded_turn():
            data = transcript.read_bytes() if transcript.exists() else b""
            return data if len(data) > len(baseline) and data.endswith(b"\n") else None

        first = wait_for(recorded_turn, "GUI native receiver transcript", timeout=10)
        [turn] = [json.loads(line) for line in first[len(baseline):].splitlines()]
        [framed] = [item["text"] for item in turn if item["type"] == "text"]
        assert framed.startswith("[term-mesh]") and f"\n{message}\n--- end message " in framed, turn
        assert "Sender host key fingerprint (verified): " in framed, framed
        viewer_fingerprint = framed.split("Sender host key fingerprint (verified): ", 1)[1].split()[0]
        assert request_id.lower() in framed.lower(), framed
        time.sleep(2)
        assert transcript.read_bytes() == first, "another turn reached the GUI recipient"
        assert pane_input.read_bytes() == b"", "mesh send typed into the GUI terminal"
        viewer_app_peer = os.environ.get("TERMMESH_PEER_SERVER_PATH", "").strip()
        assert viewer_app_peer.endswith("-app-peer.sock"), viewer_app_peer
        viewer_daemon_log = Path("/tmp") / (Path(viewer_app_peer).name[:-len("-app-peer.sock")] + ".log")
        check_reply_round_trip(cleanup, viewer, gui, host, target, fixture_root, team, agent, transcript,
                               cli, env, viewer_fingerprint, viewer_app_peer, viewer_daemon_log)
        check_send_after_daemon_restart(viewer, host, target, fixture_root, team, agent, transcript)
        print(f"PASS: viewer mesh send via daemon owner {daemon_socket} reached the GUI team agent "
              f"as one verified turn ({receipt['state']}, reply_slot={receipt.get('reply_slot')}); "
              "zero pane bytes")
    return 0


def restart_fixture_daemon(target: str, fixture_root: Path) -> None:
    """Restart the GUI host's daemon the way the runner's repair phase does."""
    root = str(fixture_root)
    engine = os.environ.get("TERMMESH_PEER_SCREEN_ENGINE", "")
    script = (
        f"root={root!r}; old=$(cat \"$root/pid\"); kill \"$old\" 2>/dev/null || true; "
        "for _ in $(seq 1 80); do kill -0 \"$old\" 2>/dev/null || break; sleep .1; done; "
        "rm -f \"$root/term-meshd-peer.sock\" \"$root/term-meshd.sock\"; "
        "env XDG_DATA_HOME=\"$root/state\" XDG_RUNTIME_DIR=\"$root/runtime\" "
        "TERMMESH_PEER_STATE_DIR=\"$root/state/peer-state\" "
        "TERMMESH_SYNC_KEYCHAIN_DIR=\"$root/state/keychain\" "
        "PATH=/tmp/term-mesh-release-relay-target/release:$HOME/.cargo/bin:$HOME/.local/bin:"
        "/usr/local/bin:/usr/bin:/bin:$PATH "
        "TERMMESH_PEER_SOCKET=\"$root/term-meshd-peer.sock\" "
        "TERMMESH_DAEMON_UNIX_PATH=\"$root/term-meshd.sock\" "
        f"TERMMESH_PEER_SCREEN_ENGINE={engine!r} "
        "nohup /tmp/term-mesh-release-relay-target/release/term-meshd "
        ">>\"$root/daemon.log\" 2>&1 & echo $! >\"$root/pid\"; "
        "for _ in $(seq 1 120); do [ -S \"$root/term-meshd-peer.sock\" ] && exit 0; sleep .25; done; "
        "tail -50 \"$root/daemon.log\" >&2; exit 1"
    )
    out = subprocess.run(["ssh", "-o", "BatchMode=yes", target, script],
                         text=True, capture_output=True, timeout=60, check=False)
    assert out.returncode == 0, ("fixture daemon did not come back", out.stdout, out.stderr)


def check_send_after_daemon_restart(viewer, host, target, fixture_root, team, agent, transcript) -> None:
    """A restarted daemon has forgotten the GUI app's route, and the viewer
    goes straight back to the daemon socket it was given. The send waits on
    the daemon until the app registers again; here a Hello on the app's peer
    socket does that, as the app's daemon reconnect does on a real Mac (the
    fixture app runs without that subscription). Before #1355 L2/L3 the app
    skipped a renewal within 30 s and the daemon failed the send at once."""
    import threading
    from peer_client import PeerClient

    restart_fixture_daemon(target, fixture_root)
    baseline = transcript.read_bytes()
    message = f"after daemon restart {uuid.uuid4().hex}"
    request_id = str(uuid.uuid4())
    outcome: dict = {}

    def send() -> None:
        try:
            outcome["receipt"] = viewer._call("team.mesh.send", {
                "team_name": team, "agent_id": agent["agent_id"], "host_key": host,
                "request_id": request_id, "text": message,
            }, timeout_s=30)
        except termmeshError as error:
            outcome["error"] = error

    sender = threading.Thread(target=send)
    sender.start()
    time.sleep(0.5)
    hello = PeerClient(str(fixture_root / "gui-peer.sock"), display_name="route-hello")
    try:
        hello.connect()
        hello.handshake()
        assert hello.host_session_host_socket, "the GUI host did not name its daemon"
    finally:
        hello.close()
    sender.join(timeout=40)
    if "error" in outcome or "receipt" not in outcome:
        dump_fixture_logs(target, fixture_root)
        raise AssertionError(f"mesh send right after the GUI host's daemon restarted failed: {outcome}")
    receipt = outcome["receipt"]
    assert receipt["state"] in {"submitted", "delivered"}, receipt
    turn = wait_for(lambda: (lambda data: data if len(data) > len(baseline) else None)(transcript.read_bytes()),
                    "turn after the daemon restart", timeout=10)
    assert message in turn[len(baseline):].decode(), turn[len(baseline):]
    print(f"PASS: a mesh send right after the GUI host's daemon restarted waited for the app's route "
          f"and reached the team agent ({request_id})")


def check_reply_round_trip(cleanup, viewer, gui, host, target, fixture_root, team, agent, transcript, cli, env,
                           viewer_fingerprint, viewer_peer, viewer_daemon_log) -> None:
    leader_team = f"mesh-leader-{uuid.uuid4().hex[:8]}"
    created = viewer.team_create(leader_team, [], leader_mode="repl")
    cleanup.callback(viewer.team_destroy, leader_team)
    surfaces = [sid for (_, sid, _) in viewer.list_surfaces(str(created["workspace_id"]))]
    assert len(surfaces) == 1, surfaces
    token = wait_for(lambda: leader_token(surfaces[0]), "viewer leader board token", timeout=20)

    # The GUI host gets a route back to the viewer: the viewer app's peer
    # socket on this Mac, reached over the same localhost SSH.
    gui._call("debug.peer.profile.set", {
        "ssh_target": target, "display_name": "viewer", "remote_socket": viewer_peer,
    })
    cleanup.callback(gui._call, "debug.peer.profile.set", {"ssh_target": target, "delete": True})
    gui.peer_host_connect(host)
    last = {}

    def route_back():
        row = next((row for row in gui.peer_host_list() if row.get("id") == host), None) or {}
        last.update(row)
        if row.get("state") == "failed":
            gui.peer_host_retry(host)
        ready = (row.get("state") == "connected" and row.get("team_host_readiness") == "ready"
                 and row.get("mesh_host_fingerprint") and os.path.normpath(row.get("remote_sock_path") or "") == os.path.normpath(viewer_peer))
        return row if ready else None

    try:
        row = wait_for(route_back, "GUI host route back to the viewer", timeout=30)
    except AssertionError as error:
        raise AssertionError(f"{error}: {last}") from error
    assert row["mesh_host_fingerprint"] == viewer_fingerprint, (row, viewer_fingerprint)

    request_id = str(uuid.uuid4())
    baseline = transcript.read_bytes()
    receipt = viewer._call("team.mesh.send", {
        "team_name": team, "agent_id": agent["agent_id"], "host_key": host,
        "request_id": request_id, "text": "Please answer with mesh-reply.", "reply_ttl_seconds": 300,
        "sender": {"kind": "leader", "team_name": leader_team, "leader_request_token": token},
    }, timeout_s=30)
    assert receipt.get("reply_offered") is True, receipt
    turn = wait_for(lambda: (lambda data: data if len(data) > len(baseline) else None)(transcript.read_bytes()),
                    "request turn at the GUI agent", timeout=10)
    assert "mesh-reply" in turn[len(baseline):].decode(), turn[len(baseline):]

    handed_before = viewer_daemon_log.read_text(errors="replace").count("mesh reply handed to the app")
    answer = f"answer {uuid.uuid4().hex}"
    replied = subprocess.run(
        [str(cli), "mesh-reply", request_id, answer],
        env={**env, "TERMMESH_AGENT_INSTANCE_ID": agent["agent_id"]},
        text=True, capture_output=True, timeout=120, check=False,
    )
    board = {}

    def answered():
        board.clear()
        board.update(viewer._call("team.leader.request.list",
                                  {"team_name": leader_team, "leader_request_token": token}) or {})
        for row in board.get("requests", []):
            if row.get("request_id") == f"mesh-reply-{request_id}":
                return row
        return None

    try:
        assert replied.returncode == 0, (replied.stdout, replied.stderr)
        row = wait_for(answered, "answer on the viewer leader board", timeout=15)
    except AssertionError:
        dump_reply_logs(target, fixture_root, replied, board)
        raise
    # The board list shows only a preview; taking the request returns its text.
    taken = viewer._call("team.leader.request.take", {
        "team_name": leader_team, "request_id": row["request_id"], "leader_request_token": token,
    }) or {}
    content = json.dumps(taken)
    assert answer in content, taken
    assert "Reply from a session on another host" in content, taken
    assert request_id in content, taken
    handed = viewer_daemon_log.read_text(errors="replace").count("mesh reply handed to the app") - handed_before
    assert handed == 1, f"the viewer daemon handed {handed} answers to the app"
    print(f"PASS: the GUI agent's answer to {request_id} reached the viewer leader board; "
          "the viewer daemon handed it to the app")


if __name__ == "__main__":
    raise SystemExit(main())
