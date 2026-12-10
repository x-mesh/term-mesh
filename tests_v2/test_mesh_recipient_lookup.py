#!/usr/bin/env python3
"""Query the exact Project on its daemon owner without a provider or a send."""
from __future__ import annotations

import json
import os
import tempfile
import uuid
from pathlib import Path

from peer_client import PeerClient, pb
from termmesh import termmesh
from test_peer_ports_project_owner import (
    _delete_project,
    _open_tunnel,
    _required_fixture,
    _upsert_project,
)
from test_remote_project_restart_reattach import _assert_session_owner_route, _connect


def main() -> int:
    if os.environ.get("TERMMESH_E2E_REQUIRE_SESSION_OWNER_REDIRECT") != "1":
        print("SKIP: strict localhost Project owner fixture was not requested")
        return 0
    host, remote_dir = _required_fixture()
    project_id = f"recipient-lookup-{uuid.uuid4().hex}"
    with termmesh() as app:
        route = _assert_session_owner_route(_connect(app, host))
    with tempfile.TemporaryDirectory(prefix="tm-mesh-lookup-", dir="/tmp") as directory:
        path = Path(directory) / "owner.sock"
        tunnel = _open_tunnel(
            host.removeprefix("ssh:"), str(route["session_owner_socket"]), path
        )
        client = PeerClient(str(path), display_name="mesh-recipient-test", capabilities=[
            "project.presentation.v1", "surface.ensure.v1", "surface.terminate.v1",
        ])
        surface_id = b""
        published = False
        try:
            client.connect(timeout_s=5)
            client.handshake(timeout_s=10)
            surface = client.ensure_surface(
                key=project_id, cwd=remote_dir, executable="/bin/sh",
                args=["-c", "exec sleep 600"], timeout_s=15,
            )
            surface_id = bytes(surface.surface_id)
            assert client.attach_surface(surface_id, timeout_s=10).accepted
            _upsert_project(client, pb.Team(
                name=project_id,
                team_uuid=str(uuid.uuid4()).upper(),
                project_id=project_id,
                working_directory=remote_dir,
                leader_surface_id=surface_id,
                leader_cli="claude",
            ))
            published = True

            reply = client.team_call("team.recipients", {"project_id": project_id})
            assert reply.ok, reply.error_message
            rows = json.loads(reply.result_json)["recipients"]
            assert len(rows) == 1, rows
            assert rows[0]["agent_id"] == surface_id.hex(), rows
            assert rows[0]["host"] and rows[0]["team_name"] == project_id, rows
            assert rows[0]["provider"] == "claude", rows
            assert rows[0]["can_receive"] is False, rows
            assert rows[0]["unavailable_reason"] == "no_managed_input_transport", rows
            assert not client.team_call("team.recipients", {
                "project_id": project_id, "team_name": project_id,
            }).ok
        finally:
            try:
                if published:
                    _delete_project(client, project_id)
            finally:
                try:
                    if surface_id:
                        client.terminate_surface(surface_id, timeout_s=10)
                finally:
                    client.close()
                    tunnel.terminate()
                    tunnel.wait(timeout=5)
    print("PASS: owning daemon reports the exact Project and a pane-only recipient")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
