#!/usr/bin/env python3
"""Route through a registered peer daemon and verify its receipt and input."""
from __future__ import annotations

import json
import socket
import tempfile
import time
import uuid
from contextlib import ExitStack
from pathlib import Path

from peer_client import PeerClient, TermMeshDaemon
from termmesh import termmesh
from test_mesh_send_no_pane_input import start_raw_recorder


def fixture_rpc(path, method, params):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.settimeout(15)
        connection.connect(str(path))
        line = json.dumps({"id": 1, "method": method, "params": params})
        connection.sendall((line + "\n").encode())
        with connection.makefile("rb") as response:
            envelope = json.loads(response.readline())
    assert not envelope.get("error"), (method, envelope)
    return envelope["result"]


def wait_for(read, label, timeout=20):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = read()
        if value:
            return value
        time.sleep(0.1)
    raise AssertionError(f"timed out waiting for {label}")


def main() -> int:
    team = f"mesh-peer-{uuid.uuid4().hex[:8]}"
    with ExitStack() as cleanup:
        root = Path(cleanup.enter_context(tempfile.TemporaryDirectory(prefix="mesh-peer-")))
        daemon = cleanup.enter_context(TermMeshDaemon())
        recorder = root / "claude"
        recorder.write_text("#!/bin/sh\nexec /bin/cat >> transcript\n")
        recorder.chmod(0o700)
        fixture_rpc(daemon.daemon_socket_path, "headless.create_team", {
            "team_name": team,
            "working_directory": str(root),
            "agents": [{"name": "receiver", "cli": "claude", "cli_path": str(recorder)}],
        })
        cleanup.callback(fixture_rpc, daemon.daemon_socket_path, "headless.destroy_team", {"team_name": team})

        with PeerClient(str(daemon.peer_socket_path), display_name="mesh-peer-fixture") as peer:
            peer.handshake()
            assert "team.mesh_send.v1" in peer.host_capabilities, peer.host_capabilities
            result = peer.team_call("team.recipients", {"team_name": team})
            assert result.ok, result.error_message
            [recipient] = json.loads(result.result_json)["recipients"]
            assert recipient["can_receive"], recipient

        app = cleanup.enter_context(termmesh())
        pane_input = root / "pane-input"
        observer = start_raw_recorder(app, cleanup, pane_input)
        opened = app.peer_open_remote_pane(str(daemon.peer_socket_path))
        assert opened.get("started"), opened
        relay = wait_for(lambda: app.peer_pane_status().get("last_open_result"), "fixture pane")
        assert relay.get("ok"), relay
        cleanup.callback(app.close_surface, relay["panel_id"])

        def registered_host():
            for host in app.peer_host_list():
                path = host.get("active_sock_path")
                if (path and Path(path).resolve() == daemon.peer_socket_path.resolve()
                        and host.get("state") == "connected" and "session_host_socket" in host):
                    return host
            return None

        host = wait_for(registered_host, "fixture host key")
        assert host["id"], host
        app.focus_surface(observer)
        assert pane_input.read_bytes() == b"", "unexpected setup input"

        message = f"mesh peer delivery {uuid.uuid4().hex}"
        request_id = str(uuid.uuid4())
        receipt = app._call("team.mesh.send", {
            "team_name": recipient["team_name"], "agent_id": recipient["agent_id"],
            "host_key": host["id"], "request_id": request_id, "text": message,
        })
        assert receipt["state"] in {"submitted", "delivered"}, receipt
        assert receipt["request_id"] == request_id and receipt["agent_id"] == recipient["agent_id"], receipt

        transcript = root / "transcript"
        def recorded_turn():
            if transcript.exists():
                data = transcript.read_bytes()
                if data.endswith(b"\n"):
                    return data
            return None

        first = wait_for(recorded_turn, "recipient transcript", timeout=10)
        [record] = [json.loads(line) for line in first.splitlines()]
        framed = record["message"]["content"]
        assert record["type"] == "user" and framed.startswith("[term-mesh]"), record
        assert f"\n{message}\n--- end message " in framed, record
        time.sleep(2)
        assert transcript.read_bytes() == first, "another turn reached the recipient"
        assert pane_input.read_bytes() == b"", "mesh send reached the recorder pane"
    print("PASS: remote mesh receipt preserved the request ID, one turn arrived, and pane input stayed empty")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
