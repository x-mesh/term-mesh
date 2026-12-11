#!/usr/bin/env python3
"""Python client for the term-mesh peer-federation wire protocol.

Speaks the length-prefixed protobuf `Envelope` framing defined in
`daemon/term-meshd/src/peer/framing.rs` (LE u32 byte length + protobuf
payload) and drives the handshake documented in
`daemon/term-meshd/src/peer/connection.rs` / `docs/peer-federation-protocol.md`:

    Hello -> host Hello -> AuthChallenge -> Auth(ssh-passthrough) -> AuthResult -> Ready

This is NOT the `tests_v2/termmesh.py` app-socket family (JSON-line protocol
over `TERMMESH_SOCKET`, driving the macOS app). It speaks the separate peer
wire protocol (protobuf over `TERMMESH_PEER_SOCKET`), which a bare
`term-meshd` process serves on its own -- no app required, hence usable for
pure-daemon e2e on a dev machine.

Generated protobuf bindings live in `tests_v2/peer_pb2/peer_pb2.py`.
Regenerate after any `proto/peer/v1/peer.proto` change with:

    ./tests_v2/peer_pb2/generate.sh

(see that script for why it pins a specific protoc release).
"""

from __future__ import annotations

import json
import os
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Dict, List, Optional

sys.path.insert(0, str(Path(__file__).parent / "peer_pb2"))
import peer_pb2 as pb  # noqa: E402  (generated bindings; see module docstring)


PROTOCOL_VERSION = "1.0.0"
MAX_FRAME_BYTES = 16 * 1024 * 1024
AUTH_METHOD = "ssh-passthrough"
WORKSPACE_LIFECYCLE_CAPABILITY = "workspace.lifecycle.v1"
WORKSPACE_DURABLE_CAPABILITY = "workspace.durable.v1"
SURFACE_ENSURE_CAPABILITY = "surface.ensure.v1"
SURFACE_TERMINATE_CAPABILITY = "surface.terminate.v1"
SURFACE_BACKGROUND_CAPABILITY = "surface.background.v1"
SURFACE_AGENT_BACKGROUND_CAPABILITY = "surface.agent_background.v1"

REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_DAEMON_BINARY = REPO_ROOT / "daemon" / "target" / "release" / "term-meshd"


class PeerClientError(Exception):
    """Raised for peer wire-protocol failures: timeout, decode, handshake rejection."""


@dataclass
class WorkspaceInfo:
    """One `Workspace` roster entry, as returned by `PeerClient.list_workspaces`."""

    id: bytes
    title: str
    is_default: bool
    pane_count: int

    @property
    def id_hex(self) -> str:
        return self.id.hex()


@dataclass(frozen=True)
class EnsureSurfaceOutcome:
    """Stable, client-friendly view of one correlated ensure response."""

    request_id: bytes
    result: int
    surface_id: bytes
    instance_id: bytes
    generation: int
    pid: int
    spec_hash: bytes
    error_code: int
    error_stage: str
    error_context: str
    exit_code: int
    signal: int
    os_error: int


@dataclass(frozen=True)
class TerminateSurfaceOutcome:
    """Stable, client-friendly view of one correlated terminate response."""

    request_id: bytes
    result: int
    surface_id: bytes
    error_code: int
    error_stage: str
    error_context: str


def _count_panes(layout: "pb.WorkspaceLayout") -> int:
    """Recursively count leaf panes in a `WorkspaceLayout` tree."""
    kind = layout.WhichOneof("node")
    if kind == "pane":
        return 1
    if kind == "split":
        return _count_panes(layout.split.first) + _count_panes(layout.split.second)
    return 0


class PeerClient:
    """One handshake-driven connection to a term-meshd peer-federation host."""

    def __init__(
        self,
        socket_path: str,
        display_name: str = "peer-e2e-test",
        capabilities: Optional[List[str]] = None,
    ):
        self.socket_path = str(socket_path)
        self.display_name = display_name
        self.capabilities = list(capabilities) if capabilities is not None else [
            WORKSPACE_LIFECYCLE_CAPABILITY,
            WORKSPACE_DURABLE_CAPABILITY,
            SURFACE_ENSURE_CAPABILITY,
            SURFACE_TERMINATE_CAPABILITY,
        ]
        self._sock: Optional[socket.socket] = None
        self._recv_buf = b""
        self._seq = 0
        self.host_capabilities: List[str] = []
        self.host_instance_id = b""
        self.host_session_host_socket = ""
        self.session_id: bytes = b""
        # Envelopes observed while waiting for something else -- pushes
        # (WorkspaceUpdate) mostly. Recorded so a fire-and-forget RPC's side
        # effect (e.g. the WorkspaceRemoved push) can be asserted even
        # though nothing paired it to a reply via correlation_id.
        self.workspace_removed_ids: List[bytes] = []

    # ---- connection lifecycle ------------------------------------------------

    def connect(self, timeout_s: float = 10.0) -> None:
        deadline = time.time() + timeout_s
        while not os.path.exists(self.socket_path):
            if time.time() >= deadline:
                raise PeerClientError(f"peer socket not found at {self.socket_path}")
            time.sleep(0.05)
        last_err: Optional[OSError] = None
        while time.time() < deadline:
            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                sock.connect(self.socket_path)
                self._sock = sock
                return
            except OSError as e:
                last_err = e
                sock.close()
                time.sleep(0.05)
        raise PeerClientError(f"failed to connect to {self.socket_path}: {last_err}")

    def close(self) -> None:
        if self._sock is not None:
            try:
                self._sock.close()
            finally:
                self._sock = None

    def __enter__(self) -> "PeerClient":
        self.connect()
        return self

    def __exit__(self, *exc) -> bool:
        self.close()
        return False

    # ---- framing --------------------------------------------------------------

    def _next_seq(self) -> int:
        self._seq += 1
        return self._seq

    def _send(self, **payload_kwargs) -> int:
        if self._sock is None:
            raise PeerClientError("not connected")
        seq = self._next_seq()
        env = pb.Envelope(seq=seq, **payload_kwargs)
        data = env.SerializeToString()
        if len(data) > MAX_FRAME_BYTES:
            raise PeerClientError(f"outgoing frame too large: {len(data)}")
        self._sock.sendall(struct.pack("<I", len(data)) + data)
        return seq

    def _recv_exact(self, n: int, deadline: float) -> bytes:
        while len(self._recv_buf) < n:
            remaining = deadline - time.time()
            if remaining <= 0:
                raise PeerClientError(f"timed out waiting for {n} bytes (have {len(self._recv_buf)})")
            self._sock.settimeout(remaining)
            try:
                chunk = self._sock.recv(65536)
            except socket.timeout:
                continue
            if not chunk:
                raise PeerClientError("peer connection closed")
            self._recv_buf += chunk
        out, self._recv_buf = self._recv_buf[:n], self._recv_buf[n:]
        return out

    def _recv_envelope(self, timeout_s: float) -> "pb.Envelope":
        deadline = time.time() + timeout_s
        header = self._recv_exact(4, deadline)
        (length,) = struct.unpack("<I", header)
        if length > MAX_FRAME_BYTES:
            raise PeerClientError(f"incoming frame length {length} exceeds {MAX_FRAME_BYTES}")
        payload = self._recv_exact(length, deadline)
        env = pb.Envelope()
        env.ParseFromString(payload)
        return env

    def _record_push(self, env: "pb.Envelope") -> None:
        if env.WhichOneof("payload") != "workspace_update":
            return
        update = env.workspace_update
        if update.WhichOneof("kind") == "workspace_removed":
            self.workspace_removed_ids.append(update.workspace_removed.workspace_id)

    def _read_until(self, match: Callable[["pb.Envelope"], bool], timeout_s: float) -> "pb.Envelope":
        """Read envelopes until one satisfies `match`. Every envelope seen
        along the way (pushes included) is recorded via `_record_push`
        before being discarded, so a caller waiting on a *later* reply
        still observes an earlier broadcast (e.g. WorkspaceRemoved) that
        the single-connection FIFO ordering guarantees arrives first."""
        deadline = time.time() + timeout_s
        while True:
            remaining = deadline - time.time()
            if remaining <= 0:
                raise PeerClientError("timed out waiting for expected envelope")
            env = self._recv_envelope(remaining)
            self._record_push(env)
            if match(env):
                return env

    # ---- handshake --------------------------------------------------------------

    def handshake(self, timeout_s: float = 10.0, *, peer_id: Optional[bytes] = None) -> None:
        """Hello -> host Hello -> AuthChallenge -> Auth -> AuthResult -> Ready."""
        self._send(
            hello=pb.Hello(
                protocol_version=PROTOCOL_VERSION,
                peer_id=peer_id if peer_id is not None else uuid.uuid4().bytes,
                display_name=self.display_name,
                capabilities=self.capabilities,
                app_version="peer-e2e-test",
            )
        )

        host_hello_env = self._read_until(lambda e: e.WhichOneof("payload") == "hello", timeout_s)
        self.host_capabilities = list(host_hello_env.hello.capabilities)
        self.host_instance_id = bytes(host_hello_env.hello.host_instance_id)
        self.host_session_host_socket = str(
            getattr(host_hello_env.hello, "session_host_socket", "") or ""
        )

        self._read_until(lambda e: e.WhichOneof("payload") == "auth_challenge", timeout_s)

        self._send(auth=pb.Auth(method=AUTH_METHOD, token_id=b"", signature=b""))
        result_env = self._read_until(lambda e: e.WhichOneof("payload") == "auth_result", timeout_s)
        result = result_env.auth_result
        if not result.accepted:
            raise PeerClientError(f"auth rejected: {result.reason}")
        self.session_id = result.session_id

    # ---- workspace lifecycle RPCs --------------------------------------------

    def list_workspaces(self, timeout_s: float = 10.0) -> List[WorkspaceInfo]:
        seq = self._send(list_workspaces=pb.ListWorkspaces())
        env = self._read_until(
            lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "workspace_list",
            timeout_s,
        )
        out = []
        for ws in env.workspace_list.workspaces:
            pane_count = _count_panes(ws.layout) if ws.HasField("layout") else 0
            out.append(
                WorkspaceInfo(id=ws.workspace_id, title=ws.title, is_default=ws.is_default, pane_count=pane_count)
            )
        return out

    def create_workspace(self, title: str, timeout_s: float = 10.0) -> bytes:
        """Paired RPC: the reply's correlation_id echoes this request's seq."""
        seq = self._send(create_workspace_request=pb.CreateWorkspaceRequest(title=title))
        env = self._read_until(
            lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "create_workspace_response",
            timeout_s,
        )
        resp = env.create_workspace_response
        if not resp.accepted:
            raise PeerClientError(f"CreateWorkspaceRequest({title!r}) refused: {resp.reason}")
        return resp.workspace_id

    def rename_workspace(self, workspace_id: bytes, title: str) -> None:
        """Fire-and-forget by protocol design -- no paired reply. Callers
        that need a synchronization point should follow with
        `list_workspaces()` on this same connection: the host's
        `reader_loop` processes envelopes strictly in arrival order per
        connection, so the rename is guaranteed applied before that
        reply is even read off the wire."""
        self._send(rename_workspace_request=pb.RenameWorkspaceRequest(workspace_id=workspace_id, title=title))

    def delete_workspace(self, workspace_id: bytes) -> None:
        """Fire-and-forget; same per-connection ordering guarantee as
        `rename_workspace`. The host also broadcasts a WorkspaceRemoved
        push to this connection (it registers itself as a broadcast
        target at Ready) strictly before any later reply on this same
        connection, so `list_workspaces()` right after this call is
        enough to observe both effects -- see `_read_until`."""
        self._send(delete_workspace_request=pb.DeleteWorkspaceRequest(workspace_id=workspace_id))

    def new_workspace_tab(self, workspace_id: bytes) -> None:
        self._send(
            workspace_control=pb.WorkspaceControl(
                new_tab=pb.NewTabRequest(workspace_id=workspace_id)
            )
        )

    def close_workspace_pane(self, surface_id: bytes) -> None:
        self._send(
            workspace_control=pb.WorkspaceControl(
                close_pane=pb.ClosePaneRequest(pane_id=surface_id)
            )
        )

    def ping(self, nonce: int = 1, timeout_s: float = 5.0) -> None:
        self._send(ping=pb.Ping(nonce=nonce))
        self._read_until(lambda e: e.WhichOneof("payload") == "pong" and e.pong.nonce == nonce, timeout_s)

    # ---- deterministic surface RPCs -----------------------------------------

    def ensure_surface(
        self,
        key: str,
        cwd: str,
        executable: str,
        args: Optional[List[str]] = None,
        restart_policy: int = pb.ENSURE_SURFACE_RESTART_POLICY_ON_DAEMON_RESTART,
        request_id: Optional[bytes] = None,
        timeout_s: float = 10.0,
    ) -> EnsureSurfaceOutcome:
        request_id = request_id if request_id is not None else uuid.uuid4().bytes
        seq = self._send(
            ensure_surface_request=pb.EnsureSurfaceRequest(
                request_id=request_id,
                key=key,
                cwd=cwd,
                executable=executable,
                args=list(args or []),
                restart_policy=restart_policy,
            )
        )
        env = self._read_until(
            lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "ensure_surface_response",
            timeout_s,
        )
        return self._ensure_outcome(env.ensure_surface_response)

    @staticmethod
    def _ensure_outcome(response: "pb.EnsureSurfaceResponse") -> EnsureSurfaceOutcome:
        error = response.error if response.HasField("error") else None
        return EnsureSurfaceOutcome(
            request_id=bytes(response.request_id),
            result=response.result,
            surface_id=bytes(response.surface_id),
            instance_id=bytes(response.instance_id),
            generation=response.generation,
            pid=response.pid,
            spec_hash=bytes(response.spec_hash),
            error_code=error.code if error else pb.ENSURE_SURFACE_ERROR_CODE_UNSPECIFIED,
            error_stage=error.stage if error else "",
            error_context=error.safe_context if error else "",
            exit_code=error.exit_code if error else 0,
            signal=error.signal if error else 0,
            os_error=error.os_error if error else 0,
        )

    def ensure_same_surface_concurrently(
        self,
        count: int,
        key: str,
        cwd: str,
        executable: str,
        args: Optional[List[str]] = None,
        timeout_s: float = 30.0,
    ) -> List[EnsureSurfaceOutcome]:
        """Pipeline requests on one connection and demux reordered replies."""
        deadline = time.monotonic() + timeout_s
        pending = {}
        for _ in range(count):
            request_id = uuid.uuid4().bytes
            seq = self._send(
                ensure_surface_request=pb.EnsureSurfaceRequest(
                    request_id=request_id,
                    key=key,
                    cwd=cwd,
                    executable=executable,
                    args=list(args or []),
                    restart_policy=pb.ENSURE_SURFACE_RESTART_POLICY_ON_DAEMON_RESTART,
                )
            )
            pending[seq] = request_id

        outcomes = []
        while pending:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise PeerClientError(
                    f"timed out with {len(pending)} ensure responses still pending"
                )
            env = self._read_until(
                lambda e: e.correlation_id in pending
                and e.WhichOneof("payload") == "ensure_surface_response",
                remaining,
            )
            expected_request_id = pending.pop(env.correlation_id)
            outcome = self._ensure_outcome(env.ensure_surface_response)
            if outcome.request_id != expected_request_id:
                raise PeerClientError(
                    f"ensure response request_id mismatch for correlation {env.correlation_id}"
                )
            outcomes.append(outcome)
        return outcomes

    def send_ensure_without_waiting(
        self,
        key: str,
        cwd: str,
        executable: str,
        args: Optional[List[str]] = None,
        request_id: Optional[bytes] = None,
    ) -> bytes:
        """Send a valid ensure then let the caller drop the connection."""
        request_id = request_id if request_id is not None else uuid.uuid4().bytes
        self._send(
            ensure_surface_request=pb.EnsureSurfaceRequest(
                request_id=request_id,
                key=key,
                cwd=cwd,
                executable=executable,
                args=list(args or []),
                restart_policy=pb.ENSURE_SURFACE_RESTART_POLICY_ON_DAEMON_RESTART,
            )
        )
        return request_id

    def terminate_surface(
        self,
        surface_id: bytes,
        request_id: Optional[bytes] = None,
        timeout_s: float = 10.0,
    ) -> TerminateSurfaceOutcome:
        """Terminate one exact ensured surface.

        Normal calls generate a fresh request_id. If a response is dropped,
        call this method again without reusing the old id: request ids are
        one-shot, while resource idempotency returns NOT_FOUND after a prior
        successful termination.
        """
        request_id = request_id if request_id is not None else uuid.uuid4().bytes
        seq = self._send(
            terminate_surface_request=pb.TerminateSurfaceRequest(
                request_id=request_id,
                surface_id=surface_id,
            )
        )
        env = self._read_until(
            lambda e: e.correlation_id == seq
            and e.WhichOneof("payload") == "terminate_surface_response",
            timeout_s,
        )
        response = env.terminate_surface_response
        error = response.error if response.HasField("error") else None
        return TerminateSurfaceOutcome(
            request_id=bytes(response.request_id),
            result=response.result,
            surface_id=bytes(response.surface_id),
            error_code=error.code
            if error
            else pb.TERMINATE_SURFACE_ERROR_CODE_UNSPECIFIED,
            error_stage=error.stage if error else "",
            error_context=error.safe_context if error else "",
        )

    def list_surfaces(self, timeout_s: float = 10.0) -> List["pb.SurfaceInfo"]:
        seq = self._send(list_surfaces=pb.ListSurfaces())
        env = self._read_until(
            lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "surface_list",
            timeout_s,
        )
        return list(env.surface_list.surfaces)

    def attach_surface(self, surface_id: bytes, timeout_s: float = 10.0) -> "pb.AttachResult":
        seq = self._send(
            attach_surface=pb.AttachSurface(
                surface_id=surface_id,
                mode=pb.ATTACH_MODE_CO_WRITE,
                client_cols=80,
                client_rows=24,
                resume_from_seq=0,
            )
        )
        env = self._read_until(
            lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "attach_result",
            timeout_s,
        )
        if not env.attach_result.accepted:
            raise PeerClientError(f"attach refused: {env.attach_result.reason}")
        return env.attach_result

    def pair_ports_control(self, nonce: bytes, timeout_s: float = 5.0) -> "pb.PortsControlPairResponse":
        seq = self._send(ports_control_pair_request=pb.PortsControlPairRequest(nonce=nonce))
        env = self._read_until(
            lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "ports_control_pair_response",
            timeout_s,
        )
        return env.ports_control_pair_response

    def send_team_call(self, method: str, params: Dict[str, object]) -> int:
        """Send a TeamCallRequest (the envelope surface.* calls ride on) and
        return its seq; the answer carries it as correlation_id."""
        return self._send(
            team_call_request=pb.TeamCallRequest(method=method, params_json=json.dumps(params))
        )

    def team_call(
        self, method: str, params: Dict[str, object], timeout_s: float = 10.0
    ) -> "pb.TeamCallResponse":
        seq = self.send_team_call(method, params)
        env = self._read_until(
            lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "team_call_response",
            timeout_s,
        )
        return env.team_call_response

    def detach_surface(self, surface_id: bytes) -> None:
        self._send(detach_surface=pb.DetachSurface(surface_id=surface_id))

    def send_malformed_frame(self, payload: bytes) -> None:
        if self._sock is None:
            raise PeerClientError("not connected")
        self._sock.sendall(struct.pack("<I", len(payload)) + payload)

    def send_oversized_frame_header(self) -> None:
        if self._sock is None:
            raise PeerClientError("not connected")
        self._sock.sendall(struct.pack("<I", MAX_FRAME_BYTES + 1))


class TermMeshDaemon:
    """Spawns an isolated `term-meshd` process for peer-federation e2e tests.

    Isolation, so this never collides with or disrupts a real running
    term-meshd instance on the same machine:
      - `HOME` override -> `peer-workspaces.json` persists under
        `<home>/Library/Application Support/term-meshd/` (`dirs::data_local_dir()`
        resolves via `$HOME` on macOS/unix -- verified against the vendored
        `dirs-sys` 0.5.0 source; see `daemon/term-meshd/src/peer/persist.rs`).
      - `XDG_DATA_HOME`, `XDG_CONFIG_HOME`, and `XDG_CACHE_HOME` are all
        rooted under the same disposable workdir. This also isolates Linux,
        where `dirs::data_local_dir()` prefers XDG over HOME.
      - `TERMMESH_SYNC_KEYCHAIN_DIR` -> per-fixture file storage for host and
        sync keys, even if the parent runner has its own key directory.
      - `TERMMESH_PEER_SOCKET` -> isolated peer-protocol socket (opt-in;
        unset means no peer server at all).
      - `TERMMESH_DAEMON_UNIX_PATH` -> isolated main app-protocol socket.
        The production default lives under `dirs::runtime_dir()`/`$TMPDIR`,
        NOT gated by `HOME`, and `socket::serve` unlinks any pre-existing
        file at that path on boot -- without this override a real running
        daemon's socket file would be removed out from under it.
      - `TERM_MESH_HTTP_DISABLED=1` -> the dashboard HTTP server otherwise
        binds a fixed `127.0.0.1:9876`, which a real running daemon may
        already hold.

    Socket paths are placed under a short-prefix `/tmp/...` directory
    rather than the caller's working directory or a scratch path, because
    macOS's `sockaddr_un` has a ~104-byte `sun_path` limit and a nested
    scratch/tempdir path can exceed it.
    """

    def __init__(
        self,
        binary_path: Optional[Path] = None,
        workdir: Optional[Path] = None,
        extra_env: Optional[Dict[str, str]] = None,
    ):
        self.binary_path = Path(binary_path) if binary_path else DEFAULT_DAEMON_BINARY
        if not self.binary_path.exists():
            raise PeerClientError(
                f"term-meshd binary not found at {self.binary_path}; "
                "build it first: cd daemon && cargo build --release"
            )
        self._owns_workdir = workdir is None
        self.workdir = Path(workdir) if workdir else Path(tempfile.mkdtemp(prefix="tm-peer-e2e-"))
        self.home_dir = self.workdir / "home"
        self.home_dir.mkdir(parents=True, exist_ok=True)
        self.xdg_data_dir = self.workdir / "xdg-data"
        self.xdg_config_dir = self.workdir / "xdg-config"
        self.xdg_cache_dir = self.workdir / "xdg-cache"
        for directory in (self.xdg_data_dir, self.xdg_config_dir, self.xdg_cache_dir):
            directory.mkdir(parents=True, exist_ok=True)
        self._sock_dir = Path(tempfile.mkdtemp(prefix="tm-peer-e2e-sock-", dir="/tmp"))
        self.peer_socket_path = self._sock_dir / "peer.sock"
        self.daemon_socket_path = self._sock_dir / "daemon.sock"
        self.log_path = self.workdir / "term-meshd.log"
        self.extra_env = dict(extra_env or {})
        self.proc: Optional[subprocess.Popen] = None
        self._log_file = None

    @property
    def peer_state_dir(self) -> Path:
        if sys.platform == "darwin":
            data_root = self.home_dir / "Library" / "Application Support"
        else:
            data_root = self.xdg_data_dir
        return data_root / "term-meshd"

    @property
    def workspaces_path(self) -> Path:
        """Where this instance's `peer-workspaces.json` lives, for tests
        that want to assert on the persisted file directly."""
        return self.peer_state_dir / "peer-workspaces.json"

    def _env(self) -> Dict[str, str]:
        env = dict(os.environ)
        # The runner exports its own daemon's TERMMESH_PEER_STATE_DIR; inheriting
        # it would point this daemon at that daemon's files.
        env["TERMMESH_PEER_STATE_DIR"] = str(self.peer_state_dir)
        env["HOME"] = str(self.home_dir)
        env["XDG_DATA_HOME"] = str(self.xdg_data_dir)
        env["XDG_CONFIG_HOME"] = str(self.xdg_config_dir)
        env["XDG_CACHE_HOME"] = str(self.xdg_cache_dir)
        env["TERMMESH_PEER_SOCKET"] = str(self.peer_socket_path)
        env["TERMMESH_DAEMON_UNIX_PATH"] = str(self.daemon_socket_path)
        env["TERM_MESH_HTTP_DISABLED"] = "1"
        env.update(self.extra_env)
        env["TERMMESH_SYNC_KEYCHAIN_DIR"] = (
            self.extra_env.get("TERMMESH_SYNC_KEYCHAIN_DIR") or str(self.workdir / "keychain")
        )
        return env

    def start(self, timeout_s: float = 15.0) -> None:
        if self.proc is not None:
            raise PeerClientError("daemon already started")
        self._log_file = open(self.log_path, "a")
        self.proc = subprocess.Popen(
            [str(self.binary_path)],
            env=self._env(),
            stdout=self._log_file,
            stderr=subprocess.STDOUT,
        )
        deadline = time.time() + timeout_s
        while not self.peer_socket_path.exists():
            if self.proc.poll() is not None:
                raise PeerClientError(
                    f"term-meshd exited early (code={self.proc.returncode}); see {self.log_path}"
                )
            if time.time() >= deadline:
                raise PeerClientError(
                    f"peer socket {self.peer_socket_path} did not appear within {timeout_s}s; see {self.log_path}"
                )
            time.sleep(0.05)

    def stop(self, timeout_s: float = 5.0) -> None:
        if self.proc is None:
            return
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
            try:
                self.proc.wait(timeout=timeout_s)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5.0)
        self.proc = None
        if self._log_file is not None:
            self._log_file.close()
            self._log_file = None

    def restart(self, timeout_s: float = 15.0) -> None:
        """Stop then start again with the SAME home/socket paths, so
        persisted state (`peer-workspaces.json`) survives -- this is the
        primitive the restart-persistence scenario is built on."""
        self.stop()
        self.start(timeout_s=timeout_s)

    def cleanup(self) -> None:
        self.stop()
        shutil.rmtree(self._sock_dir, ignore_errors=True)
        if self._owns_workdir:
            shutil.rmtree(self.workdir, ignore_errors=True)

    def __enter__(self) -> "TermMeshDaemon":
        self.start()
        return self

    def __exit__(self, *exc) -> bool:
        self.cleanup()
        return False
