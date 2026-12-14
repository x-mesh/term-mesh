#!/usr/bin/env python3
"""Send a mesh turn directly to the staged GUI peer's async dispatcher."""
from __future__ import annotations

import json
import os
import plistlib
import subprocess
import tempfile
import time
import uuid
from contextlib import ExitStack
from pathlib import Path

from peer_client import PeerClient
from termmesh import termmesh
from test_mesh_send_no_pane_input import start_raw_recorder
from test_mesh_send_remote_route import wait_for
from test_peer_ports_project_owner import _open_tunnel, _required_fixture
from test_remote_project_restart_reattach import _assert_session_owner_route, _connect
from test_team_send_native_return_skip import FAKE_CODEX


def stop_tunnel(process):
    process.terminate()
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=5)


def fixture_default(cleanup, domain, name, kind, value):
    previous = subprocess.run(["defaults", "read", domain, name], capture_output=True, text=True)
    if previous.returncode == 0:
        cleanup.callback(
            subprocess.run, ["defaults", "write", domain, name, kind, previous.stdout.strip()],
            check=True,
        )
    else:
        cleanup.callback(
            subprocess.run, ["defaults", "delete", domain, name],
            check=False, capture_output=True,
        )
    subprocess.run(["defaults", "write", domain, name, kind, value], check=True)


def main() -> int:
    if os.environ.get("TERMMESH_E2E_REQUIRE_SESSION_OWNER_REDIRECT") != "1":
        print("SKIP: strict localhost Project owner fixture was not requested")
        return 0
    host, _ = _required_fixture()
    target = host.removeprefix("ssh:")
    team = f"mesh-gui-{uuid.uuid4().hex[:8]}"
    with ExitStack() as cleanup:
        viewer = cleanup.enter_context(termmesh())
        route = _assert_session_owner_route(_connect(viewer, host))
        gui_socket = str(route["serving_socket"])
        daemon_socket = str(route["session_owner_socket"])
        assert gui_socket != daemon_socket, route

        # Localhost is required by _required_fixture, so the staged app and
        # receiver can share this test process's fixture files.
        fixture_root = Path(gui_socket).parent
        with (fixture_root / "gui.app/Contents/Info.plist").open("rb") as file:
            domain = plistlib.load(file)["CFBundleIdentifier"]
        assert domain.startswith("com.termmesh.e2e.release."), domain
        work = Path(cleanup.enter_context(tempfile.TemporaryDirectory(prefix="tm-mesh-gui-", dir="/tmp")))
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

        gui_peer_sock, daemon_peer_sock, gui_control_sock = (work / f"{name}.sock"
            for name in ("gui", "owner", "ctl"))
        for remote, local in (
            (gui_socket, gui_peer_sock),
            (daemon_socket, daemon_peer_sock),
            (str(fixture_root / "gui-control.sock"), gui_control_sock),
        ):
            cleanup.callback(stop_tunnel, _open_tunnel(target, remote, local))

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

        # Distinguish the endpoints without sending anything to the daemon.
        with PeerClient(str(daemon_peer_sock), display_name="mesh-owner-probe") as owner:
            owner.handshake()
            owner_reply = owner.team_call("team.recipients", {"team_name": team})
            if owner_reply.ok:
                owner_rows = json.loads(owner_reply.result_json)["recipients"]
                assert all(row["agent_id"] != agent["agent_id"] for row in owner_rows), owner_rows
            else:
                assert (
                    owner_reply.error_code == "recipient_lookup_failed"
                    and owner_reply.error_message == f"team not found: {team}"
                ), (owner_reply.error_code, owner_reply.error_message)

        pane_input = work / "pane-input"
        observer = start_raw_recorder(gui, cleanup, pane_input)
        gui.focus_surface(observer)
        assert pane_input.read_bytes() == b""
        baseline = transcript.read_bytes() if transcript.exists() else b""
        message = f"GUI mesh delivery {uuid.uuid4().hex}"
        request_id = str(uuid.uuid4())
        with PeerClient(str(gui_peer_sock), display_name="mesh-gui-sender") as peer:
            peer.handshake()
            assert "team.mesh_send.v1" in peer.host_capabilities, peer.host_capabilities
            assert peer.host_session_host_socket == daemon_socket, (
                peer.host_session_host_socket, daemon_socket,
            )
            # Address the serving GUI socket itself, before the advertised redirect.
            response = peer.team_call("team.send", {
                "delivery_mode": "mesh", "team_name": agent["team_name"],
                "agent_id": agent["agent_id"], "request_id": request_id, "text": message,
            }, timeout_s=20)
        assert response.ok, (response.error_code, response.error_message)
        receipt = json.loads(response.result_json)
        assert receipt["state"] in {"submitted", "delivered"}, receipt
        assert receipt["request_id"] == request_id and receipt["agent_id"] == agent["agent_id"], receipt
        assert receipt["return_required"] is False, receipt

        def recorded_turn():
            data = transcript.read_bytes() if transcript.exists() else b""
            return data if len(data) > len(baseline) and data.endswith(b"\n") else None

        first = wait_for(recorded_turn, "GUI native receiver transcript", timeout=10)
        [turn] = [json.loads(line) for line in first[len(baseline):].splitlines()]
        [framed] = [item["text"] for item in turn if item["type"] == "text"]
        assert framed.startswith("[term-mesh]") and f"\n{message}\n--- end message " in framed, turn
        time.sleep(2)
        assert transcript.read_bytes() == first, "another turn reached the GUI recipient"
        assert pane_input.read_bytes() == b"", "mesh send typed into the GUI terminal"
        print(f"PASS: GUI endpoint {gui_socket} returned {receipt['state']} for {request_id}; "
              f"daemon owner {daemon_socket} had no matching agent; one turn, zero pane bytes")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
