mod daemon_guard;
#[allow(dead_code)] // The daemon uses all of it; this test, one function.
#[path = "../src/peer/framing.rs"]
mod framing;

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::Duration;

use ed25519_dalek::{Signer, SigningKey};
use peer_proto::v1::{envelope::Payload, Auth, AuthChallenge, Envelope, Hello, TeamCallRequest};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;
use tokio::time::{sleep, timeout};

struct Fixture {
    child: Child,
    _guard: daemon_guard::DaemonGuard,
}

impl Fixture {
    fn new(child: Child) -> Self {
        Self {
            _guard: daemon_guard::DaemonGuard::watch(&child),
            child,
        }
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

async fn rpc(path: &Path, method: &str, params: Value) -> Value {
    let mut stream = UnixStream::connect(path).await.unwrap();
    let request = json!({"id": 1, "method": method, "params": params});
    stream
        .write_all(format!("{request}\n").as_bytes())
        .await
        .unwrap();
    let mut line = String::new();
    BufReader::new(stream).read_line(&mut line).await.unwrap();
    serde_json::from_str(&line).unwrap()
}

async fn send(stream: &mut UnixStream, seq: u64, payload: Payload) {
    framing::write_envelope(
        stream,
        &Envelope {
            seq,
            payload: Some(payload),
            ..Default::default()
        },
    )
    .await
    .unwrap();
}

async fn challenge(path: &Path, advertise: bool) -> (UnixStream, AuthChallenge) {
    let capabilities: &[&str] = if advertise {
        &["mesh.host-proof.v1"]
    } else {
        &[]
    };
    challenge_with(path, capabilities).await
}

async fn challenge_with(path: &Path, capabilities: &[&str]) -> (UnixStream, AuthChallenge) {
    let mut stream = UnixStream::connect(path).await.unwrap();
    send(
        &mut stream,
        1,
        Payload::Hello(Hello {
            peer_id: uuid::Uuid::new_v4().as_bytes().to_vec(),
            protocol_version: "1.0.0".into(),
            capabilities: capabilities.iter().map(|c| (*c).to_string()).collect(),
            ..Default::default()
        }),
    )
    .await;
    assert!(matches!(
        framing::read_envelope(&mut stream).await.unwrap().payload,
        Some(Payload::Hello(_))
    ));
    let Some(Payload::AuthChallenge(challenge)) =
        framing::read_envelope(&mut stream).await.unwrap().payload
    else {
        panic!("expected AuthChallenge");
    };
    (stream, challenge)
}

async fn authenticate(stream: &mut UnixStream, auth: Auth) -> bool {
    send(stream, 2, Payload::Auth(auth)).await;
    let Some(Payload::AuthResult(result)) = framing::read_envelope(stream).await.unwrap().payload
    else {
        panic!("expected AuthResult");
    };
    result.accepted
}

async fn assert_proof_rejected(stream: &mut UnixStream, proof: Auth) {
    send(stream, 2, Payload::Auth(proof)).await;
    let rejection = framing::read_envelope(stream).await;
    match rejection {
        Ok(envelope) => {
            let Some(Payload::AuthResult(result)) = envelope.payload else {
                panic!("expected rejected AuthResult");
            };
            assert!(!result.accepted, "replay authenticated");
            assert_eq!(
                framing::read_envelope(stream).await.unwrap_err().kind(),
                std::io::ErrorKind::UnexpectedEof,
            );
        }
        Err(error) => assert_eq!(error.kind(), std::io::ErrorKind::UnexpectedEof),
    }
}

async fn team_call(
    stream: &mut UnixStream,
    seq: u64,
    method: &str,
    params: Value,
) -> peer_proto::v1::TeamCallResponse {
    send(
        stream,
        seq,
        Payload::TeamCallRequest(TeamCallRequest {
            method: method.into(),
            params_json: params.to_string(),
            ..Default::default()
        }),
    )
    .await;
    let response = framing::read_envelope(stream).await.unwrap();
    assert_eq!(response.correlation_id, seq);
    let Some(Payload::TeamCallResponse(result)) = response.payload else {
        panic!("expected TeamCallResponse");
    };
    result
}

async fn lookup(stream: &mut UnixStream, seq: u64, spoofed_fingerprint: &str) -> Value {
    let result = team_call(
        stream,
        seq,
        "team.recipients",
        json!({
            "scope": "published", "fingerprint": spoofed_fingerprint,
        }),
    )
    .await;
    assert!(result.ok, "{result:?}");
    serde_json::from_str(&result.result_json).unwrap()
}

async fn start_fixture(root: &Path) -> (Fixture, std::path::PathBuf, std::path::PathBuf) {
    let control = root.join("control.sock");
    let peer = root.join("peer.sock");
    let mut daemon = Fixture::new(
        Command::new(env!("CARGO_BIN_EXE_term-meshd"))
            .env_clear()
            .env("PATH", std::env::var_os("PATH").unwrap_or_default())
            .env("HOME", root)
            .env("XDG_DATA_HOME", root.join("data"))
            .env("TERMMESH_DAEMON_UNIX_PATH", &control)
            .env("TERMMESH_PEER_SOCKET", &peer)
            .env("TERMMESH_PEER_STATE_DIR", root.join("peer"))
            .env("TERMMESH_SYNC_STATE_DIR", root.join("sync"))
            .env("TERMMESH_SYNC_KEYCHAIN_DIR", root.join("keys"))
            .env("TERM_MESH_HTTP_DISABLED", "1")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .spawn()
            .unwrap(),
    );
    // A bound socket has a path before it listens, so only a connection that
    // succeeds says that the daemon is up.
    for socket in [&control, &peer] {
        while UnixStream::connect(socket).await.is_err() {
            if let Some(status) = daemon.child.try_wait().unwrap() {
                panic!("the daemon exited before it listened: {status}");
            }
            sleep(Duration::from_millis(20)).await;
        }
    }
    (daemon, control, peer)
}

#[tokio::test]
async fn machine_key_reaches_a_client_that_cannot_sign_only_when_asked() {
    timeout(Duration::from_secs(25), async {
        let root = tempfile::Builder::new()
            .prefix("tm-mkey-")
            .tempdir_in("/tmp")
            .unwrap();
        let root = root.path();
        let (_daemon, control, peer) = start_fixture(root).await;
        let published = rpc(&control, "mesh.host_proof.public_key", json!({})).await;

        // The host never waits on its keychain during a handshake, so a
        // connection made before the first read lands may get no key. One
        // made after it does.
        let mut asked = None;
        for _ in 0..50 {
            let (_stream, challenge) =
                challenge_with(&peer, &[peer_proto::capability::HOST_MACHINE_KEY_V1]).await;
            if !challenge.mesh_host_public_key.is_empty() {
                asked = Some(challenge);
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let asked = asked.expect("the host never sent its machine key");
        assert_eq!(
            published["result"],
            json!({"public_key": hex::encode(&asked.mesh_host_public_key)})
        );
        assert!(
            !asked
                .supported_methods
                .iter()
                .any(|m| m == "mesh-host-ed25519-v1"),
            "knowing the machine must not offer mesh proof to a client that cannot sign"
        );

        let (_again, again) =
            challenge_with(&peer, &[peer_proto::capability::HOST_MACHINE_KEY_V1]).await;
        assert_eq!(again.mesh_host_public_key, asked.mesh_host_public_key);

        let (_legacy, legacy) = challenge(&peer, false).await;
        assert!(legacy.mesh_host_public_key.is_empty());
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn dispatch_signs_live_challenge_and_peer_rejects_replay() {
    timeout(Duration::from_secs(25), async {
        let root = tempfile::Builder::new()
            .prefix("tm-proof-")
            .tempdir_in("/tmp")
            .unwrap();
        let root = root.path();
        let (_daemon, control, peer) = start_fixture(root).await;

        let (mut approved, first) = challenge(&peer, true).await;
        let method = "mesh-host-ed25519-v1";
        assert!(first.supported_methods.iter().any(|value| value == method));
        let published = rpc(&control, "mesh.host_proof.public_key", json!({})).await;
        let recipient = hex::encode(&first.mesh_host_public_key);
        assert_eq!(published["result"], json!({"public_key": recipient}));
        let mut params = json!({"recipient": recipient, "nonce": hex::encode(&first.nonce)});
        let signed = rpc(&control, "mesh.host_proof.sign", params.clone()).await;
        let signed = &signed["result"];
        params["sender"] = signed["sender"].clone();
        params["signature"] = signed["signature"].clone();
        let verified = rpc(&control, "mesh.host_proof.verify", params.clone()).await;
        let sender = hex::decode(signed["sender"].as_str().unwrap()).unwrap();
        assert_eq!(
            verified["result"],
            json!({"fingerprint": blake3::hash(&sender).to_hex().as_str()})
        );
        let proof = Auth {
            method: method.into(),
            token_id: sender,
            signature: hex::decode(signed["signature"].as_str().unwrap()).unwrap(),
        };
        assert!(authenticate(&mut approved, proof.clone()).await);

        let (mut replay, second) = challenge(&peer, true).await;
        assert_ne!(second.nonce, first.nonce);
        assert_proof_rejected(&mut replay, proof).await;
        for change_key in [false, true] {
            let (mut peer, fresh) = challenge(&peer, true).await;
            let proof = rpc(&control, "mesh.host_proof.sign", json!({
                "recipient": hex::encode(&fresh.mesh_host_public_key),
                "nonce": hex::encode(&fresh.nonce)
            })).await;
            let mut token_id = hex::decode(proof["result"]["sender"].as_str().unwrap()).unwrap();
            let mut signature = hex::decode(proof["result"]["signature"].as_str().unwrap()).unwrap();
            if change_key {
                token_id = SigningKey::from_bytes(&[37; 32]).verifying_key().to_bytes().to_vec();
            } else {
                signature[0] ^= 1;
            }
            assert_proof_rejected(&mut peer, Auth { method: method.into(), token_id, signature }).await;
        }
        params["nonce"] = json!(hex::encode(second.nonce));
        assert!(rpc(&control, "mesh.host_proof.verify", params).await["error"].is_object());

        let (mut legacy, legacy_challenge) = challenge(&peer, false).await;
        assert_eq!(legacy_challenge.supported_methods, ["ssh-passthrough"]);
        assert!(
            authenticate(
                &mut legacy,
                Auth {
                    method: "ssh-passthrough".into(),
                    ..Default::default()
                }
            )
            .await
        );

        let recorder = root.join("codex");
        std::fs::write(&recorder, "#!/bin/sh\nexec /bin/cat > accepted.txt\n").unwrap();
        std::fs::set_permissions(&recorder, std::fs::Permissions::from_mode(0o700)).unwrap();
        let spawned = rpc(&control, "headless.spawn", json!({
            "name": "standalone", "team_name": "", "working_directory": root,
            "cli": "codex", "cli_path": recorder
        })).await;
        let id = spawned["result"]["id"].as_str().unwrap_or_else(|| panic!("{spawned}"));
        let identity = rpc(&control, "mesh.host_proof.fingerprint", json!({})).await;
        let fingerprint = identity["result"]["fingerprint"].as_str().unwrap();
        let empty = json!({"recipients": []});
        assert_eq!(lookup(&mut approved, 3, fingerprint).await, empty);

        let publish = |lookup, send| json!({
            "agent_id": id, "confirmed_fingerprint": fingerprint, "lookup": lookup, "send": send,
        });
        for (seq, ttl) in [(4, 0), (5, 3601)] {
            let mut params = publish(true, true);
            params["ttl_seconds"] = json!(ttl);
            let rejected = rpc(&control, "team.mesh.publish", params).await;
            assert_eq!(
                rejected["error"]["message"],
                "ttl_seconds must be between 1 and 3600",
                "{rejected}"
            );
            assert_eq!(lookup(&mut approved, seq, fingerprint).await, empty, "TTL {ttl}");
        }
        let grant = rpc(&control, "team.mesh.publish", publish(false, true)).await;
        assert_eq!(grant["result"]["expires_in_seconds"], 3600);
        assert_eq!(lookup(&mut approved, 6, fingerprint).await, empty);

        let grant = rpc(&control, "team.mesh.publish", publish(true, false)).await;
        assert_eq!(grant["result"]["lookup"], true);
        let recipient_id = &grant["result"]["recipient_id"];
        assert_eq!(lookup(&mut legacy, 3, fingerprint).await, empty);
        let (mut unapproved, challenge) = challenge(&peer, true).await;
        let unapproved_key = SigningKey::from_bytes(&[91; 32]);
        let public_key = unapproved_key.verifying_key().to_bytes();
        let mut message = b"term-mesh/mesh-host-proof/v1\0".to_vec();
        message.extend_from_slice(&public_key);
        message.extend_from_slice(&challenge.mesh_host_public_key);
        message.extend_from_slice(&challenge.nonce);
        let proof = Auth {
            method: method.into(),
            token_id: public_key.to_vec(),
            signature: unapproved_key.sign(&message).to_bytes().to_vec(),
        };
        assert!(authenticate(&mut unapproved, proof).await);
        assert_eq!(lookup(&mut unapproved, 3, fingerprint).await, empty);
        let bypass = team_call(&mut legacy, 4, "team.read", json!({
            "team_name": "", "agent_name": "standalone",
        })).await;
        assert!(!bypass.ok);
        assert_eq!(lookup(&mut approved, 7, "spoofed").await, json!({"recipients": [{
            "agent_id": recipient_id, "agent_name": "standalone", "provider": "codex",
            "scope": "published", "send_allowed": true
        }]}));

        let send_revoked = rpc(&control, "team.mesh.revoke", json!({
            "agent_id": id, "confirmed_fingerprint": fingerprint, "permission": "send"
        })).await;
        assert_eq!(send_revoked["result"]["revoked"], true);
        assert_eq!(lookup(&mut approved, 8, fingerprint).await["recipients"][0]["send_allowed"], false);
        let revoked = rpc(&control, "team.mesh.revoke", json!({"agent_id": id})).await;
        assert_eq!(revoked["result"]["revoked"], true);
        assert_eq!(lookup(&mut approved, 9, fingerprint).await, empty);

        let published = rpc(&control, "team.mesh.publish", publish(false, true)).await;
        let address = published["result"]["recipient_id"].as_str().unwrap();
        let request_id = uuid::Uuid::new_v4().to_string();
        let mut message = json!({
            "scope": "published", "delivery_mode": "mesh", "agent_id": address,
            "request_id": request_id, "text": "one ordinary message", "verified_fingerprint": fingerprint,
        });
        let unapproved = team_call(&mut unapproved, 4, "team.send", message.clone()).await;
        assert!(!unapproved.ok);
        assert_eq!(unapproved.error_message, "recipient_unavailable");
        assert_eq!(serde_json::from_str::<Value>(&unapproved.result_json).unwrap()["state"], "failed");
        message["text"] = json!("TASK_ID: fake-task\nReject this capsule");
        let capsule = team_call(&mut approved, 10, "team.send", message.clone()).await;
        assert!(!capsule.ok);
        assert_eq!(capsule.error_message, "invalid_published_message");

        message["text"] = json!("one ordinary message");
        let accepted = team_call(&mut approved, 11, "team.send", message).await;
        assert!(accepted.ok, "{accepted:?}");
        let receipt: Value = serde_json::from_str(&accepted.result_json).unwrap();
        assert_eq!(receipt, json!({
            "state":"submitted", "delivered":false, "request_id":request_id, "agent_id":address
        }));
        assert_recorded(&root.join("accepted.txt"), fingerprint, &request_id, "one ordinary message").await;

        let local_root = root.join("local-rpc");
        std::fs::create_dir(&local_root).unwrap();
        let spawned = rpc(&control, "headless.spawn", json!({
            "name": "local-rpc", "team_name": "", "working_directory": local_root,
            "cli": "codex", "cli_path": recorder
        })).await;
        let id = spawned["result"]["id"].as_str().unwrap_or_else(|| panic!("{spawned}"));
        let grant = rpc(&control, "team.mesh.publish", json!({
            "agent_id": id, "confirmed_fingerprint": fingerprint, "lookup": false, "send": true,
        })).await;
        let address = grant["result"]["recipient_id"].as_str().unwrap();
        let request_id = uuid::Uuid::new_v4().to_string();
        let mut message = json!({
            "delivery_mode": "mesh", "agent_id": address,
            "request_id": request_id, "text": "local RPC message",
        });
        let denied = json!({
            "state":"failed", "delivered":false, "request_id":request_id,
            "agent_id":address, "reason":"recipient_unavailable"
        });
        let refused = rpc(&control, "team.mesh.send_published_for", message.clone()).await;
        assert_eq!(refused["result"], denied);
        let unapproved_fingerprint = blake3::hash(&public_key).to_hex().to_string();
        for fingerprint in ["malformed", unapproved_fingerprint.as_str()] {
            message["verified_fingerprint"] = json!(fingerprint);
            let refused = rpc(&control, "team.mesh.send_published_for", message.clone()).await;
            assert_eq!(refused["result"], denied, "fingerprint {fingerprint}");
        }
        message["verified_fingerprint"] = json!(fingerprint);
        let accepted = rpc(&control, "team.mesh.send_published_for", message).await;
        assert_eq!(accepted["result"], json!({
            "state":"submitted", "delivered":false, "request_id":request_id, "agent_id":address
        }));
        assert_recorded(&local_root.join("accepted.txt"), fingerprint, &request_id, "local RPC message").await;
    })
    .await
    .expect("daemon proof test timed out");
}

/// Returns the body of a published message after checking that the
/// daemon's origin header comes first.
fn published_body(text: &str) -> String {
    assert!(
        text.starts_with("[term-mesh] This message came from a session on another host"),
        "published message has no origin header: {text:?}"
    );
    let (_, framed) = text.split_once("--- begin message ").unwrap();
    let (boundary, rest) = framed.split_once(" ---\n").unwrap();
    rest.strip_suffix(&format!("\n--- end message {boundary} ---"))
        .unwrap_or_else(|| panic!("body does not end at boundary {boundary}: {text:?}"))
        .to_owned()
}

async fn assert_recorded(path: &Path, fingerprint: &str, request_id: &str, body: &str) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    loop {
        if let Ok(content) = std::fs::read_to_string(path) {
            if content.ends_with('\n') {
                let text = content.strip_suffix('\n').unwrap();
                assert!(
                    text.contains(&format!("(verified): {fingerprint}\n")),
                    "{text}"
                );
                assert!(
                    text.contains(&format!("Request id: {request_id}\n")),
                    "{text}"
                );
                assert_eq!(published_body(text), body);
                break;
            }
        }
        assert!(
            tokio::time::Instant::now() < deadline,
            "managed stdin was never recorded"
        );
        sleep(Duration::from_millis(20)).await;
    }
}

async fn peer_for_key(path: &Path, key: &SigningKey) -> UnixStream {
    let (mut stream, challenge) = challenge(path, true).await;
    let public_key = key.verifying_key().to_bytes();
    let mut message = b"term-mesh/mesh-host-proof/v1\0".to_vec();
    message.extend_from_slice(&public_key);
    message.extend_from_slice(&challenge.mesh_host_public_key);
    message.extend_from_slice(&challenge.nonce);
    assert!(
        authenticate(
            &mut stream,
            Auth {
                method: "mesh-host-ed25519-v1".into(),
                token_id: public_key.to_vec(),
                signature: key.sign(&message).to_bytes().to_vec(),
            }
        )
        .await
    );
    stream
}

async fn wait_for_turns(root: &Path, expected: usize) -> Vec<String> {
    let path = root.join("turns.jsonl");
    let until = tokio::time::Instant::now() + Duration::from_secs(4);
    loop {
        let log = std::fs::read_to_string(&path).unwrap_or_default();
        let complete = log.rsplit_once('\n').map_or("", |(complete, _)| complete);
        let messages: Vec<_> = complete
            .lines()
            .map(|line| {
                let record: Value = serde_json::from_str(line).unwrap();
                record["message"]["content"]
                    .as_str()
                    .unwrap()
                    .trim_end()
                    .to_owned()
            })
            .collect();
        assert!(messages.len() <= expected, "unexpected turns: {messages:?}");
        if messages.len() == expected {
            return messages;
        }
        assert!(
            tokio::time::Instant::now() < until,
            "turns did not arrive: {messages:?}"
        );
        sleep(Duration::from_millis(20)).await;
    }
}

#[tokio::test]
async fn five_busy_senders_preserve_team_order_and_reject_published_input() {
    timeout(Duration::from_secs(30), async {
        const SENDERS: usize = 5;
        const PER_SENDER: usize = 2;
        let root = tempfile::Builder::new().prefix("tm-busy-").tempdir_in("/tmp").unwrap();
        let root = root.path();
        let (_daemon, control, peer) = start_fixture(root).await;
        let recorder = root.join("claude");
        std::fs::write(&recorder, r#"#!/bin/sh
n=0
while IFS= read -r line; do
    n=$((n + 1))
    printf '%s\n' "$line" >> turns.jsonl
    polls=0
    while [ ! -f "release-$n" ]; do
        polls=$((polls + 1))
        [ "$polls" -lt 1000 ] || exit 1
        sleep 0.01
    done
    printf '{"type":"result","subtype":"success"}\n'
done
"#).unwrap();
        std::fs::set_permissions(&recorder, std::fs::Permissions::from_mode(0o700)).unwrap();
        let team_root = root.join("team");
        let published_root = root.join("published");
        std::fs::create_dir(&team_root).unwrap();
        std::fs::create_dir(&published_root).unwrap();

        let team = rpc(&control, "headless.create_team", json!({
            "team_name":"load", "working_directory": team_root,
            "agents":[{"name":"receiver", "cli":"claude", "cli_path":recorder}],
        })).await;
        assert!(team["error"].is_null(), "{team}");
        let mut seed = legacy_peer(&peer).await;
        assert!(team_call(&mut seed, 3, "team.send", json!({
            "team_name":"load", "agent_name":"receiver", "text":"seed",
        })).await.ok);
        assert_eq!(wait_for_turns(&team_root, 1).await, ["seed"]);

        let barrier = std::sync::Arc::new(tokio::sync::Barrier::new(SENDERS));
        let mut tasks = tokio::task::JoinSet::new();
        for sender in 0..SENDERS {
            let peer = peer.clone();
            let barrier = barrier.clone();
            tasks.spawn(async move {
                let signing = SigningKey::from_bytes(&[30 + sender as u8; 32]);
                let mut stream = peer_for_key(&peer, &signing).await;
                barrier.wait().await;
                for index in 0..PER_SENDER {
                    let reply = team_call(&mut stream, 3 + index as u64, "team.send", json!({
                        "team_name":"load", "agent_name":"receiver", "text":format!("{sender}:{index}"),
                    })).await;
                    assert!(reply.ok, "{reply:?}");
                }
            });
        }
        while let Some(result) = tasks.join_next().await { result.unwrap(); }
        assert_eq!(wait_for_turns(&team_root, 1).await, ["seed"]);
        let total = 1 + SENDERS * PER_SENDER;
        for index in 1..total {
            std::fs::write(team_root.join(format!("release-{index}")), "").unwrap();
            wait_for_turns(&team_root, index + 1).await;
        }
        let recorded = wait_for_turns(&team_root, total).await;
        for sender in 0..SENDERS {
            let messages: Vec<_> = recorded.iter().filter(|text| text.starts_with(&format!("{sender}:"))).cloned().collect();
            assert_eq!(messages, [format!("{sender}:0"), format!("{sender}:1")]);
        }
        std::fs::write(team_root.join(format!("release-{total}")), "").unwrap();
        assert!(team_call(&mut seed, 4, "team.send", json!({
            "team_name":"load", "agent_name":"receiver", "text":"queue drained",
        })).await.ok);
        let drained = wait_for_turns(&team_root, total + 1).await;
        assert_eq!(&drained[..total], recorded.as_slice());
        assert_eq!(drained[total], "queue drained");
        std::fs::write(team_root.join(format!("release-{}", total + 1)), "").unwrap();

        let spawned = rpc(&control, "headless.spawn", json!({
            "name":"outside", "team_name":"", "working_directory":published_root,
            "cli":"claude", "cli_path":recorder,
        })).await;
        let id = spawned["result"]["id"].as_str().unwrap();
        let mut peers = Vec::new();
        for sender in 0..SENDERS {
            let signing = SigningKey::from_bytes(&[40 + sender as u8; 32]);
            let stream = peer_for_key(&peer, &signing).await;
            let fingerprint = blake3::hash(signing.verifying_key().as_bytes()).to_hex().to_string();
            let grant = rpc(&control, "team.mesh.publish", json!({
                "agent_id":id, "confirmed_fingerprint":fingerprint, "lookup":false, "send":true,
                "ttl_seconds": if sender == 0 { 1 } else { 3600 },
            })).await;
            let address = grant["result"]["recipient_id"].as_str().unwrap().to_owned();
            peers.push((stream, address));
        }

        let payload = |address: &str, text| json!({
            "scope":"published", "delivery_mode":"mesh", "agent_id":address,
            "request_id":uuid::Uuid::new_v4().to_string(), "text":text,
        });
        let (stream, address) = &mut peers[2];
        assert!(team_call(stream, 3, "team.send", payload(address, "seed")).await.ok);
        assert_eq!(wait_for_turns(&published_root, 1).await.iter().map(|text| published_body(text)).collect::<Vec<_>>(), ["seed"]);

        let barrier = std::sync::Arc::new(tokio::sync::Barrier::new(SENDERS + 1));
        let mut tasks = tokio::task::JoinSet::new();
        for (sender, (mut stream, address)) in peers.into_iter().enumerate() {
            let barrier = barrier.clone();
            tasks.spawn(async move {
                barrier.wait().await;
                let reply = team_call(&mut stream, 4, "team.send", payload(&address, "busy attempt")).await;
                assert!(!reply.ok, "{reply:?}");
                if sender < 2 {
                    assert!(matches!(reply.error_message.as_str(), "recipient_busy" | "recipient_unavailable"), "{reply:?}");
                } else {
                    assert_eq!(reply.error_message, "recipient_busy");
                }
                (sender, stream, address)
            });
        }
        barrier.wait().await;
        // Requests above race the revoke. The recipient remains busy, so
        // even an attempt admitted before revocation must write no bytes.
        let signing = SigningKey::from_bytes(&[41; 32]);
        let revoked_fingerprint = blake3::hash(signing.verifying_key().as_bytes()).to_hex().to_string();
        let revoked = rpc(&control, "team.mesh.revoke", json!({
            "agent_id":id, "confirmed_fingerprint":revoked_fingerprint
        })).await;
        assert_eq!(revoked["result"]["revoked"], true);
        let mut peers = Vec::new();
        while let Some(result) = tasks.join_next().await { peers.push(result.unwrap()); }
        sleep(Duration::from_millis(1100)).await;
        std::fs::write(published_root.join("release-1"), "").unwrap();
        for (sender, mut stream, address) in peers {
            if sender < 2 {
                let reply = team_call(&mut stream, 5, "team.send", payload(&address, "after cutoff")).await;
                assert!(!reply.ok, "{reply:?}");
                assert_eq!(reply.error_message, "recipient_unavailable");
            }
        }
        sleep(Duration::from_millis(100)).await;
        assert_eq!(wait_for_turns(&published_root, 1).await.iter().map(|text| published_body(text)).collect::<Vec<_>>(), ["seed"]);
        assert_eq!(wait_for_turns(&team_root, total + 1).await, drained);
        assert!(rpc(&control, "headless.terminate", json!({"agent_id":id})).await["error"].is_null());
        assert!(rpc(&control, "headless.destroy_team", json!({"team_name":"load"})).await["error"].is_null());
    }).await.expect("concurrent mesh test timed out");
}

async fn legacy_peer(path: &Path) -> UnixStream {
    let (mut stream, _) = challenge(path, false).await;
    assert!(
        authenticate(
            &mut stream,
            Auth {
                method: "ssh-passthrough".into(),
                ..Default::default()
            }
        )
        .await
    );
    stream
}
