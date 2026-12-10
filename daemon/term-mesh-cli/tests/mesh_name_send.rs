use serde_json::{json, Value};
use std::io::{BufRead, BufReader, ErrorKind, Write};
use std::os::unix::net::UnixListener;
use std::process::Command;
use std::thread;
use std::time::{Duration, Instant};

fn run_mesh_request(args: &[&str], reply_id: &'static str) -> (Vec<Value>, Value) {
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
        while requests.len() < 2 {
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
            let result = match request["method"].as_str() {
                Some("team.recipients") => json!({"recipients": [
                    {"host":"peer-a","host_key":"key:a","agent_id":"instance-a","agent_name":"reviewer",
                     "team_name":"team","can_receive":false,"unavailable_reason":"query_owning_host"},
                    {"host":"peer-b","host_key":"key:b","agent_id":"reviewer","agent_name":"other",
                     "team_name":"team","can_receive":false,"unavailable_reason":"query_owning_host"},
                ]}),
                Some("team.mesh.send") => json!({
                    "state":"submitted", "request_id":reply_id,
                    "agent_id":request["params"]["agent_id"],
                }),
                other => panic!("unexpected RPC: {other:?}"),
            };
            let reply = json!({"id":request["id"],"ok":true,"result":result});
            writeln!(stream, "{reply}").expect("reply");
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
