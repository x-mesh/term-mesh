#!/usr/bin/env python3
"""A whole-ring attach to an agent surface that has not written yet still streams.

The app attaches to an agent surface with `resume_from_seq = u64::MAX` so that
the daemon sends its whole ring. Attached right after EnsureSurface, before
the process wrote anything, the daemon answered that position as an exact
continuation of an empty ring: `initial_seq` came back as `u64::MAX` and every
byte the agent wrote afterwards was dropped as already seen. A new agent
answered its first turn and the pane never showed it.

This drives the daemon directly with an agent that writes only after input:

1. attached with `u64::MAX` while the agent's login profile still holds back
   its first write, the attach does not report `u64::MAX`;
2. the reply to one input line arrives;
3. the same holds for an attach that waits until the agent has written.
"""

from __future__ import annotations

import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import peer_client as pc
from peer_client import PeerClient, PeerClientError, TermMeshDaemon, pb

CAPS = [
    pc.WORKSPACE_LIFECYCLE_CAPABILITY,
    pc.SURFACE_ENSURE_CAPABILITY,
    pc.SURFACE_TERMINATE_CAPABILITY,
    "surface.agent.v1",
    "replay.ring.v1",
]
WHOLE_RING = 2**64 - 1
# The agent launch script sources the login profile and then writes an
# `environment` event before the agent runs. A profile that sleeps holds that
# first write back, so an attach sent right after EnsureSurface answers lands
# on an empty ring every time instead of racing the event.
PROFILE_DELAY_S = 2
ECHO = "while IFS= read -r line; do printf '{\"reply\":\"%s\"}\\n' \"$line\"; done"


def fail(msg: str) -> None:
    raise SystemExit(f"FAIL: {msg}")


def attach_and_ask(daemon: TermMeshDaemon, label: str, delay_s: float) -> None:
    client = PeerClient(str(daemon.peer_socket_path), capabilities=CAPS)
    client.connect()
    client.handshake()
    try:
        ensure_seq = client._send(ensure_surface_request=pb.EnsureSurfaceRequest(
            request_id=os.urandom(16),
            key=f"test/fresh-attach/{label}/{os.urandom(4).hex()}",
            cwd="/tmp",
            executable="/bin/sh",
            args=["-c", ECHO],
            restart_policy=pb.ENSURE_SURFACE_RESTART_POLICY_NEVER,
            kind="agent",
        ))
        sid = client._read_until(
            lambda e: e.correlation_id == ensure_seq
            and e.WhichOneof("payload") == "ensure_surface_response", 15
        ).ensure_surface_response.surface_id
        time.sleep(delay_s)
        seq = client._send(attach_surface=pb.AttachSurface(
            surface_id=sid, mode=pb.ATTACH_MODE_CO_WRITE, client_cols=80, client_rows=24,
            resume_from_seq=WHOLE_RING,
        ))
        attached = client._read_until(
            lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "attach_result", 15
        ).attach_result
        if not attached.accepted:
            fail(f"{label}: attach refused: {attached.reason}")
        if attached.initial_seq == WHOLE_RING:
            fail(f"{label}: initial_seq is u64::MAX, so every later byte would be dropped")
        token = f"ping-{label}"
        client._send(input=pb.Input(surface_id=sid, keys=f"{token}\n".encode()))
        got = b""
        deadline = time.time() + 20 + PROFILE_DELAY_S * 2
        while time.time() < deadline and token.encode() not in got:
            try:
                env = client._recv_envelope(0.5)
            except PeerClientError as exc:
                if "timed out" in str(exc):
                    continue
                raise
            if env.WhichOneof("payload") == "pty_data" and env.pty_data.surface_id == sid:
                got += bytes(env.pty_data.payload)
        if token.encode() not in got:
            fail(f"{label}: the reply never arrived (received {len(got)} bytes)")
        print(f"{label}: initial_seq={attached.initial_seq}, reply received ({len(got)} bytes)")
        client.terminate_surface(sid)
    finally:
        client.close()


def main() -> int:
    daemon = TermMeshDaemon()
    for profile in (".bash_profile", ".profile"):
        (daemon.home_dir / profile).write_text(f"sleep {PROFILE_DELAY_S}\n")
    daemon.start()
    try:
        attach_and_ask(daemon, "at-once", 0)
        attach_and_ask(daemon, "after-first-write", PROFILE_DELAY_S * 2 + 1)
    finally:
        daemon.stop()
    print("PASS: a whole-ring attach to a fresh agent surface streams its output")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
