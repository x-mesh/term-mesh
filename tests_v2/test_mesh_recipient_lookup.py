#!/usr/bin/env python3
"""Query the exact Project on its daemon owner without a provider or a send."""
from __future__ import annotations

import json
import os
import subprocess
import tempfile
import uuid
from contextlib import ExitStack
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
    with termmesh() as app, ExitStack() as cleanup:
        row = _connect(app, host)
        cleanup.callback(app.peer_host_disconnect, host)
        route = _assert_session_owner_route(row)
        directory = cleanup.enter_context(
            tempfile.TemporaryDirectory(prefix="tm-mesh-lookup-", dir="/tmp")
        )
        path = Path(directory) / "owner.sock"
        tunnel = _open_tunnel(
            host.removeprefix("ssh:"), str(route["session_owner_socket"]), path
        )

        def stop_tunnel():
            tunnel.terminate()
            try:
                tunnel.wait(timeout=5)
            except subprocess.TimeoutExpired:
                tunnel.kill()
                tunnel.wait(timeout=5)

        cleanup.callback(stop_tunnel)
        client = PeerClient(str(path), display_name="mesh-recipient-test", capabilities=[
            "project.presentation.v1", "surface.ensure.v1", "surface.terminate.v1",
        ])
        cleanup.callback(client.close)
        client.connect(timeout_s=5)
        client.handshake(timeout_s=10)

        surfaces = []
        for key in (project_id, f"{project_id}-member"):
            surface = client.ensure_surface(
                key=key, cwd=remote_dir, executable="/bin/sh",
                args=["-c", "exec sleep 600"], timeout_s=15,
            )
            surface_id = bytes(surface.surface_id)
            cleanup.callback(client.terminate_surface, surface_id, timeout_s=10)
            surfaces.append(surface_id)
        leader_surface_id, member_surface_id = surfaces
        member_id = str(uuid.uuid4())
        assert client.attach_surface(leader_surface_id, timeout_s=10).accepted
        _upsert_project(client, pb.Team(
            name=project_id,
            team_uuid=str(uuid.uuid4()).upper(),
            project_id=project_id,
            working_directory=remote_dir,
            leader_surface_id=leader_surface_id,
            leader_cli="claude",
            members=[pb.TeamMember(
                name="leader",
                agent_instance_id=member_id,
                cli="codex",
                working_directory=remote_dir,
                surface_id=member_surface_id,
                surface_type="terminal",
            )],
        ))
        cleanup.callback(_delete_project, client, project_id)

        reply = client.team_call("team.recipients", {"project_id": project_id})
        assert reply.ok, reply.error_message
        rows = json.loads(reply.result_json)["recipients"]
        assert len(rows) == 2, rows
        by_role = {row["role"]: row for row in rows}
        leader, member = by_role["leader"], by_role["member"]
        assert leader["agent_id"] == leader_surface_id.hex(), leader
        assert leader["provider"] == "claude", leader
        assert member["agent_id"] == member_id, member
        assert member["agent_name"] == "leader" and member["provider"] == "codex", member
        for row in rows:
            assert row["host"] and row["host_key"] is None, row
            assert row["team_name"] == project_id, row
            assert row["can_receive"] is False, row
            assert row["unavailable_reason"] == "no_managed_input_transport", row
        assert not client.team_call("team.recipients", {
            "project_id": project_id, "team_name": project_id,
        }).ok
    print("PASS: owning daemon reports the exact Project and a pane-only recipient")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
