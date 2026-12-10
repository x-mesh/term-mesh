#!/usr/bin/env python3
"""Verify local publication against two independently authenticated peer hosts."""

import json
import tempfile
import uuid
from contextlib import ExitStack
from pathlib import Path

from google.protobuf.unknown_fields import UnknownFieldSet

from peer_client import PeerClient, TermMeshDaemon, pb
from test_mesh_send_remote_route import fixture_rpc


def start_daemon(cleanup, root):
    return cleanup.enter_context(TermMeshDaemon(
        workdir=root, extra_env={
            "TERMMESH_SYNC_KEYCHAIN_DIR": str(root / "keys"),
            "TERMMESH_SYNC_STATE_DIR": str(root / "sync"),
        }
    ))


def authenticate(receiver, signer):
    receiver._send(hello=pb.Hello(
        protocol_version="1.0.0", peer_id=uuid.uuid4().bytes,
        capabilities=["mesh.host-proof.v1"],
    ))
    receiver._read_until(lambda envelope: envelope.HasField("hello"), 10)
    challenge = receiver._read_until(
        lambda envelope: envelope.HasField("auth_challenge"), 10
    ).auth_challenge
    method = "mesh-host-ed25519-v1"
    assert method in challenge.supported_methods
    # The checked-in Python descriptor predates the additive public-key field.
    [recipient] = [
        field.data for field in UnknownFieldSet(challenge)
        if field.field_number == 3 and field.wire_type == 2
    ]
    assert len(recipient) == 32 and len(challenge.nonce) == 32
    proof = fixture_rpc(signer.daemon_socket_path, "mesh.host_proof.sign", {
        "recipient": recipient.hex(), "nonce": challenge.nonce.hex(),
    })
    receiver._send(auth=pb.Auth(
        method=method,
        token_id=bytes.fromhex(proof["sender"]),
        signature=bytes.fromhex(proof["signature"]),
    ))
    result = receiver._read_until(lambda envelope: envelope.HasField("auth_result"), 10)
    assert result.auth_result.accepted, result.auth_result.reason


def lookup(receiver, claimed_fingerprint):
    response = receiver.team_call("team.recipients", {
        "scope": "published", "fingerprint": claimed_fingerprint,
    })
    assert response.ok, response.error_message
    return json.loads(response.result_json)["recipients"]


def main():
    with ExitStack() as cleanup:
        root = Path(cleanup.enter_context(tempfile.TemporaryDirectory(prefix="mesh-publication-")))
        receiver = start_daemon(cleanup, root / "receiver")
        approved_host = start_daemon(cleanup, root / "approved")
        other_host = start_daemon(cleanup, root / "other")
        recorder = root / "codex"
        recorder.write_text("#!/bin/sh\nexec /bin/cat\n")
        recorder.chmod(0o700)
        session = fixture_rpc(receiver.daemon_socket_path, "headless.spawn", {
            "name": "published-fixture", "team_name": "", "cli": "codex",
            "working_directory": str(root), "cli_path": str(recorder),
        })
        address = {"agent_id": session["id"]}
        fingerprint = fixture_rpc(
            approved_host.daemon_socket_path, "mesh.host_proof.fingerprint", {}
        )["fingerprint"]

        approved = cleanup.enter_context(PeerClient(receiver.peer_socket_path))
        other = cleanup.enter_context(PeerClient(receiver.peer_socket_path))
        legacy = cleanup.enter_context(PeerClient(receiver.peer_socket_path))
        authenticate(approved, approved_host)
        authenticate(other, other_host)
        legacy.handshake()
        assert lookup(approved, fingerprint) == []

        grant = fixture_rpc(receiver.daemon_socket_path, "team.mesh.publish", {
            **address, "confirmed_fingerprint": fingerprint, "lookup": True, "send": False,
        })
        assert grant["expires_in_seconds"] == 3600
        [visible] = lookup(approved, "ignored-param")
        assert visible == {
            "agent_id": grant["recipient_id"], "agent_name": "published-fixture", "provider": "codex",
            "scope": "published", "send_allowed": False,
        }
        assert lookup(other, fingerprint) == []
        assert lookup(legacy, fingerprint) == []
        assert not other.team_call("team.mesh.publish", {
            **address, "confirmed_fingerprint": fingerprint, "lookup": True, "send": True,
        }).ok
        assert not legacy.team_call("team.send", {
            "team_name": "", "agent_name": "published-fixture", "text": "unexpected",
        }).ok

        fixture_rpc(receiver.daemon_socket_path, "team.mesh.revoke", address)
        assert lookup(approved, fingerprint) == []
        republished = fixture_rpc(receiver.daemon_socket_path, "team.mesh.publish", {
            **address, "confirmed_fingerprint": fingerprint, "lookup": True, "send": False,
        })
        assert republished["recipient_id"] != grant["recipient_id"]
    print("PASS: only the approved peer can discover the session until revocation")


if __name__ == "__main__":
    main()
