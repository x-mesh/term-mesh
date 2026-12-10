//! A daemon that replaces itself with a new binary keeps its shells.
//!
//! Each test runs a real `term-meshd` with one declared surface whose shell
//! prints numbered lines for a few seconds, and replaces the daemon while it
//! prints. A second daemon runs the same shell and is left alone. The script
//! is deterministic, so the two surfaces must end up holding the same bytes
//! and showing the same screen: a byte lost, repeated or reordered by the
//! replacement, or a screen rebuilt wrong, is a difference between them.

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

const BUDGET: Duration = Duration::from_secs(60);
const LINES: usize = 6000;

struct Host {
    _home: tempfile::TempDir,
    root: PathBuf,
    child: Child,
}

impl Host {
    /// A daemon that shares nothing with the developer's own: the
    /// environment is cleared, and every path it derives hangs off a
    /// temporary `HOME`.
    fn start(extra_env: &[(&str, &str)]) -> Self {
        Self::start_binary(Path::new(OWN_BINARY), extra_env)
    }

    /// `start` with another copy of the daemon binary.
    fn start_binary(binary: &Path, extra_env: &[(&str, &str)]) -> Self {
        let home = tempfile::tempdir().expect("temp home");
        let root = home.path().to_path_buf();
        let script = root.join("emit.sh");
        std::fs::write(
            &script,
            format!(
                "stty -echo\n\
                 i=0\n\
                 while [ $i -lt {LINES} ]; do\n\
                 printf '\\033[3%dm#%05d# \\355\\225\\234\\352\\270\\200 line\\033[0m\\n' $((i%8)) $i\n\
                 i=$((i+1))\n\
                 if [ $((i%100)) -eq 0 ]; then sleep 0.05; fi\n\
                 done\n\
                 printf 'emit-done\\n'\n\
                 sleep 600\n"
            ),
        )
        .expect("write script");
        let journal = std::fs::File::create(root.join("daemon.log")).expect("daemon log");
        let journal_errors = journal.try_clone().expect("daemon log handle");
        let mut command = Command::new(binary);
        command
            .env_clear()
            .env("HOME", &root)
            .env("PATH", std::env::var("PATH").unwrap_or_default())
            .env("TERMMESH_DAEMON_UNIX_PATH", root.join("term-meshd.sock"))
            .env("TERMMESH_PEER_SOCKET", root.join("tm-peer.sock"))
            .env("TERMMESH_PEER_STATE_DIR", root.join("peer-state"))
            .env(
                "TERMMESH_PEER_SURFACES",
                format!("shell=sh {}", script.display()),
            )
            .env("TERMMESH_PEER_REPLAY_BYTES", "8388608")
            .env("TERM_MESH_HTTP_DISABLED", "1")
            .env("RUST_LOG", "term_meshd=info")
            .stdin(Stdio::null())
            .stdout(Stdio::from(journal))
            .stderr(Stdio::from(journal_errors));
        for (name, value) in extra_env {
            command.env(name, value);
        }
        let child = command.spawn().expect("term-meshd did not start");
        let host = Self {
            _home: home,
            root,
            child,
        };
        host.wait("the control socket", || {
            host.call("ping", json!({})).is_some()
        });
        host
    }

    fn journal(&self) -> String {
        std::fs::read_to_string(self.root.join("daemon.log")).unwrap_or_default()
    }

    /// One request. `None` when the daemon closed the connection without
    /// answering, which is what a daemon that replaced itself does.
    fn call(&self, method: &str, params: Value) -> Option<Value> {
        let stream = UnixStream::connect(self.root.join("term-meshd.sock")).ok()?;
        stream.set_read_timeout(Some(BUDGET)).ok()?;
        let mut writer = stream.try_clone().ok()?;
        let request = json!({"id": 1, "method": method, "params": params});
        writer.write_all(format!("{request}\n").as_bytes()).ok()?;
        let mut reply = String::new();
        BufReader::new(stream).read_line(&mut reply).ok()?;
        serde_json::from_str(&reply).ok()
    }

    fn wait(&self, what: &str, mut done: impl FnMut() -> bool) {
        let deadline = Instant::now() + BUDGET;
        while Instant::now() < deadline {
            if done() {
                return;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        panic!("timed out waiting for {what}\n{}", self.journal());
    }

    /// The declared surface, as `peer.surface_probe` describes it.
    fn surface(&self) -> Option<Value> {
        let reply = self.call("peer.surface_probe", json!({}))?;
        let result = reply.get("result")?;
        let mut surface = result
            .get("surfaces")?
            .as_array()?
            .iter()
            .find(|surface| surface["title"] == "shell")?
            .clone();
        surface["instance_id"] = result["instance_id"].clone();
        Some(surface)
    }

    fn wait_for_output(&self, bytes: u64) -> Value {
        let mut seen = Value::Null;
        self.wait("output under way", || {
            self.surface().is_some_and(|surface| {
                let enough = surface["byte_seq"].as_u64().unwrap_or(0) >= bytes;
                seen = surface;
                enough
            })
        });
        seen
    }

    /// The surface once its shell has printed everything.
    fn finished(&self) -> Value {
        self.wait("the shell's last line", || {
            self.surface().is_some_and(|surface| {
                surface["screen_text"]
                    .as_str()
                    .is_some_and(|text| text.contains("emit-done"))
            })
        });
        self.surface().expect("probe")
    }

    fn status(&self) -> Value {
        self.call("daemon.status", json!({})).expect("status")["result"].clone()
    }

    fn replace_with(&self, binary: &str) -> Option<Value> {
        self.call("daemon.replace", json!({"binary": binary}))
    }
}

impl Drop for Host {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// What the shell writes, as the PTY delivers it.
fn expected_output() -> Vec<u8> {
    let mut out = Vec::new();
    for i in 0..LINES {
        out.extend_from_slice(format!("\x1b[3{}m#{i:05}# 한글 line\x1b[0m\r\n", i % 8).as_bytes());
    }
    out.extend_from_slice(b"emit-done\r\n");
    out
}

/// The surface holds every byte the shell wrote, once and in order, and
/// shows the screen an undisturbed one shows.
fn assert_same_as_undisturbed(surface: &Value, undisturbed: &Value) {
    let expected = expected_output();
    assert_eq!(surface["ring_start"], 0, "the ring kept everything");
    assert_eq!(surface["byte_seq"], expected.len());
    assert_eq!(
        surface["ring_blake3"],
        blake3::hash(&expected).to_hex().to_string(),
        "the ring's bytes are not what the shell wrote"
    );
    assert_eq!(surface["ring_blake3"], undisturbed["ring_blake3"]);
    assert_eq!(surface["screen_text"], undisturbed["screen_text"]);
    let text = surface["screen_text"].as_str().expect("screen text");
    assert!(
        text.contains(&format!("#{:05}# 한글 line", LINES - 1)),
        "{text}"
    );
}

const OWN_BINARY: &str = env!("CARGO_BIN_EXE_term-meshd");

#[test]
fn a_replaced_daemon_keeps_its_shell_and_every_byte() {
    let undisturbed = Host::start(&[]);
    let host = Host::start(&[]);
    let before = host.wait_for_output(30_000);
    let daemon_pid = host.status()["pid"].clone();
    let image_started = host.status()["image_started_at_ms"].clone();
    assert!(image_started.as_u64().is_some(), "{image_started}");
    assert_eq!(host.status()["adopted_surfaces"], Value::Null);

    let reply = host.replace_with(OWN_BINARY);
    assert_eq!(reply, None, "a daemon that replaced itself does not answer");
    host.wait("the new image", || host.call("ping", json!({})).is_some());

    let status = host.status();
    assert_eq!(status["pid"], daemon_pid, "same process");
    // The pid stays, so the start time is what tells the new image apart.
    assert_ne!(status["image_started_at_ms"], image_started, "a new image");
    assert_eq!(status["adopted_surfaces"], 1, "{}", host.journal());
    let after = host.surface().expect("probe");
    assert_eq!(after["pid"], before["pid"], "same shell");
    assert_eq!(after["instance_id"], before["instance_id"]);
    assert_eq!(after["live"], true);
    assert!(
        after["byte_seq"].as_u64() < Some((LINES * 20) as u64),
        "the shell was still printing when the daemon was replaced"
    );

    assert_same_as_undisturbed(&host.finished(), &undisturbed.finished());
    let state = host.root.join("peer-state");
    let left: Vec<_> = std::fs::read_dir(&state)
        .expect("state dir")
        .filter_map(|entry| entry.ok())
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .filter(|name| name.starts_with("daemon-handoff"))
        .collect();
    assert_eq!(left, [""; 0], "the handoff file is removed once read");
}

#[test]
fn a_second_replacement_carries_on_from_the_first() {
    let undisturbed = Host::start(&[]);
    let host = Host::start(&[]);
    let before = host.wait_for_output(30_000);
    assert_eq!(host.replace_with(OWN_BINARY), None);
    host.wait("the new image", || host.call("ping", json!({})).is_some());
    host.wait_for_output(60_000);
    assert_eq!(host.replace_with(OWN_BINARY), None);
    host.wait("the third image", || host.call("ping", json!({})).is_some());
    assert_eq!(host.surface().expect("probe")["pid"], before["pid"]);
    assert_same_as_undisturbed(&host.finished(), &undisturbed.finished());
}

/// A binary that cannot read this daemon's handoff is found out before the
/// daemon gives anything up.
#[test]
fn a_binary_that_fails_the_check_leaves_the_daemon_untouched() {
    let undisturbed = Host::start(&[]);
    let host = Host::start(&[]);
    host.wait_for_output(30_000);
    let refusing = ["/usr/bin/false", "/bin/false"]
        .into_iter()
        .find(|path| std::path::Path::new(path).exists())
        .expect("a `false` binary");

    let reply = host.replace_with(refusing).expect("the daemon answers");
    let message = reply["error"]["message"].as_str().unwrap_or_default();
    assert!(
        message.contains("cannot read this daemon's handoff"),
        "{reply}"
    );
    // A program that exits zero whatever it is given has confirmed nothing.
    let agreeable = ["/usr/bin/true", "/bin/true"]
        .into_iter()
        .find(|path| std::path::Path::new(path).exists())
        .expect("a `true` binary");
    let reply = host.replace_with(agreeable).expect("the daemon answers");
    let message = reply["error"]["message"].as_str().unwrap_or_default();
    assert!(
        message.contains("did not confirm the handoff format"),
        "{reply}"
    );
    let reply = host.replace_with("relative/term-meshd").expect("answer");
    assert!(reply["error"]["message"]
        .as_str()
        .unwrap_or_default()
        .contains("absolute"));

    assert_eq!(host.status()["adopted_surfaces"], Value::Null);
    assert_same_as_undisturbed(&host.finished(), &undisturbed.finished());
}

/// The binary refuses a handoff of a format it was not built for, and says
/// which.
#[test]
fn the_binary_refuses_a_handoff_of_another_format() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("handoff.bin");
    let mut bytes = b"TMHNDOFF".to_vec();
    bytes.extend_from_slice(&u32::MAX.to_le_bytes());
    std::fs::write(&file, &bytes).unwrap();
    let output = Command::new(OWN_BINARY)
        .env_clear()
        .arg("--check-handoff")
        .arg(&file)
        .output()
        .expect("run term-meshd");
    assert_eq!(output.status.code(), Some(1));
    assert!(output.stdout.is_empty());
    let said = String::from_utf8_lossy(&output.stderr);
    assert!(said.contains(&format!("version {}", u32::MAX)), "{said}");
}

/// The readers are stopped and the handoff written, and then `exec` fails.
/// The daemon starts reading again where it stopped.
#[cfg(debug_assertions)]
#[test]
fn a_failed_exec_resumes_where_the_readers_stopped() {
    let undisturbed = Host::start(&[]);
    let host = Host::start(&[("TERMMESH_HANDOFF_FAIL_EXEC", "1")]);
    host.wait_for_output(30_000);
    let image_started = host.status()["image_started_at_ms"].clone();

    let reply = host.replace_with(OWN_BINARY).expect("the daemon answers");
    let message = reply["error"]["message"].as_str().unwrap_or_default();
    assert!(message.starts_with("exec "), "{reply}");

    assert_eq!(host.status()["adopted_surfaces"], Value::Null);
    assert_eq!(
        host.status()["image_started_at_ms"],
        image_started,
        "the same image"
    );
    assert_same_as_undisturbed(&host.finished(), &undisturbed.finished());
}

/// A headless agent in a turn keeps the daemon from being replaced. One
/// between turns does not: the replacement parks it and the new image
/// resumes it. An agent the user parked stays parked in the new image, which
/// takes its team over from disk and unparks it as the old image would have.
#[test]
fn a_replacement_parks_and_resumes_agents_between_turns() {
    let host = Host::start(&[]);
    host.wait_for_output(1);
    let cli = host.root.join("fake-cli.sh");
    // Never answers, so a message leaves the agent in its turn.
    std::fs::write(&cli, "#!/bin/sh\nexec cat >/dev/null 2>&1\n").expect("fake cli");
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    }
    let agent = |name: &str| {
        json!({"name": name, "agent_type": "executor", "cli": "claude", "model": "sonnet",
               "cli_path": cli.to_string_lossy()})
    };
    let created = host
        .call(
            "headless.create_team",
            json!({"team_name": "parked", "working_directory": host.root.to_string_lossy(),
                   "agents": [agent("a"), agent("b")]}),
        )
        .expect("create_team");
    assert!(created.get("result").is_some(), "{created}");
    assert!(
        host.status()["replace_blocker"].is_null(),
        "agents between turns do not hold the daemon: {}",
        host.status()
    );

    let sent = host
        .call(
            "headless.send",
            json!({"agent_id": "b@parked", "text": "work"}),
        )
        .expect("send");
    assert!(sent.get("result").is_some(), "{sent}");
    let refused = host
        .replace_with(OWN_BINARY)
        .expect("a refusal is answered");
    assert!(
        refused["error"]
            .to_string()
            .contains("1 headless agent(s) are running"),
        "{refused}"
    );
    // The app waits this out by reading the same reason from the status.
    assert_eq!(
        host.status()["replace_blocker"],
        "1 headless agent(s) are running"
    );
    let listed = host
        .call("headless.list", json!({"team_name": "parked"}))
        .expect("list")["result"]
        .clone();
    assert!(
        listed
            .as_array()
            .expect("agents")
            .iter()
            .all(|a| a["parked"] == false),
        "a refusal parks nothing: {listed}"
    );

    let parked = host
        .call(
            "headless.park_agent",
            json!({"team_name": "parked", "agent_name": "b"}),
        )
        .expect("park");
    assert!(parked.get("result").is_some(), "{parked}");
    assert!(
        host.status()["replace_blocker"].is_null(),
        "{}",
        host.status()
    );
    let image_started = host.status()["image_started_at_ms"].clone();
    assert_eq!(host.replace_with(OWN_BINARY), None, "{}", host.journal());
    host.wait("the new image", || {
        host.call("daemon.status", json!({}))
            .is_some_and(|reply| reply["result"]["image_started_at_ms"] != image_started)
    });

    let state = |name: &str| {
        host.call("headless.list", json!({"team_name": "parked"}))
            .and_then(|reply| {
                reply["result"]
                    .as_array()?
                    .iter()
                    .find(|a| a["name"] == name)
                    .cloned()
            })
    };
    host.wait("a to be resumed", || {
        state("a").is_some_and(|a| a["parked"] == false && a["status"] == "running")
    });
    assert_eq!(state("b").expect("b")["parked"], true, "{}", host.journal());

    let unparked = host
        .call(
            "headless.unpark_agent",
            json!({"team_name": "parked", "agent_name": "b"}),
        )
        .expect("unpark");
    assert_eq!(unparked["result"]["status"], "running", "{unparked}");
}

/// Kills the child if the test ends before the daemon does.
struct KillOnDrop(Child);

impl Drop for KillOnDrop {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// How many descriptors `pid` holds on the agent session database, as
/// `lsof` lists them; `None` where `lsof` does not run.
fn open_session_databases(pid: u64) -> Option<usize> {
    let output = Command::new("lsof")
        .args(["-n", "-P", "-p", &pid.to_string()])
        .output()
        .ok()?;
    Some(
        String::from_utf8_lossy(&output.stdout)
            .lines()
            .filter(|line| line.contains("agent_sessions.db"))
            .count(),
    )
}

/// An agent session lives in the session database, so a replacement keeps
/// it: the new image lists the same session and its process, terminates the
/// process group it recorded, and watches the session's worktree again.
#[test]
fn a_replacement_keeps_agent_sessions() {
    let host = Host::start(&[]);
    host.wait_for_output(1);
    let repo = host.root.join("repo");
    std::fs::create_dir_all(&repo).unwrap();
    for args in [
        vec!["init", "-q"],
        vec![
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            "init",
        ],
    ] {
        let status = Command::new("git")
            .args(&args)
            .current_dir(&repo)
            .env("HOME", &host.root)
            .status()
            .expect("git");
        assert!(status.success(), "git {args:?}");
    }
    let spawned = host
        .call(
            "agent.spawn",
            json!({"repo_path": repo.to_string_lossy(), "name": "kept"}),
        )
        .expect("spawn");
    let session = spawned["result"][0].clone();
    let id = session["id"].as_str().expect("session id").to_string();
    let worktree = session["worktree_path"]
        .as_str()
        .expect("worktree")
        .to_string();

    let mut process = {
        use std::os::unix::process::CommandExt;
        KillOnDrop(
            Command::new("sleep")
                .arg("600")
                .process_group(0)
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .expect("sleep"),
        )
    };
    let added = host
        .call(
            "agent.add_pid",
            json!({"session_id": id, "pid": process.0.id()}),
        )
        .expect("add_pid");
    assert!(added.get("result").is_some(), "{added}");
    assert!(
        host.status()["replace_blocker"].is_null(),
        "{}",
        host.status()
    );

    let pid = host.status()["pid"].as_u64().expect("pid");
    let databases_before = open_session_databases(pid);
    assert_ne!(databases_before, Some(0), "lsof sees the database");
    let image_started = host.status()["image_started_at_ms"].clone();
    assert_eq!(host.replace_with(OWN_BINARY), None, "{}", host.journal());
    host.wait("the new image", || {
        host.call("daemon.status", json!({}))
            .is_some_and(|reply| reply["result"]["image_started_at_ms"] != image_started)
    });
    // SQLite opens with O_CLOEXEC, so the new image holds only what it opened.
    assert_eq!(open_session_databases(pid), databases_before);

    let listed = host.call("agent.list", json!({})).expect("list");
    let kept = listed["result"]
        .as_array()
        .and_then(|sessions| sessions.iter().find(|s| s["id"] == id.as_str()))
        .cloned()
        .unwrap_or_else(|| panic!("{listed}"));
    assert_eq!(kept["tracked_pids"], json!([process.0.id()]), "{kept}");
    let watched = host.call("watcher.snapshot", json!({})).expect("snapshot");
    assert!(
        watched["result"]["watched_paths"]
            .as_array()
            .is_some_and(|paths| paths.iter().any(|p| p
                .as_str()
                .is_some_and(|p| Path::new(p).canonicalize().ok()
                    == Path::new(&worktree).canonicalize().ok()))),
        "{watched}"
    );

    let terminated = host
        .call("agent.terminate", json!({"id": id, "force": true}))
        .expect("terminate");
    assert!(terminated.get("result").is_some(), "{terminated}");
    host.wait("the session's process to end", || {
        process.0.try_wait().ok().flatten().is_some()
    });
}

/// A replacement that does not happen gives back the agents it parked.
#[test]
fn a_failed_replacement_resumes_the_agents_it_parked() {
    let host = Host::start(&[]);
    host.wait_for_output(1);
    let cli = host.root.join("fake-cli.sh");
    std::fs::write(&cli, "#!/bin/sh\nexec cat >/dev/null 2>&1\n").expect("fake cli");
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    }
    let created = host
        .call(
            "headless.create_team",
            json!({"team_name": "idle", "working_directory": host.root.to_string_lossy(),
                   "agents": [{"name": "a", "agent_type": "executor", "cli": "claude",
                               "model": "sonnet", "cli_path": cli.to_string_lossy()}]}),
        )
        .expect("create_team");
    assert!(created.get("result").is_some(), "{created}");
    let refusing = ["/usr/bin/false", "/bin/false"]
        .into_iter()
        .find(|path| std::path::Path::new(path).exists())
        .expect("a `false` binary");

    let reply = host.replace_with(refusing).expect("the daemon answers");
    assert!(
        reply["error"]["message"]
            .as_str()
            .unwrap_or_default()
            .contains("cannot read this daemon's handoff"),
        "{reply}"
    );
    let listed = host
        .call("headless.list", json!({"team_name": "idle"}))
        .expect("list")["result"]
        .clone();
    let a = &listed.as_array().expect("agents")[0];
    assert_eq!(a["parked"], false, "{listed}");
    assert_eq!(a["status"], "running", "{listed}");
    // It was parked for the attempt, not left alone.
    assert!(
        host.journal()
            .contains("resumed a@idle after the replacement"),
        "{}",
        host.journal()
    );
}

/// The app puts its bundle's `Resources/bin`, where the daemon lives, at the
/// front of the daemon's `PATH`. A replacement from another bundle swaps that
/// entry for the new binary's directory; the environment otherwise carries
/// over the exec unchanged.
#[test]
fn a_replacement_from_another_bundle_moves_path_with_it() {
    let bundles = tempfile::tempdir().expect("bundles");
    let old_bin = bundles.path().join("old.app/Contents/Resources/bin");
    let new_bin = bundles.path().join("new.app/Contents/Resources/bin");
    std::fs::create_dir_all(&old_bin).expect("old bundle");
    std::fs::create_dir_all(&new_bin).expect("new bundle");
    let old_daemon = old_bin.join("term-meshd");
    let new_daemon = new_bin.join("term-meshd");
    std::fs::copy(OWN_BINARY, &old_daemon).expect("old daemon");
    std::fs::copy(OWN_BINARY, &new_daemon).expect("new daemon");
    let path = format!("{}:/usr/bin:/bin", old_bin.display());
    let host = Host::start_binary(&old_daemon, &[("PATH", path.as_str())]);
    host.wait_for_output(1);
    let pid = host.status()["pid"].as_u64().expect("pid");
    let path_of = |pid: u64| {
        let out = std::process::Command::new("ps")
            .args(["-E", "-ww", "-o", "command=", "-p", &pid.to_string()])
            .output()
            .expect("ps");
        String::from_utf8_lossy(&out.stdout)
            .split(' ')
            .find_map(|word| {
                word.strip_prefix("PATH=")
                    .map(|path| path.trim_end().to_string())
            })
            .expect("the daemon's PATH")
    };
    assert_eq!(path_of(pid), path);

    let image_started = host.status()["image_started_at_ms"].clone();
    assert_eq!(
        host.replace_with(new_daemon.to_str().expect("utf-8")),
        None,
        "{}",
        host.journal()
    );
    host.wait("the new image", || {
        host.call("daemon.status", json!({}))
            .is_some_and(|reply| reply["result"]["image_started_at_ms"] != image_started)
    });
    assert_eq!(path_of(pid), format!("{}:/usr/bin:/bin", new_bin.display()));
}
