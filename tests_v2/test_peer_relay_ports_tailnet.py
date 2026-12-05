#!/usr/bin/env python3
"""Exercise Docker discovery and Tailnet Serve from an isolated Studio app."""

from __future__ import annotations

import http.client
import os
from pathlib import Path
import re
import shlex
import socket
import stat
import subprocess
import time
import uuid
from urllib.parse import urlsplit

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
from test_peer_relay_ports_live import (
    FIXTURE_TIMEOUT_S,
    POLL_INTERVAL_S,
    _check_exact_endpoints,
    _next_snapshot,
    _require_runner,
    _wait_terminal_text,
)


SSH_HOST = "mac-studio-t"
DOCKER = "/usr/local/bin/docker"
DOCKER_SOCKET = "unix:///var/run/docker.sock"
IMAGE = "python:3.13-alpine"
SERVE_CAPABILITY = "ports.serve.v1"


def _studio_root() -> Path:
    if os.environ.get("TERMMESH_RELAY_PORTS_LIVE_STUDIO") != "1":
        raise termmeshError("requires TERMMESH_RELAY_PORTS_LIVE_STUDIO=1")
    raw_root = os.environ.get("TERMMESH_RELAY_PORTS_STUDIO_ROOT", "")
    if not raw_root:
        raise termmeshError("requires TERMMESH_RELAY_PORTS_STUDIO_ROOT")
    root = Path(raw_root)
    if root.parent != Path("/private/tmp") or not root.name.startswith("term-mesh-serve-e2e."):
        raise termmeshError(
            "refusing non-disposable Studio root; expected /private/tmp/term-mesh-serve-e2e.*"
        )
    if root.name in {"term-mesh-serve-e2e", "term-mesh-serve-e2e.production"}:
        raise termmeshError("refusing a fixed or production Studio root")
    root.mkdir(mode=0o700, parents=False, exist_ok=True)
    if root.resolve() != root:
        raise termmeshError("refusing a symlinked Studio root")
    return root


def _ssh(command: list[str], *, timeout_s: float = 20.0) -> str:
    completed = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=10", SSH_HOST, shlex.join(command)],
        check=False,
        capture_output=True,
        text=True,
        timeout=timeout_s,
    )
    if completed.returncode:
        raise termmeshError(
            f"Studio command failed ({completed.returncode}): {completed.stderr[-1200:]}"
        )
    return completed.stdout.strip()


def _remote_gui_sockets(root: Path) -> tuple[str, str]:
    control = str(root / "gui-control.sock")
    peer = str(root / "gui-peer.sock")
    script = (
        "import os,stat,sys; control,peer=sys.argv[1:]; "
        "assert os.path.realpath(control)=="
        "'/private/tmp/term-mesh-debug-relay-tailnet-live.sock'; "
        "assert not os.path.islink(peer); "
        "assert all(stat.S_ISSOCK(os.stat(p).st_mode) for p in (control,peer))"
    )
    _ssh(["python3", "-c", script, control, peer])
    return control, peer


def _docker_command(*args: str) -> list[str]:
    return [DOCKER, "--host", DOCKER_SOCKET, *args]


def _docker_run(container_name: str) -> tuple[str, int]:
    container_id = _ssh(
        _docker_command(
            "run", "-d", "--pull", "never", "--name", container_name,
            "-p", "127.0.0.1::8080/tcp", IMAGE,
            "python", "-m", "http.server", "8080", "--bind", "0.0.0.0",
        )
    )
    try:
        published = _ssh(_docker_command("port", container_id, "8080/tcp"))
        if not published.startswith("127.0.0.1:"):
            raise termmeshError(f"Docker fixture was not published on IPv4 loopback: {published!r}")
        port = int(published.rsplit(":", 1)[1])
        if not 1 <= port <= 65535:
            raise termmeshError(f"Docker returned an invalid published port: {port}")
        return container_id, port
    except Exception:
        _ssh(_docker_command("rm", "-f", container_id))
        raise


def _docker_running(container_id: str) -> bool:
    result = _ssh(_docker_command("inspect", "--format", "{{.State.Running}}", container_id))
    return result == "true"


def _start_observing(peer: PeerClient, workspace_id: bytes, surface_id: bytes) -> bytes:
    request_id = uuid.uuid4().bytes
    peer._send(
        ports_observe_request=pb.PortsObserveRequest(
            request_id=request_id,
            workspace_id=workspace_id,
            surface_id=surface_id,
            include_host_docker=True,
        )
    )
    return request_id


def _request_serve(
    peer: PeerClient, snapshot, endpoint_id: bytes, *,
    revoke_share_id: bytes = b"", idempotency_key: bytes | None = None,
):
    request_id = uuid.uuid4().bytes
    seq = peer._send(
        ports_serve_request=pb.PortsServeRequest(
            request_id=request_id,
            endpoint_id=endpoint_id,
            owner_generation=snapshot.owner_generation,
            revision=snapshot.revision,
            idempotency_key=idempotency_key if idempotency_key is not None else uuid.uuid4().bytes,
            confirm=True,
            revoke_share_id=revoke_share_id,
        )
    )
    envelope = peer._read_until(
        lambda item: item.correlation_id == seq
        and item.WhichOneof("payload") == "ports_serve_response",
        timeout_s=20.0,
    )
    response = envelope.ports_serve_response
    if bytes(response.request_id) != request_id:
        raise PeerClientError("ports.serve.v1 response request_id mismatch")
    return response


def _tailnet_address(address: str, expected_port: int) -> tuple[str, int]:
    parsed = urlsplit(address if "://" in address else f"tcp://{address}")
    host = (parsed.hostname or "").rstrip(".").lower()
    port = parsed.port
    if not host or port != expected_port:
        raise PeerClientError(
            f"Tailnet address did not preserve the owned endpoint port {expected_port}: {address!r}"
        )
    if not host.startswith(f"{SSH_HOST}."):
        raise PeerClientError(f"Serve address is not the expected Studio DNS name: {host!r}")
    if not host.endswith(".ts.net"):
        raise PeerClientError(f"Serve address is not a Tailnet DNS name: {host!r}")
    return host, port


def _http_body(host: str, port: int, timeout_s: float = 12.0) -> bytes:
    connection = http.client.HTTPConnection(host, port, timeout=timeout_s)
    try:
        connection.request("GET", "/", headers={"Connection": "close"})
        response = connection.getresponse()
        body = response.read(4096)
        if response.status != 200:
            raise PeerClientError(f"Tailnet Serve returned HTTP {response.status}")
        return body
    finally:
        connection.close()


def _studio_http_body(port: int) -> bytes:
    script = (
        "import urllib.request,sys; "
        "print(urllib.request.urlopen('http://127.0.0.1:'+sys.argv[1],timeout=5).read().decode())"
    )
    return _ssh(["python3", "-c", script, str(port)]).encode("ascii")


def _wait_blocked(host: str, port: int, timeout_s: float = FIXTURE_TIMEOUT_S) -> None:
    deadline = time.monotonic() + timeout_s
    latest = ""
    failures = 0
    while time.monotonic() < deadline:
        try:
            with socket.create_connection((host, port), timeout=2.0):
                latest = "connection still succeeded"
                failures = 0
        except OSError as exc:
            latest = str(exc)
            failures += 1
            if failures >= 3:
                return
        time.sleep(POLL_INTERVAL_S)
    raise PeerClientError(f"revoked Tailnet TCP address remained reachable: {latest}")


def main() -> int:
    if os.environ.get("TERMMESH_RELAY_PORTS_LIVE_STUDIO") != "1":
        print("SKIP: isolated Studio live Tailnet fixture was not requested")
        return 0
    _require_runner()
    root = _studio_root()
    remote_control, remote_peer = _remote_gui_sockets(root)
    control_forward = root / "gui-control.sock"
    peer_forward = root / "gui-peer.sock"
    for path in (control_forward, peer_forward):
        if path.exists() or path.is_symlink():
            raise termmeshError(f"refusing to replace existing forward path: {path}")

    tunnel = subprocess.Popen(
        [
            "ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
            "-o", "ExitOnForwardFailure=yes", "-o", "StreamLocalBindMask=0177",
            "-o", "ConnectTimeout=10", "-N",
            "-L", f"{control_forward}:{remote_control}",
            "-L", f"{peer_forward}:{remote_peer}",
            SSH_HOST,
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
    )
    app = None
    peer = None
    port_control = None
    workspace_id = None
    surface_id = None
    container_id = None
    share_id = b""
    share_endpoint_id = b""
    latest_snapshot = None
    try:
        deadline = time.monotonic() + 15.0
        while time.monotonic() < deadline:
            if tunnel.poll() is not None:
                stderr = tunnel.stderr.read() if tunnel.stderr else ""
                raise termmeshError(f"Studio SSH forwards exited early: {stderr[-1200:]}")
            if control_forward.exists() and peer_forward.exists():
                break
            time.sleep(0.1)
        else:
            raise termmeshError("Studio SSH Unix socket forwards did not become ready")

        app = termmesh(str(control_forward))
        peer = PeerClient(
            str(peer_forward),
            display_name="peer-relay-ports-tailnet-e2e",
            capabilities=[
                WORKSPACE_LIFECYCLE_CAPABILITY,
                WORKSPACE_DURABLE_CAPABILITY,
                SURFACE_ENSURE_CAPABILITY,
                SURFACE_TERMINATE_CAPABILITY,
                SURFACE_BACKGROUND_CAPABILITY,
                SURFACE_AGENT_BACKGROUND_CAPABILITY,
                "ports.observe.v1",
                "ports.control.v1",
                SERVE_CAPABILITY,
            ],
        )
        app.connect()
        workspace_id = app.new_workspace(select=True)
        if app.current_workspace() != workspace_id:
            raise termmeshError(f"Studio disposable workspace was not selected: {workspace_id}")
        surface_id = app.new_surface(panel_type="terminal")
        app.focus_surface(surface_id)
        if surface_id not in {sid for _, sid, _ in app.list_surfaces(workspace=workspace_id)}:
            raise termmeshError(f"Studio pane is outside its disposable workspace: {surface_id}")

        marker = f"TM_TAILNET_PORTS_{uuid.uuid4().hex}"
        stopped_marker = f"TM_TAILNET_STOPPED_{uuid.uuid4().hex}"
        fixture_code = (
            "import http.server,time\n"
            "class H(http.server.BaseHTTPRequestHandler):\n"
            " def do_GET(self):\n"
            f"  body=b'{marker}'\n"
            "  self.send_response(200); self.send_header('Content-Length',str(len(body))); self.end_headers(); self.wfile.write(body)\n"
            "  self.wfile.flush()\n"
            " def log_message(self,*args): pass\n"
            "s=http.server.ThreadingHTTPServer(('127.0.0.1',0),H)\n"
            f"print('{marker}='+str(s.server_port),flush=True)\n"
            "try: s.serve_forever()\n"
            "except KeyboardInterrupt: pass\n"
            f"finally: s.server_close(); print('{stopped_marker}',flush=True)\n"
        )
        compile(fixture_code, "<studio-listener>", "exec")
        fixture_path = root / f"{marker}.py"
        _ssh([
            "python3", "-c",
            "import sys; f=open(sys.argv[1], 'x'); f.write(sys.argv[2]); f.close()",
            str(fixture_path), fixture_code,
        ])
        app.send_surface(surface_id, f"python3 -u {shlex.quote(str(fixture_path))}\r")
        marker_pattern = re.compile(rf"{re.escape(marker)}=(\d+)")
        output = _wait_terminal_text(app, surface_id, marker_pattern.search, "Studio listener marker")
        match = marker_pattern.search(output)
        if not match:
            raise termmeshError(f"Studio listener marker omitted its port: {output[-1000:]!r}")
        pane_port = int(match.group(1))

        peer.connect(timeout_s=8.0)
        viewer_peer_id = uuid.uuid4().bytes
        peer.handshake(timeout_s=10.0, peer_id=viewer_peer_id)
        if not {"ports.observe.v1", "ports.control.v1", SERVE_CAPABILITY} <= set(peer.host_capabilities):
            raise PeerClientError(f"Studio GUI host lacks live port capabilities: {peer.host_capabilities}")
        workspace_bytes = uuid.UUID(workspace_id).bytes
        surface_bytes = uuid.UUID(surface_id).bytes
        listed_surfaces = {bytes(item.surface_id) for item in peer.list_surfaces(timeout_s=8.0)}
        if surface_bytes not in listed_surfaces:
            raise PeerClientError(f"Studio GUI roster omitted exact pane {surface_id}")
        attached = peer.attach_surface(surface_bytes, timeout_s=8.0)
        port_control = PeerClient(str(peer_forward), capabilities=peer.capabilities)
        port_control.connect(timeout_s=8.0)
        port_control.handshake(timeout_s=10.0, peer_id=viewer_peer_id)
        scope = port_control.pair_ports_control(bytes(attached.ports_control_nonce))
        if not scope.accepted or bytes(scope.surface_id) != surface_bytes:
            raise PeerClientError(f"ports-only connection did not bind the Studio pane: {scope.reason}")

        container_name = f"term-mesh-tailnet-e2e-{uuid.uuid4().hex[:12]}"
        container_id, docker_port = _docker_run(container_name)
        observe_id = _start_observing(port_control, workspace_bytes, surface_bytes)
        deadline = time.monotonic() + FIXTURE_TIMEOUT_S
        while time.monotonic() < deadline:
            snapshot = _next_snapshot(port_control, observe_id, deadline)
            docker_rows = [
                endpoint for endpoint in snapshot.endpoints
                if endpoint.source == pb.PORT_SOURCE_DOCKER_PUBLISHED
                and int(endpoint.host_port) == docker_port
                and not endpoint.workspace_id
                and not endpoint.surface_id
            ]
            pane_rows = [
                endpoint for endpoint in snapshot.endpoints
                if bytes(endpoint.workspace_id) == workspace_bytes
                and bytes(endpoint.surface_id) == surface_bytes
                and int(endpoint.host_port) == pane_port
            ]
            if (
                snapshot.availability == pb.PORT_AVAILABILITY_AVAILABLE
                and docker_rows and pane_rows
            ):
                break
        else:
            raise PeerClientError(
                f"ports.observe.v1 did not find host Docker port {docker_port} and pane port {pane_port}"
            )
        latest_snapshot = snapshot
        if len(docker_rows) != 1 or docker_rows[0].source != pb.PORT_SOURCE_DOCKER_PUBLISHED:
            raise PeerClientError(f"Docker fixture was not one host-scoped Docker row: {docker_rows}")
        if docker_rows[0].workspace_id or docker_rows[0].surface_id:
            raise PeerClientError("Docker-published endpoint incorrectly has pane ownership")
        _check_exact_endpoints(snapshot.endpoints, workspace_bytes, surface_bytes, {pane_port})
        endpoint_id = bytes(pane_rows[0].endpoint_id)
        if not endpoint_id or not _docker_running(container_id):
            raise PeerClientError("Docker fixture is not running or pane endpoint id is missing")

        idempotency_key = uuid.uuid4().bytes
        created = _request_serve(port_control, snapshot, endpoint_id, idempotency_key=idempotency_key)
        if not created.ok or not created.share_id or not created.tailnet_tcp_address:
            raise PeerClientError(
                f"ports.serve.v1 failed: {created.error_code}: {created.error_message}"
            )
        share_id = bytes(created.share_id)
        share_endpoint_id = endpoint_id
        host, served_port = _tailnet_address(created.tailnet_tcp_address, pane_port)
        if _http_body(host, served_port) != marker.encode("ascii"):
            raise PeerClientError("Tailnet URL did not return the exact Studio pane marker")

        replay = _request_serve(port_control, snapshot, endpoint_id, idempotency_key=idempotency_key)
        if not replay.ok or bytes(replay.share_id) != share_id or replay.tailnet_tcp_address != created.tailnet_tcp_address:
            raise PeerClientError("replaying the same approval did not return its exact active share")
        conflict = _request_serve(port_control, snapshot, endpoint_id)
        if conflict.ok or conflict.error_code != "port_conflict":
            raise PeerClientError(f"second approval for the same Tailnet port was not refused: {conflict.error_code}")

        revoked = _request_serve(
            port_control, latest_snapshot, share_endpoint_id, revoke_share_id=share_id
        )
        if not revoked.ok:
            raise PeerClientError(
                f"ports.serve.v1 revoke failed: {revoked.error_code}: {revoked.error_message}"
            )
        share_id = b""
        _wait_blocked(host, served_port)
        if _studio_http_body(pane_port) != marker.encode("ascii"):
            raise PeerClientError("revocation stopped the original Studio pane listener")
        if not _docker_running(container_id):
            raise PeerClientError("Docker fixture stopped before Tailnet revocation was verified")
        print("PASS: host Docker row is unowned, Studio pane Serve reaches mac-sub, and revoke blocks TCP")
        return 0
    finally:
        if port_control is not None and share_id and latest_snapshot is not None:
            try:
                _request_serve(port_control, latest_snapshot, share_endpoint_id, revoke_share_id=share_id)
            except Exception:
                pass
        if app is not None and surface_id:
            try:
                app.send_key_surface(surface_id, "ctrl-c")
                _wait_terminal_text(
                    app,
                    surface_id,
                    lambda text: stopped_marker in text,
                    "foreground listener shutdown",
                )
            except Exception:
                pass
        if port_control is not None:
            port_control.close()
        if peer is not None:
            peer.close()
        if app is not None:
            if workspace_id is not None:
                try:
                    app.close_workspace(workspace_id)
                except Exception:
                    pass
            app.close()
        if container_id:
            try:
                _ssh(_docker_command("rm", "-f", container_id))
            except Exception:
                pass
        if tunnel.poll() is None:
            tunnel.terminate()
            try:
                tunnel.wait(timeout=5.0)
            except subprocess.TimeoutExpired:
                tunnel.kill()
                tunnel.wait(timeout=5.0)
        for path in (control_forward, peer_forward):
            try:
                if stat.S_ISSOCK(path.lstat().st_mode):
                    path.unlink()
            except FileNotFoundError:
                pass


if __name__ == "__main__":
    raise SystemExit(main())
