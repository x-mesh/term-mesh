//! A reply whose header says `TASK: none` closes no task, even when its sender
//! has exactly one open. These tests run the real binary against a fake app
//! socket and read the requests it sent.

use std::io::{BufRead, BufReader, ErrorKind, Write};
use std::os::unix::net::UnixListener;
use std::path::Path;
use std::process::{Command, Output};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use serde_json::{json, Value};

const TEAM: &str = "ws-0123abcd";
const OPEN_TASK: &str = "open-task";
const TASKLESS: &str =
    "STATUS: DONE\nTASK: none\nFILES: none\nVERIFY: n/a\nNEXT: NONE\nFULL_REPORT: n/a\n\nthe answer";
const BARE: &str =
    "STATUS: DONE\nFILES: none\nVERIFY: n/a\nNEXT: NONE\nFULL_REPORT: n/a\n\nthe answer";

/// Answers one line-delimited JSON request per connection. The sender has one
/// open task, which is what a bare reply closes.
fn serve(sock: &Path) -> Arc<Mutex<Vec<Value>>> {
    let listener = UnixListener::bind(sock).expect("bind");
    listener.set_nonblocking(true).expect("nonblocking");
    let requests = Arc::new(Mutex::new(Vec::new()));
    let seen = requests.clone();
    let task = json!({
        "id": OPEN_TASK, "status": "assigned", "assignee": "executor",
        "agent_instance_id": "I1", "attempt": 1,
    });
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
                    Some("team.task.list") => {
                        json!({ "ok": true, "result": { "tasks": [task] } })
                    }
                    Some("team.task.get") => json!({ "ok": true, "result": task }),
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

struct Reply {
    output: Output,
    requests: Vec<Value>,
    alias: Option<String>,
    task_file: bool,
}

impl Reply {
    fn sent(&self, method: &str) -> Vec<&Value> {
        self.requests
            .iter()
            .filter(|request| request["method"] == method)
            .map(|request| &request["params"])
            .collect()
    }
}

fn reply(args: &[&str]) -> Reply {
    let dir = tempfile::Builder::new()
        .prefix("tm-taskless-reply-")
        .tempdir_in("/tmp")
        .expect("tempdir");
    let socket = dir.path().join("term-mesh.sock");
    let requests = serve(&socket);
    let output = Command::new(env!("CARGO_BIN_EXE_tm-agent"))
        .args(["--team", TEAM, "reply"])
        .args(args)
        .env_clear()
        .env("HOME", dir.path())
        .env("TMPDIR", dir.path())
        .env("TERMMESH_SOCKET_PATH", &socket)
        .env("TERMMESH_DAEMON_SOCKET", &socket)
        .env("TERMMESH_AGENT_NAME", "executor")
        .env("TERMMESH_AGENT_INSTANCE_ID", "I1")
        .output()
        .expect("run tm-agent");
    let results = dir.path().join(".term-mesh/results").join(TEAM);
    let requests = requests.lock().unwrap().clone();
    Reply {
        output,
        requests,
        alias: std::fs::read_to_string(results.join("executor-I1-reply.md")).ok(),
        task_file: results.join(format!("{OPEN_TASK}.md")).exists(),
    }
}

#[test]
fn a_taskless_reply_is_recorded_and_leaves_the_only_open_task_alone() {
    let reply = reply(&[TASKLESS]);
    let stderr = String::from_utf8_lossy(&reply.output.stderr);
    assert!(reply.output.status.success(), "{stderr}");
    assert!(
        stderr.contains("reply recorded (no task to close)"),
        "{stderr}"
    );
    assert!(reply.sent("team.task.update").is_empty());
    let reports = reply.sent("team.report");
    assert_eq!(reports.len(), 1);
    assert!(reports[0]["task_id"].is_null(), "{}", reports[0]);
    assert_eq!(reply.sent("team.message.post").len(), 1);
    assert!(reply
        .alias
        .as_deref()
        .is_some_and(|text| text.contains("the answer")));
    assert!(!reply.task_file);
}

#[test]
fn a_reply_without_the_line_still_closes_the_only_open_task() {
    let reply = reply(&[BARE]);
    assert!(reply.output.status.success());
    let updates = reply.sent("team.task.update");
    assert_eq!(updates.len(), 1);
    assert_eq!(updates[0]["task_id"], OPEN_TASK);
    assert_eq!(reply.sent("team.report")[0]["task_id"], OPEN_TASK);
}

#[test]
fn an_explicit_task_id_wins_over_the_line() {
    let reply = reply(&["--task-id", OPEN_TASK, TASKLESS]);
    assert!(reply.output.status.success());
    assert_eq!(reply.sent("team.task.update")[0]["task_id"], OPEN_TASK);
}
