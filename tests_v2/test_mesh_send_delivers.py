#!/usr/bin/env python3
"""Route a mesh message into a headless recipient and check its recorded stdin."""
from __future__ import annotations

import os
import tempfile
import time
import uuid
from contextlib import ExitStack
from pathlib import Path

from peer_client import PeerClient
from termmesh import termmesh
from test_mesh_send_no_pane_input import start_raw_recorder
from test_mobile_relay_chat import daemon_rpc


def main() -> int:
    daemon_socket = os.environ["TERMMESH_DAEMON_UNIX_PATH"]
    team = f"mesh-delivers-{uuid.uuid4().hex[:8]}"
    with ExitStack() as cleanup:
        temp = Path(cleanup.enter_context(tempfile.TemporaryDirectory(prefix="mesh-delivers-")))
        app = cleanup.enter_context(termmesh())
        pane_input = temp / "pane-input"
        start_raw_recorder(app, cleanup, pane_input)
        assert pane_input.read_bytes() == b"", "recorder received unexpected setup input"

        recorder = temp / "codex"
        recorder.write_text(
            "#!/bin/sh\n"
            "set -e\n"
            "capture=$(/usr/bin/mktemp ./transcript.XXXXXX)\n"
            "trap '/bin/rm -f \"$capture\"' EXIT\n"
            '/bin/cat > "$capture"\n'
            '/bin/cat "$capture" >> transcript\n'
            '/usr/bin/touch transcript-ready\n'
        )
        recorder.chmod(0o700)
        daemon_rpc("headless.create_team", {
            "team_name": team,
            "working_directory": str(temp),
            "agents": [{"name": "receiver", "cli": "codex", "cli_path": str(recorder)}],
        })
        cleanup.callback(daemon_rpc, "headless.destroy_team", {"team_name": team})

        peer_path = daemon_socket.removesuffix(".sock") + "-peer.sock"
        with PeerClient(peer_path, display_name="mesh-success-fixture") as peer:
            peer.handshake()
            assert "team.mesh_send.v1" in peer.host_capabilities, peer.host_capabilities

        [recipient] = daemon_rpc("team.recipients", {"team_name": team})["recipients"]
        assert recipient["can_receive"] and recipient["host_key"] is None, recipient
        request_id = str(uuid.uuid4())
        message = f"mesh delivery {uuid.uuid4().hex}"
        receipt = app._call("team.mesh.send", {
            "team_name": recipient["team_name"], "agent_id": recipient["agent_id"],
            "host_key": recipient["host_key"], "local_backend": "daemon",
            "request_id": request_id, "text": message,
        })
        assert receipt["state"] in {"submitted", "delivered"}, receipt
        assert receipt["request_id"] == request_id, receipt

        transcript = temp / "transcript"
        deadline = time.monotonic() + 10
        ready = temp / "transcript-ready"
        while not ready.exists() and time.monotonic() < deadline:
            time.sleep(0.1)
        assert ready.exists(), "recipient process produced no transcript"
        first = transcript.read_bytes()
        framed = first.decode()
        assert framed.startswith("[term-mesh]") and f"\n{message}\n--- end message " in framed, framed
        time.sleep(2)
        assert transcript.read_bytes() == first, "another turn reached the recipient"
        assert pane_input.read_bytes() == b"", "mesh send reached the terminal"
    print("PASS: mesh recipient recorded one message and pane input stayed empty")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
