//! A bare `tm-agent reply` from a pane with a panel id but no agent identity
//! (`TERMMESH_AGENT_NAME`, `TERMMESH_AGENT_INSTANCE_ID`) looks its sender up
//! by that panel. These tests run the real binary against a fake app socket
//! and read the sender the reply reported.

use std::io::{BufRead, BufReader, ErrorKind, Write};
use std::os::unix::net::UnixListener;
use std::path::Path;
use std::process::{Command, Output};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use serde_json::{json, Value};

const TEAM: &str = "ws-0123abcd";
const LEADER_PANEL: &str = "11111111-1111-1111-1111-111111111111";
const MEMBER_PANEL: &str = "22222222-2222-2222-2222-222222222222";

/// Answers one line-delimited JSON request per connection with
/// `team.status` returning `agents`, and success for everything else.
fn serve(sock: &Path, agents: Value) -> Arc<Mutex<Vec<Value>>> {
    let listener = UnixListener::bind(sock).expect("bind");
    listener.set_nonblocking(true).expect("nonblocking");
    let requests = Arc::new(Mutex::new(Vec::new()));
    let seen = requests.clone();
    thread::spawn(move || loop {
        match listener.accept() {
            Ok((stream, _)) => {
                stream.set_nonblocking(false).ok();
                let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
                let mut reader = BufReader::new(stream);
                let mut line = String::new();
                if reader.read_line(&mut line).unwrap_or(0) == 0 {
                    continue;
                }
                let Ok(request) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let mut reply = match request["method"].as_str() {
                    Some("team.status") => {
                        json!({ "ok": true, "result": { "team_name": TEAM, "agents": agents } })
                    }
                    _ => json!({ "ok": true, "result": {} }),
                };
                reply["id"] = request["id"].clone();
                seen.lock().unwrap().push(request);
                let mut stream = reader.into_inner();
                let _ = stream.write_all(format!("{reply}\n").as_bytes());
            }
            Err(error) if error.kind() == ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(5));
            }
            Err(_) => return,
        }
    });
    requests
}

fn agent(name: &str, panel: &str, instance: &str) -> Value {
    json!({ "name": name, "panel_id": panel, "agent_instance_id": instance })
}

/// Runs a bare reply from `panel` with no agent identity in the environment.
fn reply_from_panel(panel: &str, agents: Value) -> (Output, Vec<Value>) {
    let dir = tempfile::Builder::new()
        .prefix("tm-adopted-reply-")
        .tempdir_in("/tmp")
        .expect("tempdir");
    let socket = dir.path().join("term-mesh.sock");
    let requests = serve(&socket, agents);
    let output = Command::new(env!("CARGO_BIN_EXE_tm-agent"))
        .args([
            "--team",
            TEAM,
            "reply",
            "STATUS: DONE\nSUMMARY: adopted reply test",
        ])
        .env_clear()
        .env("HOME", dir.path())
        .env("TMPDIR", dir.path())
        .env("TERMMESH_SOCKET_PATH", &socket)
        .env("TERMMESH_DAEMON_SOCKET", &socket)
        .env("TERMMESH_PANEL_ID", panel)
        .output()
        .expect("run tm-agent");
    let requests = requests.lock().unwrap().clone();
    (output, requests)
}

fn reported_senders(requests: &[Value]) -> Vec<String> {
    requests
        .iter()
        .filter(|request| request["method"] == "team.report")
        .map(|request| {
            request["params"]["agent_name"]
                .as_str()
                .unwrap_or("")
                .to_string()
        })
        .collect()
}

#[test]
fn an_adopted_member_replies_under_its_own_name() {
    let (_output, requests) = reply_from_panel(
        MEMBER_PANEL,
        json!([
            agent("local-1", MEMBER_PANEL, "I1"),
            agent("mac-sub", "33333333-3333-3333-3333-333333333333", "I2")
        ]),
    );
    assert_eq!(reported_senders(&requests), ["local-1"]);
}

/// A leader pane, as `/team-up` leaves it, is the team's `leaderPanelId` and
/// not an agent. Its bare reply goes out under the default sender, exactly as
/// before adopted panes existed.
#[test]
fn a_team_up_leader_pane_keeps_the_default_sender() {
    let (_output, requests) =
        reply_from_panel(LEADER_PANEL, json!([agent("executor", MEMBER_PANEL, "I1")]));
    assert_eq!(reported_senders(&requests), ["anonymous"]);
}

#[test]
fn two_members_on_one_panel_refuse_the_reply() {
    let (output, requests) = reply_from_panel(
        MEMBER_PANEL,
        json!([
            agent("a", MEMBER_PANEL, "I1"),
            agent("b", MEMBER_PANEL, "I2")
        ]),
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(!output.status.success());
    assert!(stderr.contains("matches 2 members"), "{stderr}");
    assert!(reported_senders(&requests).is_empty(), "{requests:?}");
}
