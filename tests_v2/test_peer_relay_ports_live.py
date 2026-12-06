#!/usr/bin/env python3
"""Observe loopback listeners from an authenticated GUI-owned relay surface."""

from __future__ import annotations

import os
import http.client
from pathlib import Path
import re
import shlex
import socket
import stat
import subprocess
import time
import uuid
from typing import Iterable

from peer_client import (
    PeerClient,
    PeerClientError,
    SURFACE_AGENT_BACKGROUND_CAPABILITY,
    SURFACE_BACKGROUND_CAPABILITY,
    SURFACE_ENSURE_CAPABILITY,
    SURFACE_TERMINATE_CAPABILITY,
    WORKSPACE_DURABLE_CAPABILITY,
    WORKSPACE_LIFECYCLE_CAPABILITY,
    pb,
)
from termmesh import termmesh, termmeshError


FIXTURE_TIMEOUT_S = 35.0
POLL_INTERVAL_S = 0.2


def _require_runner() -> tuple[str, str]:
    app_bin = os.environ.get("TERMMESH_APP_BIN")
    if not app_bin or not os.path.isfile(app_bin):
        raise termmeshError("requires runner-provided TERMMESH_APP_BIN")
    state_dir = os.environ.get("TERMMESH_E2E_STATE_DIR")
    if not state_dir or not Path(state_dir).is_dir():
        raise termmeshError("requires runner-provided disposable E2E state directory")
    pid_file = os.environ.get("TERMMESH_E2E_APP_PID_FILE")
    if not pid_file:
        raise termmeshError("requires runner-provided test app PID file")
    try:
        pid = int(Path(pid_file).read_text().strip())
        if pid < 2:
            raise ValueError("invalid test app PID")
        os.kill(pid, 0)
        command = subprocess.check_output(
            ["/bin/ps", "-p", str(pid), "-o", "comm="], text=True, timeout=3
        ).strip()
        if os.path.realpath(command) != os.path.realpath(app_bin):
            raise ValueError("runner app PID does not match the candidate binary")
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        raise termmeshError(f"runner test app is unavailable: {exc}") from exc

    app_socket = os.environ.get("TERMMESH_SOCKET_PATH")
    peer_socket = os.environ.get("TERMMESH_PEER_SERVER_PATH")
    if not app_socket or not peer_socket:
        raise termmeshError(
            "requires runner-provided TERMMESH_SOCKET_PATH and TERMMESH_PEER_SERVER_PATH"
        )
    if app_socket == peer_socket:
        raise termmeshError("app control and GUI peer sockets must be distinct")
    for label, path in (("app control", app_socket), ("GUI peer", peer_socket)):
        try:
            socket_info = os.stat(path)
        except OSError as exc:
            raise termmeshError(f"runner {label} socket is unavailable: {path}: {exc}") from exc
        if not stat.S_ISSOCK(socket_info.st_mode) or socket_info.st_uid != os.getuid():
            raise termmeshError(f"runner {label} path is not a Unix socket: {path}")
        print(f"fixture {label}: path={path} inode={socket_info.st_ino} uid={socket_info.st_uid}")
    print(f"fixture app: pid={pid} binary={app_bin} state={state_dir}")
    return app_socket, peer_socket


def _wait_terminal_text(client: termmesh, surface_id: str, predicate, description: str) -> str:
    deadline = time.monotonic() + FIXTURE_TIMEOUT_S
    latest = ""
    while time.monotonic() < deadline:
        latest = client.read_terminal_text(surface_id)
        if predicate(latest):
            return latest
        time.sleep(POLL_INTERVAL_S)
    raise termmeshError(f"timed out waiting for {description}; terminal output: {latest[-1200:]!r}")


def _start_observing_ports(peer: PeerClient, workspace_id: bytes, surface_id: bytes) -> bytes:
    request_id = uuid.uuid4().bytes
    peer._send(
        ports_observe_request=pb.PortsObserveRequest(
            request_id=request_id,
            workspace_id=workspace_id,
            surface_id=surface_id,
            include_host_docker=False,
        )
    )
    return request_id


def _next_snapshot(peer: PeerClient, request_id: bytes, deadline: float):
    envelope = peer._read_until(
        lambda item: item.WhichOneof("payload") == "ports_observe_response"
        and bytes(item.ports_observe_response.request_id) == request_id,
        timeout_s=max(0.0, deadline - time.monotonic()),
    )
    response = envelope.ports_observe_response
    if bytes(response.request_id) != request_id:
        raise PeerClientError("ports.observe.v1 response request_id mismatch")
    if response.error_code:
        raise PeerClientError(
            f"ports.observe.v1 failed: {response.error_code}: {response.error_message}"
        )
    if not response.host_instance_id or not response.owner_generation:
        raise PeerClientError("ports.observe.v1 response omitted host, owner, or revision evidence")
    return response


def _check_exact_endpoints(endpoints: Iterable, workspace_id: bytes, surface_id: bytes,
                           expected_ports: set[int]) -> dict[int, bytes]:
    matching = [
        endpoint for endpoint in endpoints
        if bytes(endpoint.workspace_id) == workspace_id
        and bytes(endpoint.surface_id) == surface_id
    ]
    actual_ports = [int(endpoint.host_port) for endpoint in matching]
    if set(actual_ports) != expected_ports or len(actual_ports) != len(expected_ports):
        raise PeerClientError(
            f"expected exact listener ports {sorted(expected_ports)}, got {sorted(actual_ports)}"
        )

    ids_by_port = {}
    for endpoint in matching:
        port = int(endpoint.host_port)
        endpoint_id = bytes(endpoint.endpoint_id)
        if not endpoint_id or endpoint_id in ids_by_port.values():
            raise PeerClientError(f"missing or duplicate opaque endpoint id for port {port}")
        if endpoint.source != pb.PORT_SOURCE_TTY_LISTENER:
            raise PeerClientError(f"port {port} was not discovered as a TTY listener")
        if endpoint.address_family != pb.PORT_ADDRESS_FAMILY_IPV4:
            raise PeerClientError(f"port {port} has unexpected address family {endpoint.address_family}")
        if endpoint.bind_address != "127.0.0.1":
            raise PeerClientError(f"port {port} lacks an exact loopback bind address")
        if endpoint.availability != pb.PORT_AVAILABILITY_AVAILABLE:
            raise PeerClientError(f"port {port} is not available: {endpoint.availability}")
        ids_by_port[port] = endpoint_id
    return ids_by_port


def _request_forward(
    peer: PeerClient,
    snapshot,
    endpoint_id: bytes,
    *,
    surface_id: bytes = b"",
    readiness_lease_id: bytes = b"",
):
    request_id = uuid.uuid4().bytes
    request = pb.PortsForwardRequest(
        request_id=request_id,
        endpoint_id=endpoint_id,
        owner_generation=snapshot.owner_generation,
        revision=snapshot.revision,
    )
    if surface_id:
        request.surface_id = surface_id
    if readiness_lease_id:
        request.readiness_lease_id = readiness_lease_id
    seq = peer._send(ports_forward_request=request)
    envelope = peer._read_until(
        lambda item: item.correlation_id == seq
        and item.WhichOneof("payload") == "ports_forward_response",
        timeout_s=10.0,
    )
    response = envelope.ports_forward_response
    if bytes(response.request_id) != request_id:
        raise PeerClientError("ports.forward.v1 response request_id mismatch")
    return response


def _verify_forward_http(
    peer: PeerClient, snapshot, endpoint_id: bytes, surface_id: bytes, marker: str
) -> None:
    lease = _request_forward(peer, snapshot, endpoint_id, surface_id=surface_id)
    if not lease.ok or not re.fullmatch(r"/(?:private/)?tmp/tpf-[A-Za-z0-9]{6}/s", lease.unix_socket_path):
        raise PeerClientError(f"host did not issue a private port lease: {lease.error_code}")
    readiness_id = bytes(lease.readiness_lease_id)
    if len(readiness_id) != 16:
        raise PeerClientError("host did not issue an opaque readiness handle")

    def status():
        response = _request_forward(
            peer, snapshot, endpoint_id, surface_id=surface_id, readiness_lease_id=readiness_id,
        )
        if not response.ok or not response.HasField("readiness_reached"):
            raise PeerClientError(f"host refused readiness status: {response.error_code}")
        return response.readiness_reached

    if status():
        raise PeerClientError("host reported egress ready before a viewer stream connected")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as stream:
        stream.settimeout(10)
        stream.connect(lease.unix_socket_path)
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            if status():
                break
            time.sleep(POLL_INTERVAL_S)
        else:
            raise PeerClientError("payload-free stream did not reach the verified listener")
        stream.sendall(b"GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        response = http.client.HTTPResponse(stream)
        response.begin()
        if response.status != 200 or response.read(4096) != marker.encode("ascii"):
            raise PeerClientError("local lease did not forward the exact fixture HTTP response")


def _verify_daemon_does_not_advertise_gui_ports(gui_peer_socket: str) -> None:
    control_socket = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
    if not control_socket.endswith(".sock"):
        raise termmeshError("runner did not provide its disposable daemon control socket")
    daemon_peer_socket = control_socket.removesuffix(".sock") + "-peer.sock"
    if daemon_peer_socket == gui_peer_socket or not stat.S_ISSOCK(os.stat(daemon_peer_socket).st_mode):
        raise termmeshError("runner did not provide a distinct daemon peer socket")
    daemon = PeerClient(daemon_peer_socket, display_name="relay-ports-daemon-negative")
    try:
        daemon.connect(timeout_s=5.0)
        daemon.handshake(timeout_s=8.0)
        advertised = {"ports.observe.v1", "ports.forward.v1", "ports.serve.v1"}.intersection(
            daemon.host_capabilities
        )
        if advertised:
            raise PeerClientError(f"daemon advertised GUI-only port capabilities: {sorted(advertised)}")
    finally:
        daemon.close()


def main() -> int:
    app_socket, peer_socket = _require_runner()
    _verify_daemon_does_not_advertise_gui_ports(peer_socket)
    app = termmesh(app_socket)
    viewer_peer_id = uuid.uuid4().bytes
    peer = PeerClient(
        peer_socket,
        display_name="peer-relay-ports-live-e2e",
        capabilities=[
            WORKSPACE_LIFECYCLE_CAPABILITY,
            WORKSPACE_DURABLE_CAPABILITY,
            SURFACE_ENSURE_CAPABILITY,
            SURFACE_TERMINATE_CAPABILITY,
            SURFACE_BACKGROUND_CAPABILITY,
            SURFACE_AGENT_BACKGROUND_CAPABILITY,
            "ports.observe.v1",
            "ports.forward.v1",
            "ports.control.v1",
        ],
    )
    port_control = None
    workspace_id = None

    try:
        app.connect()
        workspace_id = app.new_workspace(select=True)
        if app.current_workspace() != workspace_id:
            raise termmeshError(f"disposable workspace was not selected: {workspace_id}")

        surface_id = app.new_surface(panel_type="terminal")
        app.focus_surface(surface_id)
        workspace_surfaces = {sid for _, sid, _ in app.list_surfaces(workspace=workspace_id)}
        if surface_id not in workspace_surfaces:
            raise termmeshError(
                f"new terminal surface {surface_id} is not in disposable workspace {workspace_id}"
            )

        marker_nonce = uuid.uuid4().hex
        marker = f"TM_RELAY_PORTS_{marker_nonce}"
        stopped_marker = f"TM_RELAY_STOPPED_{marker_nonce}"
        fixture = (
            "import http.server,threading,time\n"
            "class Handler(http.server.BaseHTTPRequestHandler):\n"
            " def do_GET(self):\n"
            f"  body=b'{marker}'\n"
            "  self.send_response(200); self.send_header('Content-Length',str(len(body))); self.end_headers(); self.wfile.write(body)\n"
            "listeners=[]\n"
            "try:\n"
            " for _ in range(2):\n"
            "  s=http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler); listeners.append(s)\n"
            "  threading.Thread(target=s.serve_forever,daemon=True).start()\n"
            f" print('{marker}='+','.join(str(s.server_port) for s in listeners),flush=True)\n"
            " while True: time.sleep(30)\n"
            "except KeyboardInterrupt:\n"
            f" print('{stopped_marker}',flush=True)\n"
            "finally:\n"
            " for s in listeners: s.server_close()\n"
        )
        fixture_path = Path(os.environ["TERMMESH_E2E_STATE_DIR"]) / f"relay-ports-{marker_nonce}.py"
        with fixture_path.open("x", encoding="utf-8") as fixture_file:
            fixture_file.write(fixture)
        app.send_surface(surface_id, f"python3 -u {shlex.quote(str(fixture_path))}\r")
        output = _wait_terminal_text(
            app,
            surface_id,
            lambda text: marker in text,
            "foreground listener marker",
        )
        match = re.search(rf"{re.escape(marker)}=(\d+),(\d+)", output)
        if not match:
            raise termmeshError(f"listener marker did not contain two numeric ports: {output[-1200:]!r}")
        expected_ports = {int(match.group(1)), int(match.group(2))}
        if len(expected_ports) != 2 or any(port < 1 or port > 65535 for port in expected_ports):
            raise termmeshError(f"listener marker contains invalid or duplicate ports: {sorted(expected_ports)}")

        peer.connect(timeout_s=5.0)
        peer.handshake(timeout_s=8.0, peer_id=viewer_peer_id)
        if not {"ports.observe.v1", "ports.forward.v1", "ports.control.v1"} <= set(peer.host_capabilities):
            raise PeerClientError(
                f"GUI host did not advertise ports.observe.v1: {peer.host_capabilities}"
            )
        surface_id_bytes = uuid.UUID(surface_id).bytes
        workspace_id_bytes = uuid.UUID(workspace_id).bytes
        discovered = {bytes(surface.surface_id) for surface in peer.list_surfaces(timeout_s=8.0)}
        if surface_id_bytes not in discovered:
            raise PeerClientError(
                f"GUI peer roster omitted exact app-owned surface {surface_id}"
            )
        unattached_request = _start_observing_ports(peer, workspace_id_bytes, surface_id_bytes)
        rejection = peer._read_until(
            lambda item: item.WhichOneof("payload") == "ports_observe_response"
            and bytes(item.ports_observe_response.request_id) == unattached_request,
            timeout_s=5.0,
        ).ports_observe_response
        if rejection.error_code != "not_attached" or rejection.endpoints:
            raise PeerClientError("host disclosed ports before the exact pane was attached")
        attached = peer.attach_surface(surface_id_bytes, timeout_s=8.0)
        nonce = bytes(attached.ports_control_nonce)
        if len(nonce) != 32:
            raise PeerClientError("exact pane attach did not issue a ports-control nonce")
        unrelated = PeerClient(peer_socket, capabilities=peer.capabilities)
        try:
            unrelated.connect()
            unrelated.handshake()
            if unrelated.pair_ports_control(nonce).accepted:
                raise PeerClientError("different peer redeemed the primary attachment's nonce")
        finally:
            unrelated.close()
        port_control = PeerClient(peer_socket, capabilities=peer.capabilities)
        port_control.connect()
        port_control.handshake(peer_id=viewer_peer_id)
        scope = port_control.pair_ports_control(nonce)
        if not scope.accepted or bytes(scope.surface_id) != surface_id_bytes:
            raise PeerClientError(f"secondary control did not bind the exact pane: {scope.reason}")

        request_id = _start_observing_ports(port_control, workspace_id_bytes, surface_id_bytes)
        deadline = time.monotonic() + FIXTURE_TIMEOUT_S
        while time.monotonic() < deadline:
            first = _next_snapshot(port_control, request_id, deadline)
            observed_ports = {int(endpoint.host_port) for endpoint in first.endpoints}
            if first.availability == pb.PORT_AVAILABILITY_AVAILABLE and expected_ports <= observed_ports:
                break
        else:
            raise PeerClientError("ports.observe.v1 did not discover both foreground listeners")
        endpoint_ids = _check_exact_endpoints(
            first.endpoints, workspace_id_bytes, surface_id_bytes, expected_ports
        )
        endpoint_id = endpoint_ids[min(expected_ports)]
        _verify_forward_http(port_control, first, endpoint_id, surface_id_bytes, marker)

        app.send_key_surface(surface_id, "ctrl-c")
        _wait_terminal_text(
            app,
            surface_id,
            lambda text: stopped_marker in text,
            "listener process Ctrl+C cleanup marker",
        )

        deadline = time.monotonic() + FIXTURE_TIMEOUT_S
        latest = None
        while time.monotonic() < deadline:
            latest = _next_snapshot(port_control, request_id, deadline)
            if latest.revision <= first.revision or latest.availability != pb.PORT_AVAILABILITY_AVAILABLE:
                continue
            exact_scope = [
                endpoint for endpoint in latest.endpoints
                if bytes(endpoint.workspace_id) == workspace_id_bytes
                and bytes(endpoint.surface_id) == surface_id_bytes
            ]
            remaining_ids = {bytes(endpoint.endpoint_id) for endpoint in exact_scope}
            remaining_ports = {int(endpoint.host_port) for endpoint in exact_scope}
            if not (set(endpoint_ids.values()) & remaining_ids) and not (expected_ports & remaining_ports):
                break
        else:
            raise PeerClientError("ports.observe.v1 did not remove listener endpoints after Ctrl+C")
        if latest.revision <= first.revision:
            raise PeerClientError(
                f"inventory revision did not advance after listener removal: "
                f"before={first.revision}, after={latest.revision}"
            )
        if _request_forward(port_control, first, endpoint_id, surface_id=surface_id_bytes).ok:
            raise PeerClientError("host granted a forward lease for a closed listener")
        pty_marker = f"TM_PTY_SURVIVED_{uuid.uuid4().hex}"
        split_at = len(pty_marker) // 2
        peer._send(input=pb.Input(
            surface_id=surface_id_bytes,
            keys=f"printf '%s%s\\n' '{pty_marker[:split_at]}' '{pty_marker[split_at:]}'\r".encode(),
        ))
        _wait_terminal_text(app, surface_id, lambda text: pty_marker in text, "PTY after Ports operations")
        peer.detach_surface(surface_id_bytes)
        drain_deadline = time.monotonic() + 5
        while time.monotonic() < drain_deadline:
            try:
                port_control._recv_envelope(drain_deadline - time.monotonic())
            except PeerClientError as exc:
                if str(exc) != "peer connection closed":
                    raise
                break
        else:
            raise PeerClientError("Ports control survived detaching its source pane")
        peer.ping(timeout_s=5.0)

    finally:
        if port_control is not None:
            port_control.close()
        peer.close()
        if workspace_id is not None:
            app.close_workspace(workspace_id)
        app.close()

    print("PASS: GUI relay discovers two loopback ports, forwards HTTP, and rejects the closed listener")
    print("PASS: the distinct daemon peer does not advertise GUI port capabilities")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
