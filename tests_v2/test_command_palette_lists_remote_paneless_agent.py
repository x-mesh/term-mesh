#!/usr/bin/env python3
"""Cmd+P lists a remote team's agent that has no pane here, with what its host says.

The fixture daemon publishes a Project whose member runs in a surface this Mac
does not relay. Cmd+P must list that member as an agent row, and the row's
label must be the host's own answer to `team.recipients`, which the daemon
gives only when asked by the Project id because the team's name differs from
it. The member has no managed input transport, so the row reads "Can't receive
messages". Without
that answer the row would still be found by name from the roster, labelled
"Agent", so the label is what this checks.
"""
from __future__ import annotations

import os
import sys
import tempfile
import time
import uuid
from contextlib import ExitStack
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from peer_client import PeerClient, pb
from termmesh import termmesh, termmeshError
from test_peer_ports_project_owner import (
    _delete_project,
    _open_tunnel,
    _required_fixture,
    _upsert_project,
)
from test_remote_project_restart_reattach import _assert_session_owner_route, _connect, _wait


TOKEN = uuid.uuid4().hex[:8]
MEMBER_NAME = f"finder{TOKEN}"
AGENT_PREFIX = "switcher.agent."
HOST_ANSWER_LABEL = "Can't receive messages"


def _visible(c, window_id: str) -> bool:
    return bool((c._call("debug.command_palette.visible", {"window_id": window_id}) or {}).get("visible"))


def _agent_row(c, window_id: str, attempt: list[int]):
    # Each query change republishes the palette's debug rows.
    attempt[0] += 1
    query = MEMBER_NAME if attempt[0] % 2 else MEMBER_NAME[:-1]
    c._call("debug.command_palette.set_query", {"window_id": window_id, "query": query})
    time.sleep(0.2)
    rows = c.command_palette_results(window_id, limit=24).get("results") or []
    return next((row for row in rows
                 if str(row.get("command_id") or "").startswith(AGENT_PREFIX)
                 and row.get("title") == MEMBER_NAME
                 and row.get("trailing_label") == HOST_ANSWER_LABEL), None)


def main() -> int:
    if os.environ.get("TERMMESH_E2E_REQUIRE_SESSION_OWNER_REDIRECT") != "1":
        print("SKIP: strict localhost Project owner fixture was not requested")
        return 0
    host, remote_dir = _required_fixture()
    project_id = f"palette-agent-{uuid.uuid4().hex}"
    with termmesh() as app, ExitStack() as cleanup:
        row = _connect(app, host)
        cleanup.callback(app.peer_host_disconnect, host)
        route = _assert_session_owner_route(row)
        directory = cleanup.enter_context(tempfile.TemporaryDirectory(prefix="tm-palette-agent-", dir="/tmp"))
        path = Path(directory) / "owner.sock"
        tunnel = _open_tunnel(host.removeprefix("ssh:"), str(route["session_owner_socket"]), path)
        cleanup.callback(tunnel.wait, 5)
        cleanup.callback(tunnel.terminate)
        client = PeerClient(str(path), display_name="palette-agent-test", capabilities=[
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
        assert client.attach_surface(leader_surface_id, timeout_s=10).accepted
        # A name other than the Project id: the daemon refuses the name, so
        # the app must ask again by the Project id.
        _upsert_project(client, pb.Team(
            name=f"Palette Team {TOKEN}",
            team_uuid=str(uuid.uuid4()).upper(),
            project_id=project_id,
            working_directory=remote_dir,
            leader_surface_id=leader_surface_id,
            leader_cli="claude",
            members=[pb.TeamMember(
                name=MEMBER_NAME,
                agent_instance_id=str(uuid.uuid4()),
                cli="codex",
                working_directory=remote_dir,
                surface_id=member_surface_id,
                surface_type="terminal",
            )],
        ))
        cleanup.callback(_delete_project, client, project_id)

        # Reconnecting reads the new Project into the host's roster now
        # rather than at the next poll.
        app.peer_host_disconnect(host)
        _connect(app, host)
        _wait(lambda: [item for item in app.debug_project_remote_presentations(host)
                       if item.get("project_id") == project_id] or None, timeout_s=25)

        app.activate_app()
        window_id = app.current_window()
        if _visible(app, window_id):
            app._call("debug.command_palette.toggle", {"window_id": window_id})
            _wait(lambda: not _visible(app, window_id), timeout_s=10)
        app.simulate_shortcut("cmd+p")
        _wait(lambda: str(app.command_palette_results(window_id).get("mode") or "") == "switcher",
              timeout_s=10)
        attempt = [0]
        found = _wait(lambda: _agent_row(app, window_id, attempt), timeout_s=30)
        if found is None:
            rows = app.command_palette_results(window_id, limit=24).get("results") or []
            raise termmeshError(f"no agent row carries the host's answer for {MEMBER_NAME}: {rows!r}")

    print(f"PASS: Cmd+P lists remote agent {MEMBER_NAME} without a pane, labelled by its host's answer")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
