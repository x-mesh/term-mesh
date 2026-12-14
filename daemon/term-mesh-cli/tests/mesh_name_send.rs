use serde_json::{json, Value};
use std::io::{BufRead, BufReader, ErrorKind, Write};
use std::os::unix::net::UnixListener;
use std::process::{Command, Output};
use std::thread;
use std::time::{Duration, Instant};

fn run_cli_request(
    args: &[&str],
    request_count: usize,
    mut reply_to: impl FnMut(&Value) -> Option<Value> + Send + 'static,
) -> (Output, Vec<Value>) {
    let dir = tempfile::Builder::new()
        .prefix("tm-mesh-name-")
        .tempdir_in("/tmp")
        .expect("tempdir");
    let socket = dir.path().join("term-mesh.sock");
    let listener = UnixListener::bind(&socket).expect("bind mock app");
    listener
        .set_nonblocking(true)
        .expect("nonblocking listener");

    let server = thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(10);
        let mut requests: Vec<Value> = Vec::new();
        while requests.len() < request_count {
            assert!(Instant::now() < deadline, "mock app got only {requests:?}");
            let (mut stream, _) = match listener.accept() {
                Ok(connection) => connection,
                Err(error) if error.kind() == ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(10));
                    continue;
                }
                Err(error) => panic!("accept: {error}"),
            };
            stream.set_nonblocking(false).expect("blocking stream");
            let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
            let mut line = String::new();
            if BufReader::new(&stream)
                .read_line(&mut line)
                .expect("request")
                == 0
            {
                continue;
            }
            let request: Value = serde_json::from_str(&line).expect("JSON request");
            if let Some(result) = reply_to(&request) {
                let reply = json!({"id":request["id"],"ok":true,"result":result});
                writeln!(stream, "{reply}").expect("reply");
            }
            requests.push(request);
        }
        requests
    });

    let output = Command::new(env!("CARGO_BIN_EXE_tm-agent"))
        .args(["--team", "team", "send"])
        .args(args)
        .env_clear()
        .env("HOME", dir.path())
        .env("TMPDIR", dir.path())
        .env("TERMMESH_SOCKET_PATH", &socket)
        .env("TERMMESH_DAEMON_SOCKET", &socket)
        .output()
        .expect("run tm-agent");
    let requests = server.join().expect("mock app");
    (output, requests)
}

fn mesh_catalog() -> Value {
    json!({"recipients": [
        {"host":"peer-a","host_key":"key:a","agent_id":"instance-a","agent_name":"reviewer",
         "team_name":"team","can_receive":false,"unavailable_reason":"query_owning_host"},
        {"host":"peer-b","host_key":"key:b","agent_id":"reviewer","agent_name":"other",
         "team_name":"team","can_receive":false,"unavailable_reason":"query_owning_host"},
    ]})
}

fn run_mesh_request(args: &[&str], reply_id: &'static str) -> (Vec<Value>, Value) {
    let (output, requests) = run_cli_request(args, 2, move |request| {
        Some(match request["method"].as_str() {
            Some("team.recipients") => mesh_catalog(),
            Some("team.mesh.send") => json!({
                "state":"submitted", "request_id":reply_id,
                "agent_id":request["params"]["agent_id"],
            }),
            other => panic!("unexpected RPC: {other:?}"),
        })
    });
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let receipt: Value = serde_json::from_slice(&output.stdout).expect("CLI receipt");
    (requests, receipt)
}

#[test]
fn mesh_name_dispatches_the_named_recipient_instead_of_a_matching_id() {
    let (requests, receipt) =
        run_mesh_request(&["--mesh-name", "reviewer", "message"], "request-1");
    assert_eq!(requests[0]["method"], "team.recipients");
    assert_eq!(requests[1]["method"], "team.mesh.send");
    assert_eq!(
        requests[1]["params"],
        json!({"team_name":"team","agent_id":"instance-a","host_key":"key:a","text":"message"})
    );
    assert_eq!(receipt["state"], "submitted");
    assert_eq!(receipt["request_id"], "request-1");
}

#[test]
fn no_reply_tells_the_app_not_to_offer_an_answer() {
    let (requests, receipt) = run_mesh_request(
        &["--no-reply", "--mesh-name", "reviewer", "message"],
        "request-1",
    );
    assert_eq!(
        requests[1]["params"],
        json!({"team_name":"team","agent_id":"instance-a","host_key":"key:a",
               "text":"message","reply":false})
    );
    assert_eq!(receipt["reply_offered"], false);
}

#[test]
fn qualified_mesh_send_forwards_and_preserves_the_callers_uuid() {
    let id = "44DCECC3-DB10-43B1-AEF4-3145D61C293D";
    let (requests, receipt) = run_mesh_request(
        &["--request-id", id, "--", "peer-a/reviewer", "message"],
        id,
    );
    assert_eq!(requests[1]["method"], "team.mesh.send");
    assert_eq!(
        requests[1]["params"],
        json!({"team_name":"team","agent_id":"instance-a","host_key":"key:a",
               "text":"message","request_id":id})
    );
    assert_eq!(receipt["state"], "submitted");
    assert_eq!(receipt["request_id"], id);
}

#[test]
fn mesh_rpc_disconnect_keeps_the_supplied_request_id() {
    let id = "44DCECC3-DB10-43B1-AEF4-3145D61C293D";
    let (output, requests) = run_cli_request(
        &["--request-id", id, "peer-a/reviewer", "message"],
        3,
        |request| match request["method"].as_str() {
            Some("team.recipients") => Some(mesh_catalog()),
            Some("team.mesh.send") => None,
            Some("system.info") => Some(json!({})),
            other => panic!("unexpected RPC: {other:?}"),
        },
    );
    assert_eq!(output.status.code(), Some(1));
    assert_eq!(requests[0]["method"], "team.recipients");
    assert_eq!(requests[1]["method"], "team.mesh.send");
    assert_eq!(requests[1]["params"]["request_id"], id);
    assert_eq!(requests[2]["method"], "system.info");
    let receipt: Value = serde_json::from_slice(&output.stdout).expect("CLI receipt");
    assert_eq!(receipt["state"], "failed");
    assert_eq!(receipt["delivered"], false);
    assert_eq!(receipt["request_id"], id);
    assert!(receipt["reason"]
        .as_str()
        .is_some_and(|reason| !reason.is_empty()));
}

#[test]
fn legacy_send_with_request_id_is_rejected_before_dispatch() {
    let id = "44DCECC3-DB10-43B1-AEF4-3145D61C293D";
    let (output, requests) =
        run_cli_request(&["--request-id", id, "reviewer", "message"], 1, |request| {
            assert_eq!(request["method"], "system.info");
            Some(json!({}))
        });
    assert_eq!(output.status.code(), Some(1));
    assert_eq!(requests.len(), 1);
    let receipt: Value = serde_json::from_slice(&output.stdout).expect("CLI receipt");
    assert_eq!(receipt["state"], "failed");
    assert_eq!(receipt["reason"], "--request-id requires a mesh target");
    assert_eq!(receipt["request_id"], id);
}
