#!/usr/bin/env python3
"""Live daemon QA for Hello.host_instance_id across a daemon restart.

A pane reconnecting after a restart cannot rely on the surface id: the default
`shell` surface is named, so it comes back under the same id with a new process
behind it. The host instance id is what tells the two lives apart.
"""

from __future__ import annotations

import socket
import sys
from contextlib import closing
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import peer_client as pc
from peer_client import PeerClient, PeerClientError, TermMeshDaemon


def require(condition: bool, message: str) -> None:
    if not condition:
        raise PeerClientError(message)


def connect(daemon: TermMeshDaemon, name: str) -> PeerClient:
    client = PeerClient(str(daemon.peer_socket_path), display_name=name)
    client.connect()
    client.handshake()
    return client


def shell_surface_id(client: PeerClient) -> bytes:
    shells = [s for s in client.list_surfaces() if s.title == "shell"]
    require(len(shells) == 1, f"expected one declared shell surface, got {shells}")
    return bytes(shells[0].surface_id)


def main() -> int:
    daemon = TermMeshDaemon()
    try:
        daemon.start()

        with closing(connect(daemon, "instance-first")) as first:
            before = first.host_instance_id
            require(len(before) == 16, f"host_instance_id must be 16 bytes, got {before.hex()!r}")
            shell_before = shell_surface_id(first)
            first.attach_surface(shell_before)

        with closing(connect(daemon, "instance-same-life")) as again:
            require(
                again.host_instance_id == before,
                f"one daemon life answered two ids: {before.hex()} vs {again.host_instance_id.hex()}",
            )

        daemon.restart()

        with closing(connect(daemon, "instance-after-restart")) as restarted:
            after = restarted.host_instance_id
            require(len(after) == 16, f"host_instance_id must be 16 bytes, got {after.hex()!r}")
            require(after != before, f"restart kept host_instance_id {before.hex()}")
            # The premise the id exists for: the surface id alone survives.
            shell_after = shell_surface_id(restarted)
            require(
                shell_after == shell_before,
                f"declared shell changed id across restart: {shell_before.hex()} -> {shell_after.hex()}",
            )
            restarted.attach_surface(shell_after)
    finally:
        daemon.cleanup()

    print("PASS: host_instance_id changes with the daemon life and only then")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (PeerClientError, socket.error) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        raise SystemExit(1)
