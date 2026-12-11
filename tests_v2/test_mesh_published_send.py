#!/usr/bin/env python3
"""Exercise approved standalone delivery and refusals over the peer protocol."""

import json
import tempfile
import time
import uuid
from contextlib import ExitStack
from pathlib import Path

from peer_client import PeerClient
from termmesh import termmesh
from test_mesh_published_recipients import authenticate, start_daemon
from test_mesh_send_no_pane_input import start_raw_recorder
from test_mesh_send_remote_route import fixture_rpc, wait_for


def send(peer, address, text, failure=None):
    request_id = str(uuid.uuid4())
    reply = peer.team_call("team.send", {
        "scope": "published", "delivery_mode": "mesh",
        "agent_id": address, "request_id": request_id, "text": text,
    })
    receipt = json.loads(reply.result_json)
    assert receipt["request_id"] == request_id and receipt["agent_id"] == address, receipt
    assert receipt["delivered"] is False, receipt
    if failure:
        assert not reply.ok and reply.error_code == "mesh_send_failed", reply
        assert receipt["state"] == "failed" and receipt["reason"] == failure, receipt
        assert reply.error_message == failure, reply
    else:
        assert reply.ok and receipt["state"] == "submitted", (reply, receipt)
    return request_id


def published_body(content, fingerprint, request_id):
    """Check the daemon's origin header and return the body it frames."""
    header, framed = content.split("--- begin message ", 1)
    assert header.startswith("[term-mesh] This message came from a session on another host"), content
    assert f"(verified): {fingerprint}\n" in header, content
    assert f"Request id: {request_id}\n" in header, content
    boundary, body = framed.split(" ---\n", 1)
    end = f"\n--- end message {boundary} ---"
    assert body.endswith(end), content
    return body[: -len(end)]


def main():
    with ExitStack() as cleanup:
        root = Path(cleanup.enter_context(tempfile.TemporaryDirectory(prefix="mesh-pub-send-")))
        receiver = start_daemon(cleanup, root / "receiver")
        approved_host = start_daemon(cleanup, root / "approved")
        other_host = start_daemon(cleanup, root / "other")
        app = cleanup.enter_context(termmesh())
        pane_input = root / "pane-input"
        observer = start_raw_recorder(app, cleanup, pane_input)
        app.focus_surface(observer)

        transcript = root / "accepted.jsonl"
        recorder = root / "claude"
        recorder.write_text("""#!/usr/bin/python3
import json, sys
for line in sys.stdin:
    record = json.loads(line)
    with open("accepted.jsonl", "a") as out:
        out.write(json.dumps(record) + "\\n")
""")
        recorder.chmod(0o700)

        def owner(method, params):
            return fixture_rpc(receiver.daemon_socket_path, method, params)

        def spawn():
            return owner("headless.spawn", {
                "name": "published-fixture", "team_name": "", "cli": "claude",
                "working_directory": str(root), "cli_path": str(recorder),
            })["id"]

        approved = cleanup.enter_context(PeerClient(receiver.peer_socket_path))
        other = cleanup.enter_context(PeerClient(receiver.peer_socket_path))
        authenticate(approved, approved_host)
        authenticate(other, other_host)
        fingerprint = fixture_rpc(
            approved_host.daemon_socket_path, "mesh.host_proof.fingerprint", {}
        )["fingerprint"]
        agent_id = spawn()

        def publish(**options):
            return owner("team.mesh.publish", {
                "agent_id": agent_id, "confirmed_fingerprint": fingerprint,
                "lookup": False, "send": True, **options,
            })["recipient_id"]

        address = publish()
        send(other, address, "unapproved", "recipient_unavailable")
        accepted = f"published mesh {uuid.uuid4().hex}"
        accepted_id = send(approved, address, accepted)
        wait_for(transcript.exists, "managed stdin receipt")
        send(approved, address, "busy", "recipient_busy")
        owner("team.mesh.revoke", {"agent_id": agent_id})
        send(approved, address, "revoked", "recipient_unavailable")

        expired = publish(ttl_seconds=1)
        time.sleep(1.1)
        send(approved, expired, "expired", "recipient_unavailable")

        stale = publish()
        owner("headless.terminate", {"agent_id": agent_id})
        assert spawn() == agent_id, "fixture did not reproduce reuse of the local agent ID"
        send(approved, stale, "replaced", "recipient_unavailable")
        assert publish() != stale

        time.sleep(2)
        records = [json.loads(line) for line in transcript.read_text().splitlines()]
        assert len(records) == 1, records
        assert records[0]["type"] == "user" and records[0]["message"]["role"] == "user", records
        assert published_body(records[0]["message"]["content"], fingerprint, accepted_id) == accepted
        assert pane_input.read_bytes() == b"", "published send wrote into the pane"

    print("PASS: published send was submitted once; all five refusals left stdin and pane input untouched")


if __name__ == "__main__":
    main()
