//! `tm-agent create --headless` creates the team in the daemon only, so the
//! app answers `team.status` and `team.destroy` with `not_found`. These tests
//! run the real binary against a fake app socket and a fake daemon socket.

use std::io::{BufRead, BufReader, ErrorKind, Write};
use std::os::unix::net::UnixListener;
use std::path::Path;
use std::process::{Command, Output};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use serde_json::{json, Value};

type Responder = fn(&str) -> Value;

/// Answers one line-delimited JSON request per connection until the test
/// ends. Records every method it was asked for.
fn serve(sock: &Path, respond: Responder) -> Arc<Mutex<Vec<String>>> {
    let listener = UnixListener::bind(sock).expect("bind");
    listener.set_nonblocking(true).expect("nonblocking");
    let methods = Arc::new(Mutex::new(Vec::new()));
    let seen = methods.clone();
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
                let method = request["method"].as_str().unwrap_or("").to_string();
                seen.lock().unwrap().push(method.clone());
                let mut reply = respond(&method);
                reply["id"] = request["id"].clone();
                let mut stream = reader.into_inner();
                let _ = stream.write_all(format!("{reply}\n").as_bytes());
            }
            Err(error) if error.kind() == ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(5));
            }
            Err(_) => return,
        }
    });
    methods
}

fn app_without_the_team(method: &str) -> Value {
    match method {
        "team.status" | "team.destroy" => {
            json!({ "ok": false, "error": { "code": "not_found", "message": "Team not found" } })
        }
        _ => json!({ "ok": true, "result": {} }),
    }
}

fn daemon_with_headless_team(method: &str) -> Value {
    match method {
        "headless.list" => json!({ "result": [
            { "id": "explorer@l1235", "name": "explorer", "team_name": "l1235", "status": "running" },
            { "id": "other@x", "name": "other", "team_name": "x", "status": "running" },
        ]}),
        "headless.destroy_team" => json!({ "result": {
            "status": "ok", "team_uuid": "5900dfb0", "archived_path": "/tmp/archive.json" } }),
        _ => json!({ "result": {} }),
    }
}

fn daemon_without_teams(method: &str) -> Value {
    match method {
        "headless.list" => json!({ "result": [] }),
        "headless.destroy_team" => {
            json!({ "error": { "code": -32000, "message": "team_not_found: l1235" } })
        }
        _ => json!({ "result": {} }),
    }
}

struct Run {
    output: Output,
    json: Value,
    daemon_methods: Vec<String>,
}

fn run(args: &[&str], daemon: Responder) -> Run {
    let dir = tempfile::tempdir().expect("tempdir");
    let app_sock = dir.path().join("app.sock");
    let daemon_sock = dir.path().join("daemon.sock");
    serve(&app_sock, app_without_the_team);
    let daemon_methods = serve(&daemon_sock, daemon);
    let output = Command::new(env!("CARGO_BIN_EXE_tm-agent"))
        .args(args)
        .env_clear()
        .env("PATH", std::env::var_os("PATH").unwrap_or_default())
        .env("HOME", dir.path())
        .env("TMPDIR", dir.path())
        .env("TERMMESH_SOCKET", &app_sock)
        .env("TERMMESH_DAEMON_UNIX_PATH", &daemon_sock)
        .env("TERMMESH_TEAM", "l1235")
        .output()
        .expect("run tm-agent");
    let stdout = String::from_utf8_lossy(&output.stdout);
    let json = serde_json::from_str(stdout.trim()).unwrap_or_else(|error| {
        panic!(
            "{args:?}: stdout is not JSON ({error})\nstdout: {stdout}\nstderr: {}",
            String::from_utf8_lossy(&output.stderr)
        )
    });
    let daemon_methods = daemon_methods.lock().unwrap().clone();
    Run {
        output,
        json,
        daemon_methods,
    }
}

#[test]
fn status_of_a_headless_team_lists_its_daemon_agents() {
    let run = run(&["status"], daemon_with_headless_team);
    assert_eq!(run.json["ok"], json!(true), "{}", run.json);
    assert_eq!(run.json["result"]["headless"], json!(true));
    let agents = run.json["result"]["agents"].as_array().unwrap();
    assert_eq!(agents.len(), 1);
    assert_eq!(agents[0]["name"], json!("explorer"));
    assert!(run.json["result"]["version"].is_object());
    assert!(run.daemon_methods.iter().any(|m| m == "headless.list"));
}

#[test]
fn status_of_an_unknown_team_is_still_not_found() {
    let run = run(&["status"], daemon_without_teams);
    assert_eq!(run.json["ok"], json!(false), "{}", run.json);
    assert_eq!(run.json["error"]["code"], json!("not_found"));
}

#[test]
fn destroy_of_a_headless_team_reports_success() {
    let run = run(&["destroy"], daemon_with_headless_team);
    assert!(run.output.status.success(), "{}", run.json);
    assert_eq!(run.json["ok"], json!(true), "{}", run.json);
    assert_eq!(run.json["result"]["headless"], json!(true));
    assert_eq!(run.json["result"]["team_uuid"], json!("5900dfb0"));
    assert!(run
        .daemon_methods
        .iter()
        .any(|m| m == "headless.destroy_team"));
}

#[test]
fn destroy_of_an_unknown_team_is_still_not_found() {
    let run = run(&["destroy"], daemon_without_teams);
    assert_eq!(run.json["ok"], json!(false), "{}", run.json);
    assert_eq!(run.json["error"]["code"], json!("not_found"));
}
