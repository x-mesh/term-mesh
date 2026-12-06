#!/usr/bin/env python3
"""Prove GUI Project discovery routes to its daemon owner without provider workers."""
from __future__ import annotations

import base64
import os
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from peer_client import PeerClient, pb
from termmesh import termmesh, termmeshError
from test_remote_project_restart_reattach import _assert_session_owner_route, _connect, _wait


HOST_ENV = "TERMMESH_E2E_REMOTE_LEADER_HOST"
DIR_ENV = "TERMMESH_E2E_REMOTE_LEADER_DIR"
REQUIRED_FIXTURE_ENV = (
    "TERMMESH_E2E_REQUIRE_REMOTE_PROJECT",
    "TERMMESH_E2E_REATTACH_PHASE",
    "TERMMESH_E2E_STAGE_REMOTE_FIXTURE",
    "TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE",
    "TERMMESH_E2E_REQUIRE_SESSION_OWNER_REDIRECT",
)
PORT_CAPABILITIES = {
    "ports.control.v1",
    "ports.observe.v1",
    "ports.forward.v1",
    "ports.serve.v1",
}


def _required_fixture() -> tuple[str, str]:
    missing = [key for key in REQUIRED_FIXTURE_ENV if not os.environ.get(key, "").strip()]
    invalid = {
        "TERMMESH_E2E_REQUIRE_REMOTE_PROJECT": "1",
        "TERMMESH_E2E_REATTACH_PHASE": "full",
        "TERMMESH_E2E_STAGE_REMOTE_FIXTURE": "1",
        "TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE": "1",
        "TERMMESH_E2E_REQUIRE_SESSION_OWNER_REDIRECT": "1",
    }
    invalid = [key for key, expected in invalid.items()
               if os.environ.get(key, "").strip() != expected]
    if missing or invalid:
        raise termmeshError(
            "strict localhost Project fixture required; "
            f"missing={missing!r} invalid={invalid!r}"
        )
    host = os.environ.get(HOST_ENV, "").strip()
    remote_dir = os.environ.get(DIR_ENV, "").strip()
    target = host.removeprefix("ssh:")
    if not host.startswith("ssh:") or target not in {"localhost", "127.0.0.1"}:
        raise termmeshError(f"fixture must use the localhost SSH target: {host!r}")
    if not Path(remote_dir).is_absolute():
        raise termmeshError(f"fixture Project directory must be absolute: {remote_dir!r}")
    return host, remote_dir


def _open_tunnel(target: str, remote_socket: str, local_socket: Path) -> subprocess.Popen:
    if not remote_socket.startswith(("/tmp/term-mesh", "/private/tmp/term-mesh")):
        raise termmeshError(f"refusing non-fixture peer socket: {remote_socket!r}")
    process = subprocess.Popen(
        [
            "ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ConnectTimeout=10", "-o", "ControlMaster=no",
            "-o", "ControlPath=none", "-N", "-L",
            f"{local_socket}:{remote_socket}", target,
        ],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    deadline = time.time() + 10
    while not local_socket.exists() and time.time() < deadline:
        if process.poll() is not None:
            raise termmeshError(f"localhost SSH tunnel exited: status={process.returncode}")
        time.sleep(0.05)
    if not local_socket.exists():
        process.terminate()
        process.wait(timeout=3)
        raise termmeshError(f"localhost SSH tunnel did not create {local_socket}")
    return process


def _upsert_project(client: PeerClient, project: "pb.Team") -> None:
    request_id = uuid.uuid4().bytes
    seq = client._send(
        upsert_project_presentation_request=pb.UpsertProjectPresentationRequest(
            request_id=request_id,
            project=project,
        )
    )
    env = client._read_until(
        lambda item: item.correlation_id == seq
        and item.WhichOneof("payload") == "upsert_project_presentation_response",
        timeout_s=10,
    )
    response = env.upsert_project_presentation_response
    if bytes(response.request_id) != request_id or not response.ok:
        raise termmeshError(
            "daemon refused the exact fixture Project presentation: "
            f"ok={response.ok} code={response.error_code!r} message={response.error_message!r}"
        )


def _delete_project(client: PeerClient, project_id: str) -> None:
    request_id = uuid.uuid4().bytes
    seq = client._send(
        upsert_project_presentation_request=pb.UpsertProjectPresentationRequest(
            request_id=request_id,
            delete_project_id=project_id,
        )
    )
    env = client._read_until(
        lambda item: item.correlation_id == seq
        and item.WhichOneof("payload") == "upsert_project_presentation_response",
        timeout_s=10,
    )
    response = env.upsert_project_presentation_response
    if bytes(response.request_id) != request_id or not response.ok:
        raise termmeshError(
            "daemon refused fixture Project cleanup: "
            f"code={response.error_code!r} message={response.error_message!r}"
        )


def main() -> int:
    if os.environ.get("TERMMESH_E2E_REQUIRE_SESSION_OWNER_REDIRECT") != "1":
        print("SKIP: strict localhost Project owner fixture was not requested")
        return 0
    host, remote_dir = _required_fixture()
    target = host.removeprefix("ssh:")
    project_id = f"ports-owner-e2e-{uuid.uuid4().hex}"
    team_uuid = str(uuid.uuid4()).upper()
    surface_key = f"ports-owner-e2e-{uuid.uuid4().hex}"
    tunnel_dir = Path(tempfile.mkdtemp(prefix="tm-ports-owner-", dir="/tmp"))
    processes: list[subprocess.Popen] = []
    clients: list[PeerClient] = []
    owner_client: PeerClient | None = None
    surface_id = b""
    manifest_created = False
    try:
        with termmesh() as app:
            row = _connect(app, host)
            route = _assert_session_owner_route(row)
            gui_socket = str(route["serving_socket"])
            owner_socket = str(route["session_owner_socket"])
            gui_local = tunnel_dir / "gui.sock"
            owner_local = tunnel_dir / "owner.sock"
            processes.extend((
                _open_tunnel(target, gui_socket, gui_local),
                _open_tunnel(target, owner_socket, owner_local),
            ))

            interest = sorted(PORT_CAPABILITIES | {
                "project.presentation.v1", "surface.ensure.v1",
                "surface.terminate.v1", "surface.foreground.v1", "team.roster.v1",
            })
            gui = PeerClient(str(gui_local), display_name="ports-project-owner-proof",
                             capabilities=interest)
            owner_client = PeerClient(
                str(owner_local), display_name="ports-project-owner-proof",
                capabilities=interest,
            )
            clients.extend((gui, owner_client))
            gui.connect(timeout_s=5)
            gui.handshake(timeout_s=10)
            owner_client.connect(timeout_s=5)
            owner_client.handshake(timeout_s=10)

            gui_caps = set(gui.host_capabilities)
            owner_caps = set(owner_client.host_capabilities)
            if not (PORT_CAPABILITIES - {"ports.serve.v1"}).issubset(gui_caps):
                raise termmeshError(f"GUI peer omitted Ports capabilities: {sorted(gui_caps)!r}")
            if PORT_CAPABILITIES.intersection(owner_caps):
                raise termmeshError(
                    f"daemon session owner advertised GUI Ports capabilities: {sorted(owner_caps)!r}"
                )
            if gui.host_session_host_socket != owner_socket:
                raise termmeshError(
                    "GUI Hello owner socket differs from the exact Project route: "
                    f"hello={gui.host_session_host_socket!r} route={owner_socket!r}"
                )

            outcome = owner_client.ensure_surface(
                key=surface_key,
                cwd=remote_dir,
                executable="/bin/sh",
                args=["-c", "printf 'term-mesh owner fixture\\n'; exec sleep 600"],
                timeout_s=15,
            )
            surface_id = bytes(outcome.surface_id)
            if len(surface_id) != 16 or outcome.pid <= 0:
                raise termmeshError(f"daemon did not create the fixture PTY: {outcome!r}")
            attached = owner_client.attach_surface(surface_id, timeout_s=10)
            if not attached.accepted:
                raise termmeshError(f"daemon refused exact leader surface attach: {attached!r}")

            project = pb.Team(
                name=project_id,
                team_uuid=team_uuid,
                working_directory=remote_dir,
                leader_surface_id=surface_id,
                project_id=project_id,
            )
            _upsert_project(owner_client, project)
            manifest_created = True

            roster_request = owner_client._send(list_teams=pb.ListTeams())
            roster = owner_client._read_until(
                lambda reply: reply.correlation_id == roster_request
                and reply.WhichOneof("payload") == "team_list",
                timeout_s=10,
            ).team_list
            if not any(
                team.project_id == project_id and bytes(team.leader_surface_id) == surface_id
                for team in roster.teams
            ):
                raise termmeshError("daemon roster did not retain the published Project and leader")
            app.peer_host_disconnect(host)
            _connect(app, host)
            exact = _wait(lambda: [
                item for item in app.debug_project_remote_presentations(host)
                if item.get("project_id") == project_id
            ] or None, timeout_s=25)
            encoded_leader = base64.b64encode(surface_id).decode("ascii")
            if not exact or len(exact) != 1 or exact[0].get("leader_surface_id") != encoded_leader:
                raise termmeshError(
                    "GUI did not route the exact daemon Project presentation: "
                    f"expected={project_id!r}/{encoded_leader!r} "
                    f"actual={exact!r}"
                )

            owner_surfaces = owner_client.list_surfaces(timeout_s=10)
            matches = [item for item in owner_surfaces
                       if bytes(item.surface_id) == surface_id]
            if len(matches) != 1:
                raise termmeshError(
                    f"exact leader is missing or duplicated in daemon roster: {len(matches)}"
                )

        print(
            "PASS: GUI resolves the exact Project and its daemon accepts the leader attachment; "
            "Ports capabilities belong to the GUI endpoint"
        )
        return 0
    finally:
        if owner_client is not None:
            if surface_id:
                try:
                    owner_client.detach_surface(surface_id)
                    owner_client.list_surfaces(timeout_s=5)
                except Exception:
                    pass
            if manifest_created:
                try:
                    _delete_project(owner_client, project_id)
                except Exception:
                    pass
            if surface_id:
                try:
                    owner_client.terminate_surface(surface_id, timeout_s=10)
                except Exception:
                    pass
        for client in clients:
            client.close()
        for process in processes:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=3)
        shutil.rmtree(tunnel_dir, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
