//! A daemon that replaces itself with a new binary keeps its shells.
//!
//! Each test runs a real `term-meshd` with one declared surface whose shell
//! prints numbered lines for a few seconds, and replaces the daemon while it
//! prints. A second daemon runs the same shell and is left alone. The script
//! is deterministic, so the two surfaces must end up holding the same bytes
//! and showing the same screen: a byte lost, repeated or reordered by the
//! replacement, or a screen rebuilt wrong, is a difference between them.

mod daemon_guard;

use std::io::{BufRead, BufReader, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use peer_proto::v1::envelope::Payload;
use peer_proto::v1::{
    input, AttachMode, AttachSurface, Auth, EnsureSurfaceRequest, EnsureSurfaceRestartPolicy,
    EnsureSurfaceResult, Envelope, Hello, Input,
};
use prost::Message;
use serde_json::{json, Value};

const BUDGET: Duration = Duration::from_secs(60);
const LINES: usize = 6000;

struct Host {
    _home: tempfile::TempDir,
    root: PathBuf,
    child: Child,
    _guard: daemon_guard::DaemonGuard,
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
        Self::start_logging(binary, extra_env, |root| {
            let journal = std::fs::File::create(root.join("daemon.log")).expect("daemon log");
            let errors = journal.try_clone().expect("daemon log handle");
            (journal.into(), errors.into())
        })
    }

    /// `start_binary` with the stdout and stderr that `log` makes for the
    /// daemon's home.
    fn start_logging(
        binary: &Path,
        extra_env: &[(&str, &str)],
        log: impl FnOnce(&Path) -> (Stdio, Stdio),
    ) -> Self {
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
        let (stdout, stderr) = log(&root);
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
            .stdout(stdout)
            .stderr(stderr);
        for (name, value) in extra_env {
            command.env(name, value);
        }
        let child = command.spawn().expect("term-meshd did not start");
        let host = Self {
            _guard: daemon_guard::DaemonGuard::watch(&child),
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

    /// The surface `surface_id` names, as `peer.surface_probe` describes it.
    fn probe(&self, surface_id: &[u8]) -> Option<Value> {
        let reply = self.call("peer.surface_probe", json!({}))?;
        let id = surface_id
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect::<String>();
        reply["result"]["surfaces"]
            .as_array()?
            .iter()
            .find(|surface| surface["surface_id"] == id.as_str())
            .cloned()
    }
}

/// A viewer on the daemon's peer socket, as the app's agent panel is one.
struct Peer {
    stream: UnixStream,
    seq: u64,
}

impl Peer {
    fn connect(host: &Host) -> Self {
        let stream = UnixStream::connect(host.root.join("tm-peer.sock")).expect("peer socket");
        stream.set_read_timeout(Some(BUDGET)).expect("read timeout");
        stream
            .set_write_timeout(Some(BUDGET))
            .expect("write timeout");
        let mut peer = Self { stream, seq: 0 };
        peer.send(Payload::Hello(Hello {
            protocol_version: "1.0.0".into(),
            peer_id: vec![9; 16],
            display_name: "live-upgrade test".into(),
            capabilities: peer_proto::capability::supported_vec(),
            app_version: "test".into(),
            ..Default::default()
        }));
        assert!(matches!(peer.next(), Payload::Hello(_)));
        assert!(matches!(peer.next(), Payload::AuthChallenge(_)));
        peer.send(Payload::Auth(Auth {
            method: "ssh-passthrough".into(),
            ..Default::default()
        }));
        match peer.next() {
            Payload::AuthResult(result) if result.accepted => peer,
            other => panic!("authentication: {other:?}"),
        }
    }

    fn send(&mut self, payload: Payload) {
        self.seq += 1;
        let bytes = Envelope {
            seq: self.seq,
            correlation_id: 0,
            payload: Some(payload),
        }
        .encode_to_vec();
        self.stream
            .write_all(&(bytes.len() as u32).to_le_bytes())
            .and_then(|_| self.stream.write_all(&bytes))
            .expect("write a frame");
    }

    fn next(&mut self) -> Payload {
        loop {
            let mut len = [0u8; 4];
            self.stream.read_exact(&mut len).expect("read a frame");
            let mut bytes = vec![0u8; u32::from_le_bytes(len) as usize];
            self.stream.read_exact(&mut bytes).expect("read a frame");
            let envelope = Envelope::decode(bytes.as_slice()).expect("decode a frame");
            if let Some(payload) = envelope.payload {
                return payload;
            }
        }
    }

    /// A new agent surface running `script`, as the app ensures one.
    fn ensure_agent(&mut self, cwd: &Path, script: &str) -> Vec<u8> {
        self.ensure_agent_keyed(cwd, "live-upgrade-agent", script)
    }

    /// `ensure_agent` under its own `key`, so one viewer can hold several.
    fn ensure_agent_keyed(&mut self, cwd: &Path, key: &str, script: &str) -> Vec<u8> {
        self.send(Payload::EnsureSurfaceRequest(EnsureSurfaceRequest {
            request_id: blake3::hash(key.as_bytes()).as_bytes()[..16].to_vec(),
            key: key.into(),
            cwd: cwd.to_str().expect("utf-8 path").into(),
            executable: "/bin/sh".into(),
            args: vec!["-c".into(), script.into()],
            restart_policy: EnsureSurfaceRestartPolicy::Never as i32,
            kind: "agent".into(),
            ..Default::default()
        }));
        loop {
            if let Payload::EnsureSurfaceResponse(response) = self.next() {
                assert_eq!(
                    response.result,
                    EnsureSurfaceResult::Created as i32,
                    "{response:?}"
                );
                return response.surface_id;
            }
        }
    }

    fn attach(&mut self, surface_id: &[u8], resume_from_seq: u64) {
        self.send(Payload::AttachSurface(AttachSurface {
            surface_id: surface_id.to_vec(),
            mode: AttachMode::CoWrite as i32,
            client_cols: 80,
            client_rows: 24,
            resume_from_seq,
            ..Default::default()
        }));
        loop {
            if let Payload::AttachResult(result) = self.next() {
                assert!(result.accepted, "{result:?}");
                return;
            }
        }
    }

    /// `attach`, keeping the surface's output that arrives before the
    /// answer: the replay can start ahead of it.
    fn attach_keeping_output(&mut self, surface_id: &[u8], resume_from_seq: u64) -> Vec<u8> {
        self.send(Payload::AttachSurface(AttachSurface {
            surface_id: surface_id.to_vec(),
            mode: AttachMode::CoWrite as i32,
            client_cols: 80,
            client_rows: 24,
            resume_from_seq,
            ..Default::default()
        }));
        let mut out = Vec::new();
        loop {
            match self.next() {
                Payload::AttachResult(result) => {
                    assert!(result.accepted, "{result:?}");
                    return out;
                }
                Payload::PtyData(data) if data.surface_id == surface_id => {
                    out.extend_from_slice(&data.payload)
                }
                _ => {}
            }
        }
    }

    fn type_in(&mut self, surface_id: &[u8], bytes: &[u8]) {
        self.send(Payload::Input(Input {
            surface_id: surface_id.to_vec(),
            kind: Some(input::Kind::Keys(bytes.to_vec())),
        }));
    }

    /// The surface's output from here until it ends with `end`.
    fn read_until(&mut self, surface_id: &[u8], end: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        while !out.ends_with(end) {
            match self.next() {
                Payload::PtyData(data) if data.surface_id == surface_id => {
                    out.extend_from_slice(&data.payload)
                }
                Payload::Error(error) => panic!("{error:?}"),
                _ => {}
            }
        }
        out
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
    use std::os::unix::fs::MetadataExt;
    let undisturbed = Host::start(&[]);
    let host = Host::start(&[]);
    let before = host.wait_for_output(30_000);
    let listener_path = host.root.join("term-meshd.sock");
    let initial_inode = std::fs::metadata(&listener_path).unwrap().ino();
    let daemon_pid = host.status()["pid"].clone();
    let image_started = host.status()["image_started_at_ms"].clone();
    assert!(image_started.as_u64().is_some(), "{image_started}");
    assert_eq!(host.status()["adopted_surfaces"], Value::Null);

    let reply = host.replace_with(OWN_BINARY);
    assert_eq!(reply, None, "a daemon that replaced itself does not answer");
    host.wait("the new image", || host.call("ping", json!({})).is_some());

    let status = host.status();
    assert_eq!(
        std::fs::metadata(&listener_path).unwrap().ino(),
        initial_inode
    );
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
    assert_eq!(
        handoff_files(&host),
        [""; 0],
        "the handoff file is removed once read"
    );
}

fn handoff_files(host: &Host) -> Vec<String> {
    std::fs::read_dir(host.root.join("peer-state"))
        .expect("state dir")
        .filter_map(|entry| entry.ok())
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .filter(|name| name.starts_with("daemon-handoff"))
        .collect()
}

/// The image that takes over already owns the shells, so a listener it cannot
/// use must not end it.
#[test]
fn a_daemon_given_an_unusable_control_listener_binds_its_own() {
    for record in ["nonsense", "999:1:1"] {
        let host = Host::start(&[("TERMMESH_REPLACEMENT_CONTROL_FD", record)]);
        assert!(
            host.journal().contains("control listener not inherited"),
            "{record}: {}",
            host.journal()
        );
    }
}

/// A declared shell that keeps what is typed into it in `$HOME/typed`.
const TYPED_INTO: (&str, &str) = (
    "TERMMESH_PEER_SURFACES",
    "shell=sh -c 'stty raw -echo; echo emit-done; exec cat > $HOME/typed'",
);

fn typed(host: &Host) -> String {
    std::fs::read_to_string(host.root.join("typed")).unwrap_or_default()
}

fn surface_id(surface: &Value) -> Vec<u8> {
    hex::decode(surface["surface_id"].as_str().expect("surface id")).expect("hex")
}

fn input_frame(surface_id: &[u8], bytes: &[u8]) -> Vec<u8> {
    let envelope = Envelope {
        seq: 1000,
        correlation_id: 0,
        payload: Some(Payload::Input(Input {
            surface_id: surface_id.to_vec(),
            kind: Some(input::Kind::Keys(bytes.to_vec())),
        })),
    }
    .encode_to_vec();
    let mut frame = (envelope.len() as u32).to_le_bytes().to_vec();
    frame.extend(envelope);
    frame
}

/// The viewer cannot know that its daemon is being replaced: what it writes
/// before it sees the connection end has to arrive, a frame that the old
/// image read half of included.
#[test]
fn a_viewer_s_last_input_crosses_a_replacement() {
    let host = Host::start(&[TYPED_INTO]);
    let id = surface_id(&host.finished());
    let mut viewer = Peer::connect(&host);
    viewer.attach(&id, 0);
    viewer.type_in(&id, b"one\n");
    let split = input_frame(&id, b"two\n");
    viewer.stream.write_all(&split[..9]).expect("half a frame");
    host.wait("the first line", || typed(&host) == "one\n");

    assert_eq!(host.replace_with(OWN_BINARY), None);
    host.wait("the new image", || {
        host.journal()
            .contains("reading the last input of 1 viewer")
    });
    assert!(
        host.journal().contains("which had read 9 bytes of it"),
        "the old image read the half frame: {}",
        host.journal()
    );
    viewer
        .stream
        .write_all(&split[9..])
        .expect("the other half");
    viewer.type_in(&id, b"three\n");

    let mut rest = Vec::new();
    viewer
        .stream
        .read_to_end(&mut rest)
        .expect("the new image ends the connection");
    viewer.type_in(&id, b"four\n");
    drop(viewer);

    host.wait("the last line", || typed(&host).ends_with("four\n"));
    assert_eq!(typed(&host), "one\ntwo\nthree\nfour\n");
}

/// Lines that say which viewer sent them and where they belong.
fn numbered_paste(name: char, size: usize) -> Vec<u8> {
    let mut paste = String::new();
    for n in 0.. {
        if paste.len() >= size {
            break;
        }
        paste.push_str(&format!("{name}{n:07}\n"));
    }
    paste.into_bytes()
}

/// One viewer per entry of `read` sends a paste of `size` bytes, of which the
/// old image reads that many frame bytes, and then types a line. Panics with
/// everything that did not reach the shell.
fn pastes_cut_by_a_replacement(size: usize, read: &[usize]) {
    let host = Host::start(&[TYPED_INTO]);
    let id = surface_id(&host.finished());
    let mut viewers: Vec<_> = read
        .iter()
        .zip('a'..)
        .map(|(&read, name)| {
            let mut viewer = Peer::connect(&host);
            viewer.attach(&id, 0);
            let paste = numbered_paste(name, size);
            let frame = input_frame(&id, &paste);
            viewer.stream.write_all(&frame[..read]).expect("a part");
            (viewer, name, paste, frame, read)
        })
        .collect();
    // The last of each part can still be in its socket.
    std::thread::sleep(Duration::from_millis(200));

    assert_eq!(host.replace_with(OWN_BINARY), None);
    host.wait("the new image", || host.status()["adopted_surfaces"] == 1);
    let journal = host.journal();
    let total: usize = read.iter().sum();
    assert!(
        journal.contains(&format!("which had read {total} bytes of it"))
            || journal.contains("viewer connection not handed over"),
        "setup: the old image did not stop in the middle of the pastes: {journal}"
    );

    let mut told_of_error = Vec::new();
    for (viewer, name, _, frame, read) in &mut viewers {
        // A viewer whose connection was not handed over cannot write.
        let after = input_frame(&id, format!("{name}-after\n").as_bytes());
        let _ = viewer
            .stream
            .write_all(&frame[*read..])
            .and_then(|_| viewer.stream.write_all(&after));
        let mut rest = Vec::new();
        let _ = viewer.stream.read_to_end(&mut rest);
        let mut rest = rest.as_slice();
        let mut error = false;
        while let Some((len, more)) = rest.split_first_chunk::<4>() {
            let Some((frame, more)) = more.split_at_checked(u32::from_le_bytes(*len) as usize)
            else {
                break;
            };
            let envelope = Envelope::decode(frame).expect("decode a frame");
            error |= matches!(envelope.payload, Some(Payload::Error(_)));
            rest = more;
        }
        told_of_error.push(error);
    }
    let sent: Vec<_> = viewers
        .into_iter()
        .map(|(_, name, paste, ..)| (name, String::from_utf8(paste).expect("text")))
        .collect();
    let expected: usize = sent.iter().map(|(_, p)| p.len() + "a-after\n".len()).sum();
    let deadline = Instant::now() + Duration::from_secs(if size > 1 << 20 { 40 } else { 8 });
    while typed(&host).len() < expected && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(50));
    }

    let got = typed(&host);
    let mut lost = Vec::new();
    for ((name, paste), told) in sent.iter().zip(told_of_error) {
        // Two viewers' frames can arrive in either order.
        let own: String = got
            .split_inclusive('\n')
            .filter(|line| line.starts_with(*name))
            .collect();
        let line = format!("{name}-after\n");
        let (own_paste, own_line) = match own.strip_suffix(&line) {
            Some(own_paste) => (own_paste, true),
            None => (own.as_str(), false),
        };
        let before = lost.len();
        if own_paste != paste {
            lost.push(format!(
                "paste {name} did not arrive whole ({} of {} bytes)",
                own_paste.len(),
                paste.len()
            ));
        }
        if !own_line {
            lost.push(format!("the line after paste {name} did not arrive"));
        }
        if lost.len() > before && !told {
            lost.push(format!("viewer {name} got no error for its lost input"));
        }
    }
    assert!(lost.is_empty(), "{}", lost.join("; "));
    assert_eq!(handoff_files(&host), [""; 0], "what was typed stays behind");
    assert_eq!(got.len(), expected, "nothing else was typed");
}

#[test]
fn a_paste_read_a_little_way_crosses_a_replacement() {
    pastes_cut_by_a_replacement(200_000, &[9]);
}

#[test]
fn a_paste_read_half_way_crosses_a_replacement() {
    pastes_cut_by_a_replacement(200_000, &[100_000]);
}

#[test]
fn a_paste_read_half_way_crosses_beside_one_read_a_little_way() {
    pastes_cut_by_a_replacement(200_000, &[30_000, 9]);
}

#[test]
fn two_pastes_read_half_way_cross_a_replacement_together() {
    pastes_cut_by_a_replacement(200_000, &[30_000, 30_000]);
}

#[test]
fn a_paste_of_megabytes_crosses_a_replacement() {
    pastes_cut_by_a_replacement(4_000_000, &[3_900_000]);
}

#[test]
fn input_typed_all_through_a_replacement_arrives_once_and_in_order() {
    let host = Host::start(&[TYPED_INTO]);
    let id = surface_id(&host.finished());
    let mut viewer = Peer::connect(&host);
    viewer.attach(&id, 0);
    let mut output = viewer.stream.try_clone().expect("second handle");
    let ended = std::thread::spawn(move || {
        let _ = std::io::copy(&mut output, &mut std::io::sink());
    });
    let mut sent = String::new();
    std::thread::scope(|scope| {
        scope.spawn(|| assert_eq!(host.replace_with(OWN_BINARY), None));
        while !ended.is_finished() {
            let line = format!("{}\n", sent.lines().count());
            viewer.type_in(&id, line.as_bytes());
            sent.push_str(&line);
            std::thread::sleep(Duration::from_micros(300));
        }
    });
    drop(viewer);
    host.wait("every line", || typed(&host).len() >= sent.len());
    assert_eq!(typed(&host), sent);
}

/// A shell that is not reading yet holds up what the old connection left. The
/// viewer has closed it, so none of that may be given up, and what is typed on
/// the next connection has to wait behind it.
#[test]
fn input_left_by_the_old_connection_comes_before_the_next_connection_s() {
    let host = Host::start(&[(
        "TERMMESH_PEER_SURFACES",
        "shell=sh -c 'stty raw -echo; echo emit-done; \
         until [ -e $HOME/go ]; do sleep 0.05; done; exec cat > $HOME/typed'",
    )]);
    let id = surface_id(&host.finished());
    let mut viewer = Peer::connect(&host);
    viewer.attach(&id, 0);
    assert_eq!(host.replace_with(OWN_BINARY), None);
    host.wait("the new image", || {
        host.journal()
            .contains("reading the last input of 1 viewer")
    });
    // More in all than a PTY holds on any platform.
    const LINE: usize = 50_000;
    let mut sent = String::new();
    for n in 0..6 {
        let line = format!("{n}{}\n", "x".repeat(LINE));
        viewer.type_in(&id, line.as_bytes());
        sent.push_str(&line);
    }
    drop(viewer);

    let mut viewer = Peer::connect(&host);
    viewer.attach(&id, 0);
    viewer.type_in(&id, b"next\n");
    sent.push_str("next\n");
    // Longer than the new image waits for a viewer to close.
    std::thread::sleep(Duration::from_millis(5500));
    std::fs::write(host.root.join("go"), "").expect("let the shell read");
    host.wait("every line", || typed(&host).len() >= sent.len());
    assert!(
        typed(&host) == sent,
        "{:?}",
        typed(&host).replace(&"x".repeat(LINE), "..")
    );
}

/// A shell that reads nothing until `$HOME/go` exists, then copies its input.
const READS_LATE: (&str, &str) = (
    "TERMMESH_PEER_SURFACES",
    "shell=sh -c 'stty raw -echo; echo emit-done; \
     until [ -e $HOME/go ]; do sleep 0.05; done; exec cat > $HOME/typed'",
);

/// Types more than a PTY holds on any platform, then a little more.
fn type_past_a_full_pty(viewer: &mut Peer, id: &[u8], name: char, sent: &mut String) {
    for text in [name.to_string().repeat(200_000), format!("<{name}>")] {
        viewer.type_in(id, text.as_bytes());
        sent.push_str(&text);
    }
}

fn assert_typed(host: &Host, sent: &str) {
    std::fs::write(host.root.join("go"), "").expect("let the shell read");
    host.wait("all input", || typed(host).len() >= sent.len());
    // One more look: input that arrives twice comes after the rest.
    std::thread::sleep(Duration::from_millis(200));
    let got = typed(host);
    let runs = |text: &str| {
        let mut runs: Vec<(char, usize)> = Vec::new();
        for c in text.chars() {
            match runs.last_mut() {
                Some((last, count)) if *last == c => *count += 1,
                _ => runs.push((c, 1)),
            }
        }
        runs
    };
    assert!(
        got == sent,
        "got {:?}\nsent {:?}",
        &runs(&got)[..runs(&got).len().min(40)],
        runs(sent)
    );
}

#[test]
fn input_of_a_connection_that_ended_is_not_mixed_with_the_next_one_s() {
    let host = Host::start(&[READS_LATE]);
    let id = surface_id(&host.finished());
    let mut sent = String::new();
    for name in ['a', 'b', 'c'] {
        let mut viewer = Peer::connect(&host);
        viewer.attach(&id, 0);
        type_past_a_full_pty(&mut viewer, &id, name, &mut sent);
    }
    assert_typed(&host, &sent);
}

#[test]
fn input_the_shell_has_not_read_crosses_two_replacements() {
    let host = Host::start(&[READS_LATE]);
    let id = surface_id(&host.finished());
    let mut sent = String::new();
    for (name, round) in [('a', 1), ('b', 2)] {
        let mut viewer = Peer::connect(&host);
        viewer.attach(&id, 0);
        type_past_a_full_pty(&mut viewer, &id, name, &mut sent);
        assert_eq!(host.replace_with(OWN_BINARY), None);
        host.wait("the new image", || {
            host.journal().matches("reading the last input of").count() == round
        });
    }
    let mut viewer = Peer::connect(&host);
    viewer.attach(&id, 0);
    type_past_a_full_pty(&mut viewer, &id, 'c', &mut sent);
    assert_typed(&host, &sent);
}

#[cfg(debug_assertions)]
#[test]
fn input_the_shell_has_not_read_survives_a_replacement_that_failed() {
    let host = Host::start(&[READS_LATE, ("TERMMESH_HANDOFF_FAIL_EXEC", "1")]);
    let id = surface_id(&host.finished());
    let mut viewer = Peer::connect(&host);
    viewer.attach(&id, 0);
    let mut sent = String::new();
    for name in ['a', 'b'] {
        type_past_a_full_pty(&mut viewer, &id, name, &mut sent);
        assert!(host.replace_with(OWN_BINARY).expect("a reply")["error"].is_object());
    }
    type_past_a_full_pty(&mut viewer, &id, 'c', &mut sent);
    assert_typed(&host, &sent);
}

/// An agent that takes no more input must not cost the shell on the same
/// connection its own.
#[test]
fn a_surface_that_refuses_input_does_not_drop_another_s() {
    let host = Host::start(&[TYPED_INTO]);
    let shell = surface_id(&host.finished());
    let mut viewer = Peer::connect(&host);
    let agent = viewer.ensure_agent(&host.root, "echo ready; exec sleep 600");
    viewer.attach(&agent, 0);
    viewer.read_until(&agent, b"ready\n");
    viewer.attach(&shell, 0);
    assert_eq!(host.replace_with(OWN_BINARY), None);
    host.wait("the new image", || {
        host.journal()
            .contains("reading the last input of 1 viewer")
    });
    // The first fills the agent's stdin, and the rest more than its queue.
    viewer.type_in(&agent, &[b'x'; 128 * 1024]);
    for _ in 0..20 {
        viewer.type_in(&agent, b"x\n");
    }
    viewer.type_in(&shell, b"for the shell\n");
    drop(viewer);
    host.wait("the shell's input", || typed(&host) == "for the shell\n");
    host.wait("the agent to refuse input", || {
        host.journal().contains("agent input queue full")
    });
}

/// An unreadable handoff ends the shells and starts the declared one anew under
/// the same id. What was typed for the old shell must not run in it.
#[test]
fn a_viewer_s_last_input_does_not_reach_a_shell_started_afresh() {
    let id = surface_id(&Host::start(&[TYPED_INTO]).finished());
    let (mut viewer, inherited) = UnixStream::pair().expect("socket pair");
    viewer
        .write_all(&input_frame(&id, b"for the old shell\n"))
        .expect("write a frame");
    let fd = inherited.as_raw_fd();
    // Safety: clears close-on-exec on a descriptor this test owns.
    assert_eq!(unsafe { libc::fcntl(fd, libc::F_SETFD, 0) }, 0);
    let record = json!([{"fd": fd, "surfaces": [hex::encode(&id)], "unread": ""}]).to_string();
    let host = Host::start(&[
        TYPED_INTO,
        ("TERMMESH_DAEMON_HANDOFF", "/nonexistent/handoff.bin"),
        ("TERMMESH_DAEMON_HANDOFF_VIEWERS", &record),
    ]);
    drop(inherited);
    assert_eq!(surface_id(&host.finished()), id);
    let mut rest = Vec::new();
    viewer
        .read_to_end(&mut rest)
        .expect("the daemon ends the connection");
    drop(viewer);

    let mut viewer = Peer::connect(&host);
    viewer.attach(&id, 0);
    viewer.type_in(&id, b"for the new shell\n");
    host.wait("the new shell's input", || {
        typed(&host).ends_with("for the new shell\n")
    });
    assert_eq!(typed(&host), "for the new shell\n");
}

#[cfg(debug_assertions)]
#[test]
fn a_paste_read_half_way_goes_on_after_a_replacement_that_failed() {
    let host = Host::start(&[TYPED_INTO, ("TERMMESH_HANDOFF_FAIL_EXEC", "1")]);
    let id = surface_id(&host.finished());
    let mut viewer = Peer::connect(&host);
    viewer.attach(&id, 0);
    let paste = numbered_paste('a', 200_000);
    let frame = input_frame(&id, &paste);
    // Linux would take the whole part into the socket, read by nobody yet.
    let buffer: libc::c_int = 8 * 1024;
    // Safety: passes an integer the call only reads, for a socket this test owns.
    let set = unsafe {
        libc::setsockopt(
            viewer.stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_SNDBUF,
            (&raw const buffer).cast(),
            size_of_val(&buffer) as libc::socklen_t,
        )
    };
    assert_eq!(set, 0, "{}", std::io::Error::last_os_error());
    viewer.stream.write_all(&frame[..100_000]).expect("a part");

    assert!(host.replace_with(OWN_BINARY).expect("a reply")["error"].is_object());
    assert_eq!(handoff_files(&host), [""; 0], "what was typed stays behind");

    viewer
        .stream
        .write_all(&frame[100_000..])
        .expect("the rest");
    viewer.type_in(&id, b"after\n");
    let sent = String::from_utf8(paste).expect("text") + "after\n";
    host.wait("all input", || typed(&host).len() >= sent.len());
    assert!(typed(&host) == sent, "the paste did not arrive whole");
}

#[cfg(debug_assertions)]
#[test]
fn a_viewer_types_on_after_a_replacement_that_failed() {
    let host = Host::start(&[TYPED_INTO, ("TERMMESH_HANDOFF_FAIL_EXEC", "1")]);
    let id = surface_id(&host.finished());
    let mut viewer = Peer::connect(&host);
    viewer.attach(&id, 0);
    let split = input_frame(&id, b"one\n");
    viewer.stream.write_all(&split[..9]).expect("half a frame");

    assert!(host.replace_with(OWN_BINARY).expect("a reply")["error"].is_object());

    viewer
        .stream
        .write_all(&split[9..])
        .expect("the other half");
    viewer.type_in(&id, b"two\n");
    host.wait("both lines", || typed(&host) == "one\ntwo\n");
}

/// A pipe nobody reads fails every write, as a log on a full disk does. The
/// app sends stdout and stderr to one log file, so both fail together.
fn unwritable_log(_root: &Path) -> (Stdio, Stdio) {
    let (reader, writer) = std::io::pipe().expect("pipe");
    drop(reader);
    let errors = writer.try_clone().expect("pipe handle");
    (writer.into(), errors.into())
}

#[test]
fn a_daemon_that_cannot_write_its_log_keeps_its_shell_through_a_replacement() {
    let host = Host::start_logging(Path::new(OWN_BINARY), &[], unwritable_log);
    let before = host.wait_for_output(1);

    let refused = host.replace_with("/nonexistent/term-meshd").expect("reply");
    assert!(refused["error"].is_object(), "{refused}");
    assert_eq!(host.replace_with(OWN_BINARY), None);

    let after = host.finished();
    assert_eq!(after["pid"], before["pid"]);
    assert_eq!(host.status()["adopted_surfaces"], 1);
}

#[test]
fn a_new_image_that_can_neither_log_nor_inherit_its_listener_keeps_the_shell() {
    let host = Host::start_logging(
        Path::new(OWN_BINARY),
        &[("TERMMESH_REPLACEMENT_CONTROL_FD", "unusable")],
        unwritable_log,
    );
    assert_eq!(host.finished()["live"], true);
}

/// A child the old image was starting can hold a copy of the peer socket's
/// lock for a moment after the new image runs. That is not another daemon, and
/// the new image already owns the shells.
#[test]
fn a_peer_socket_lock_held_for_a_moment_does_not_cost_the_shell() {
    use std::os::fd::AsRawFd;
    let host = Host::start(&[]);
    let before = host.wait_for_output(1);
    let lock = std::fs::File::open(host.root.join("tm-peer.sock.lock")).expect("peer lock");
    // Granted when the old image closes its copy, ahead of the new image.
    let holder = std::thread::spawn(move || {
        let taken = unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX) };
        assert_eq!(taken, 0, "{}", std::io::Error::last_os_error());
        std::thread::sleep(Duration::from_millis(500));
    });
    std::thread::sleep(Duration::from_millis(100));

    replace_in_place(&host);
    holder.join().expect("the lock was released to this test");
    host.wait("the shell", || host.surface().is_some());
    let after = host.surface().expect("probe");
    assert_eq!(after["pid"], before["pid"], "{}", host.journal());
    assert_eq!(after["live"], true);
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

/// An agent child that prints `ready`, then after one input line an
/// unterminated `half`, then echoes every further line.
const AGENT_SCRIPT: &str = "printf 'ready\\n'; IFS= read -r first; printf 'half'; \
     while IFS= read -r line; do printf '%s\\n' \"-$line\"; done";

/// An agent surface is handed over like a shell: the same child, and the
/// output it had printed without a newline yet. A viewer that reconnects
/// resumes its stream where it left off and can type on.
#[test]
fn a_replaced_daemon_keeps_its_agent_surface_and_its_io() {
    let host = Host::start(&[]);
    host.wait_for_output(1);
    let mut viewer = Peer::connect(&host);
    let surface_id = viewer.ensure_agent(&host.root, AGENT_SCRIPT);
    viewer.attach(&surface_id, 0);
    viewer.read_until(&surface_id, b"ready\n");
    viewer.type_in(&surface_id, b"one\n");
    // The agent answers with `half` and no newline, which the daemon holds
    // back until the line is complete.
    std::thread::sleep(Duration::from_millis(500));
    let before = host.probe(&surface_id).expect("probe");
    let sent = before["byte_seq"].as_u64().expect("byte_seq");

    assert_eq!(host.replace_with(OWN_BINARY), None, "{}", host.journal());
    host.wait("the new image", || host.call("ping", json!({})).is_some());
    assert_eq!(
        host.status()["adopted_surfaces"],
        2,
        "the shell and the agent\n{}",
        host.journal()
    );
    let after = host.probe(&surface_id).expect("probe");
    assert_eq!(after["pid"], before["pid"], "same agent child");
    assert_eq!(after["live"], true);
    assert_eq!(after["byte_seq"], before["byte_seq"]);
    assert_eq!(after["ring_blake3"], before["ring_blake3"]);

    let mut viewer = Peer::connect(&host);
    viewer.attach(&surface_id, sent);
    viewer.type_in(&surface_id, b"two\n");
    assert_eq!(
        String::from_utf8_lossy(&viewer.read_until(&surface_id, b"-two\n")),
        "half-two\n",
        "the held-back output and the answer, nothing lost or repeated"
    );
}

/// Every byte in the ring of the agent surface `surface_id`, read until it
/// ends with `end`. A viewer at sequence 0 is new and gets only the tail, so
/// this one resumes at 1 and gets the rest of the ring; the byte before it
/// is the `{` that opens the daemon's environment line.
fn ring_of(host: &Host, surface_id: &[u8], end: &[u8]) -> Vec<u8> {
    let mut reader = Peer::connect(host);
    let mut ring = b"{".to_vec();
    ring.extend(reader.attach_keeping_output(surface_id, 1));
    if !ring.ends_with(end) {
        ring.extend(reader.read_until(surface_id, end));
    }
    ring
}

/// Rounds of output an agent under load prints, one input read after each.
const LOAD_ROUNDS: usize = 12;
const LOAD_LINES_PER_ROUND: usize = 300;
/// Each input is larger than half a pipe buffer, so most of them wait in
/// the daemon's queue rather than in the kernel when the daemon is replaced.
const LOAD_INPUT_BYTES: usize = 32 * 1024;

/// An agent that prints a round of numbered lines, then reads one input
/// line and reports its name and length, `LOAD_ROUNDS` times.
fn load_agent_script(agent: usize) -> String {
    format!(
        "i=0; k=0\n\
         while [ $k -lt {LOAD_ROUNDS} ]; do\n\
         j=0\n\
         while [ $j -lt {LOAD_LINES_PER_ROUND} ]; do\n\
         printf 'a{agent} #%05d# \\355\\225\\234\\352\\270\\200 line\\n' $i\n\
         i=$((i+1)); j=$((j+1))\n\
         if [ $((j%100)) -eq 0 ]; then sleep 0.1; fi\n\
         done\n\
         IFS= read -r line || exit 1\n\
         printf 'got %s %d\\n' \"${{line%%:*}}\" ${{#line}}\n\
         if [ $k -eq 0 ]; then : > first-answer-{agent}; fi\n\
         k=$((k+1))\n\
         done\n\
         printf 'agent-done {agent}\\n'\n\
         : > load-done-{agent}\n\
         exec sleep 600\n"
    )
}

fn load_input(agent: usize, round: usize) -> Vec<u8> {
    let mut line = format!("in-{agent}-{round:02}:").into_bytes();
    line.resize(line.len() + LOAD_INPUT_BYTES, b'x');
    line.push(b'\n');
    line
}

/// What a load agent prints when every input reaches it once and in order.
fn load_expected_output(agent: usize) -> Vec<u8> {
    let mut out = Vec::new();
    for round in 0..LOAD_ROUNDS {
        for j in 0..LOAD_LINES_PER_ROUND {
            let i = round * LOAD_LINES_PER_ROUND + j;
            out.extend_from_slice(format!("a{agent} #{i:05}# 한글 line\n").as_bytes());
        }
        let input = load_input(agent, round);
        let name = format!("in-{agent}-{round:02}");
        out.extend_from_slice(format!("got {name} {}\n", input.len() - 1).as_bytes());
    }
    out.extend_from_slice(format!("agent-done {agent}\n").as_bytes());
    out
}

/// Three agent surfaces print at full speed and hold queued input while a
/// shell prints too, and the daemon is replaced in the middle. Each agent
/// ends up with every byte it printed once and in order, and reads every
/// input the daemon accepted once and in order, the queued ones included.
#[test]
fn a_replacement_under_load_loses_and_repeats_nothing_on_agent_surfaces() {
    const AGENTS: usize = 3;
    let undisturbed = Host::start(&[]);
    let host = Host::start(&[]);
    host.wait_for_output(1);
    let mut viewer = Peer::connect(&host);
    let surfaces: Vec<Vec<u8>> = (0..AGENTS)
        .map(|agent| {
            let key = format!("load-agent-{agent}");
            let id = viewer.ensure_agent_keyed(&host.root, &key, &load_agent_script(agent));
            viewer.attach(&id, 0);
            id
        })
        .collect();
    for (agent, id) in surfaces.iter().enumerate() {
        for round in 0..LOAD_ROUNDS {
            viewer.type_in(id, &load_input(agent, round));
        }
    }
    // Wait for the first answer of each agent, which it marks with a file.
    // The viewer's stream cannot tell: when its relay lags, the daemon skips
    // chunks for it, and the answer can be in one of them. The viewer is
    // still read meanwhile, so an input the daemon refused comes back as an
    // error here.
    let first_answers =
        || (0..AGENTS).all(|agent| host.root.join(format!("first-answer-{agent}")).exists());
    let deadline = Instant::now() + BUDGET;
    while !first_answers() {
        assert!(
            Instant::now() < deadline,
            "timed out waiting for each agent's first answer\n{}",
            host.journal()
        );
        if let Payload::Error(error) = viewer.next() {
            panic!("an input was refused: {error:?}");
        }
    }

    let expected: Vec<Vec<u8>> = (0..AGENTS).map(load_expected_output).collect();
    let before: Vec<Value> = surfaces
        .iter()
        .map(|id| host.probe(id).expect("probe"))
        .collect();
    for (agent, surface) in before.iter().enumerate() {
        assert!(
            surface["byte_seq"].as_u64() < Some(expected[agent].len() as u64 / 2),
            "agent {agent} was still printing when the daemon was replaced"
        );
    }

    assert_eq!(host.replace_with(OWN_BINARY), None, "{}", host.journal());
    host.wait("the new image", || host.call("ping", json!({})).is_some());
    assert_eq!(
        host.status()["adopted_surfaces"],
        AGENTS + 1,
        "the shell and the agents\n{}",
        host.journal()
    );
    let journal = host.journal();
    for id in &surfaces {
        let short: String = id[..4].iter().map(|byte| format!("{byte:02x}")).collect();
        let prefix = format!("agent surface {short} carries ");
        let queued = journal
            .lines()
            .find_map(|line| {
                let rest = &line[line.find(&prefix)? + prefix.len()..];
                rest.split(' ').next()?.parse::<usize>().ok()
            })
            .unwrap_or_else(|| panic!("no handoff line for {short}\n{journal}"));
        assert!(queued > 0, "{short} had no queued input at the handoff");
    }

    for (agent, id) in surfaces.iter().enumerate() {
        // The agent marks its end once it has printed its last line. Read
        // after that, the ring is final, and the replay is not racing live
        // output that a slow reader would lag behind.
        host.wait(&format!("agent {agent}'s last line"), || {
            host.root.join(format!("load-done-{agent}")).exists()
        });
        let ring = ring_of(&host, id, format!("agent-done {agent}\n").as_bytes());
        let after = host.probe(id).expect("probe");
        assert_eq!(
            after["ring_blake3"],
            blake3::hash(&ring).to_hex().to_string(),
            "the replay is the ring"
        );
        // The daemon opens an agent's output with a line about its
        // environment, before anything the agent prints.
        let opening = ring.iter().position(|&byte| byte == b'\n').expect("a line") + 1;
        assert!(
            ring.starts_with(br#"{"type":"system","subtype":"environment""#),
            "{}",
            String::from_utf8_lossy(&ring[..opening])
        );
        let printed = &ring[opening..];
        if printed != expected[agent].as_slice() {
            let (got, want) = (
                String::from_utf8_lossy(printed),
                String::from_utf8_lossy(&expected[agent]),
            );
            let line = got
                .lines()
                .zip(want.lines())
                .position(|(a, b)| a != b)
                .unwrap_or_else(|| got.lines().count().min(want.lines().count()));
            panic!(
                "agent {agent}: line {line} is {:?}, expected {:?} ({} bytes, expected {})",
                got.lines().nth(line),
                want.lines().nth(line),
                printed.len(),
                expected[agent].len()
            );
        }
        assert_eq!(after["pid"], before[agent]["pid"], "same agent child");
        assert_eq!(after["live"], true);
        assert_eq!(after["ring_start"], 0, "the ring kept everything");
        assert_eq!(after["byte_seq"], ring.len(), "agent {agent}");
    }
    assert_same_as_undisturbed(&host.finished(), &undisturbed.finished());
}

/// An agent child that keeps running after its pipes close: nothing but a
/// signal ends it.
const DEAF_AGENT_SCRIPT: &str = "printf 'ready\\n'; exec sleep 600";

/// A stand-in for a new binary: it answers the check as the real one does,
/// then runs `before_exec` and becomes the real one. `exec` keeps the pid,
/// so the daemon is still the agent's parent.
fn wrapped_binary(host: &Host, name: &str, before_exec: &str) -> String {
    use std::os::unix::fs::PermissionsExt;
    let path = host.root.join(name);
    std::fs::write(
        &path,
        format!(
            "#!/bin/sh\n\
             if [ \"$1\" = --check-handoff ]; then exec '{OWN_BINARY}' \"$@\"; fi\n\
             {before_exec}\n"
        ),
    )
    .expect("write wrapper");
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    path.to_str().expect("utf-8 path").to_string()
}

/// Whether any process of `group` is left.
fn group_alive(group: i64) -> bool {
    // Safety: signal 0 only checks that the group exists.
    unsafe { libc::kill(-(group as libc::pid_t), 0) == 0 }
}

/// Replace `host` through `binary` while a deaf agent runs, and require that
/// the new image, which cannot carry the agent on, leaves none of it behind.
fn assert_no_agent_is_orphaned(host: &Host, binary: &str, journal_line: &str) {
    host.wait_for_output(1);
    let mut viewer = Peer::connect(host);
    let surface_id = viewer.ensure_agent(&host.root, DEAF_AGENT_SCRIPT);
    viewer.attach(&surface_id, 0);
    viewer.read_until(&surface_id, b"ready\n");
    let group = host.probe(&surface_id).expect("probe")["pid"]
        .as_i64()
        .expect("agent pid");
    assert!(group > 1 && group_alive(group));

    assert_eq!(host.replace_with(binary), None, "{}", host.journal());
    host.wait("the new image", || host.call("ping", json!({})).is_some());
    host.wait("the agent's process group to end", || !group_alive(group));
    let journal = host.journal();
    assert!(journal.contains(journal_line), "{journal}");
    assert!(
        journal.contains("ending 1 agent child(ren) that no daemon image will run"),
        "{journal}"
    );
}

/// The new image cannot read the handoff. It closes what it inherited and
/// ends the agent child, which closed pipes alone would leave running.
#[test]
fn an_unreadable_handoff_leaves_no_agent_behind() {
    let host = Host::start(&[]);
    let binary = wrapped_binary(
        &host,
        "corrupting-term-meshd",
        &format!(": > \"$TERMMESH_DAEMON_HANDOFF\"; exec '{OWN_BINARY}' \"$@\""),
    );
    assert_no_agent_is_orphaned(&host, &binary, "is unusable");
}

/// The new image has no peer server to give the handoff to. It ends the
/// agent child as well.
#[test]
fn a_new_image_without_a_peer_server_leaves_no_agent_behind() {
    let host = Host::start(&[]);
    let binary = wrapped_binary(
        &host,
        "serverless-term-meshd",
        &format!("exec /usr/bin/env -u TERMMESH_PEER_SOCKET '{OWN_BINARY}' \"$@\""),
    );
    assert_no_agent_is_orphaned(&host, &binary, "no peer server is configured");
}

/// The new image cannot open the agent session database, which no shell
/// needs. It carries the shells on and refuses what the database backs.
#[test]
fn a_new_image_without_its_session_database_keeps_the_shell() {
    let undisturbed = Host::start(&[]);
    let host = Host::start(&[]);
    let before = host.wait_for_output(30_000);
    let binary = wrapped_binary(
        &host,
        "databaseless-term-meshd",
        &format!(
            "db=$(find \"$HOME\" -name agent_sessions.db -type f)\n\
             [ -n \"$db\" ] || exit 1\n\
             rm -f \"$db\" \"$db-wal\" \"$db-shm\" && mkdir \"$db\" || exit 1\n\
             exec '{OWN_BINARY}' \"$@\""
        ),
    );

    assert_eq!(host.replace_with(&binary), None, "{}", host.journal());
    host.wait("the new image", || host.call("ping", json!({})).is_some());

    let status = host.status();
    assert_eq!(status["adopted_surfaces"], 1, "{status}");
    let agents = &status["subsystems"]["agents"];
    assert_eq!(agents["status"], "unavailable", "{status}");
    assert!(agents["error"].is_string(), "{status}");
    for method in [
        "agent.list",
        "task.list",
        "message.list",
        "gc.plan",
        "gc.sweep",
    ] {
        let reply = host.call(method, json!({})).expect("answer");
        let message = reply["error"]["message"].as_str().unwrap_or_default();
        assert!(
            message.contains("agent session database is unavailable"),
            "{method}: {reply}"
        );
    }

    let after = host.finished();
    assert_eq!(after["pid"], before["pid"]);
    assert_same_as_undisturbed(&after, &undisturbed.finished());
}

/// A daemon from before agent handoff writes version 1. This binary still
/// says yes to it, naming version 1, which is the only answer the older
/// daemon accepts.
#[test]
fn the_binary_reads_a_version_1_handoff() {
    let file = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/handoff-v1.bin");
    let output = Command::new(OWN_BINARY)
        .env_clear()
        .arg("--check-handoff")
        .arg(&file)
        .output()
        .expect("run term-meshd");
    let said = String::from_utf8_lossy(&output.stdout);
    assert_eq!(
        output.status.code(),
        Some(0),
        "{said}{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(
        said.starts_with("term-meshd handoff readable, format 1: 1 surface(s), 0 agent surface(s)"),
        "{said}"
    );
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

/// The check passes and then the handoff file cannot be written. The daemon
/// starts reading again where it stopped.
#[test]
fn a_handoff_that_cannot_be_written_leaves_the_shell_running() {
    let undisturbed = Host::start(&[]);
    let host = Host::start(&[]);
    host.wait_for_output(30_000);
    let blocking = host.root.join("blocking-term-meshd");
    std::fs::write(
        &blocking,
        format!(
            "#!/bin/sh\n\
             '{OWN_BINARY}' \"$@\" || exit 1\n\
             rm -f \"$2\" && mkdir \"$2\"\n"
        ),
    )
    .expect("write wrapper");
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&blocking, std::fs::Permissions::from_mode(0o755)).expect("chmod");

    let reply = host
        .replace_with(blocking.to_str().expect("utf-8 path"))
        .expect("the daemon answers");
    let message = reply["error"]["message"].as_str().unwrap_or_default();
    assert!(message.starts_with("handoff file "), "{reply}");

    assert_eq!(host.status()["adopted_surfaces"], Value::Null);
    assert_same_as_undisturbed(&host.finished(), &undisturbed.finished());
}

/// Two replacements share one handoff file, so the second is refused while
/// the first runs, and the first still carries the shell over.
#[test]
fn a_second_replacement_is_refused_while_the_first_runs() {
    let undisturbed = Host::start(&[]);
    let host = Host::start(&[]);
    host.wait_for_output(30_000);
    let image_started = host.status()["image_started_at_ms"].clone();
    let checking = host.root.join("checking");
    let release = host.root.join("release");
    let slow = host.root.join("slow-term-meshd");
    std::fs::write(
        &slow,
        format!(
            "#!/bin/sh\n\
             if [ \"$1\" = --check-handoff ]; then\n\
             touch '{}'\n\
             while [ ! -e '{}' ]; do sleep 0.05; done\n\
             fi\n\
             exec '{OWN_BINARY}' \"$@\"\n",
            checking.display(),
            release.display()
        ),
    )
    .expect("write wrapper");
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&slow, std::fs::Permissions::from_mode(0o755)).expect("chmod");

    std::thread::scope(|scope| {
        let first = scope.spawn(|| host.replace_with(slow.to_str().expect("utf-8 path")));
        host.wait("the first check", || checking.exists());
        let second = host.replace_with("/usr/bin/false");
        std::fs::write(&release, b"").expect("release the first check");
        let second = second.expect("the daemon answers");
        assert_eq!(
            second["error"]["message"], "another daemon replacement is in progress",
            "{second}"
        );
        assert_eq!(first.join().expect("first request"), None);
    });
    host.wait("the new image", || {
        host.call("daemon.status", json!({}))
            .is_some_and(|reply| reply["result"]["image_started_at_ms"] != image_started)
    });
    assert_eq!(host.status()["adopted_surfaces"], 1);
    assert_same_as_undisturbed(&host.finished(), &undisturbed.finished());
}

/// A handoff file holds terminal contents. One that could be written only in
/// part, as on a full disk, is removed when the replacement is given up.
#[test]
fn a_partly_written_handoff_is_not_left_behind() {
    use std::os::unix::fs::PermissionsExt;
    let bin = tempfile::tempdir().expect("bin");
    let limited = bin.path().join("limited-term-meshd");
    std::fs::write(
        &limited,
        // Past the limit a write fails with EFBIG, because SIGXFSZ is ignored.
        format!("#!/bin/sh\ntrap '' XFSZ\nulimit -S -f 64\nexec '{OWN_BINARY}' \"$@\"\n"),
    )
    .expect("write wrapper");
    std::fs::set_permissions(&limited, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    let host = Host::start_binary(&limited, &[]);
    host.wait_for_output(60_000);

    let reply = host.replace_with(OWN_BINARY).expect("the daemon answers");
    let message = reply["error"]["message"].as_str().unwrap_or_default();
    assert!(message.starts_with("handoff file "), "{reply}");
    let left: Vec<_> = std::fs::read_dir(host.root.join("peer-state"))
        .expect("state directory")
        .flatten()
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .filter(|name| name.starts_with("daemon-handoff-"))
        .collect();
    assert!(left.is_empty(), "{left:?}");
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
    // macOS `ps -E` prints the environment after the command. Linux procps
    // rejects `-E`, and there the environment is in /proc/<pid>/environ.
    #[cfg(target_os = "linux")]
    let path_of = |pid: u64| {
        let environ = std::fs::read(format!("/proc/{pid}/environ")).expect("environ");
        environ
            .split(|byte| *byte == 0)
            .find_map(|entry| entry.strip_prefix(b"PATH="))
            .map(|path| String::from_utf8_lossy(path).into_owned())
            .expect("the daemon's PATH")
    };
    #[cfg(not(target_os = "linux"))]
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

/// The daemon raises its own open-file limit, and the raised limit survives
/// the exec. A shell opened after a replacement, or after two, gets the
/// limit the first image started with.
#[test]
fn a_replacement_keeps_the_open_file_limit_new_shells_get() {
    use std::os::unix::fs::PermissionsExt;
    let bin = tempfile::tempdir().expect("bin");
    let limited = bin.path().join("limited-term-meshd");
    std::fs::write(
        &limited,
        format!("#!/bin/sh\nulimit -S -n 300\nexec '{OWN_BINARY}' \"$@\"\n"),
    )
    .expect("write wrapper");
    std::fs::set_permissions(&limited, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    let host = Host::start_binary(&limited, &[]);
    let limit_of_new_shell = |key: &str| {
        let id = Peer::connect(&host).ensure_agent_keyed(
            &host.root,
            key,
            "echo start; printf 'NOFILE=%s\\n' \"$(ulimit -S -n)\"; echo end; exec sleep 600",
        );
        let ring = String::from_utf8(ring_of(&host, &id, b"end\n")).expect("utf-8");
        let limit = ring.lines().find_map(|line| line.strip_prefix("NOFILE="));
        limit
            .unwrap_or_else(|| panic!("no limit line in {ring:?}"))
            .to_string()
    };
    assert_eq!(limit_of_new_shell("before"), "300");
    for image in ["second", "third"] {
        let started = host.status()["image_started_at_ms"].clone();
        assert_eq!(host.replace_with(OWN_BINARY), None, "{}", host.journal());
        host.wait("the new image", || {
            host.call("daemon.status", json!({}))
                .is_some_and(|reply| reply["result"]["image_started_at_ms"] != started)
        });
        assert_eq!(limit_of_new_shell(image), "300", "{image} image");
    }
}

/// The answer of the mobile page's health check, or None when nothing listens.
fn mobile_health(port: u16) -> Option<String> {
    let mut stream = std::net::TcpStream::connect(("127.0.0.1", port)).ok()?;
    stream.set_read_timeout(Some(BUDGET)).ok()?;
    stream
        .write_all(b"GET /api/health HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nTailscale-User-Login: me@example.com\r\n\r\n")
        .ok()?;
    let mut reply = String::new();
    stream.read_to_string(&mut reply).ok()?;
    Some(reply)
}

fn replace_in_place(host: &Host) {
    let image = host.status()["image_started_at_ms"].clone();
    assert_eq!(host.replace_with(OWN_BINARY), None);
    host.wait("the new image", || {
        host.call("daemon.status", json!({}))
            .is_some_and(|reply| reply["result"]["image_started_at_ms"] != image)
    });
}

#[test]
fn the_mobile_listener_changes_without_a_restart_and_survives_a_replacement() {
    let port = std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    let addr = format!("127.0.0.1:{port}");
    let host = Host::start(&[]);
    let configure = |params: Value| host.call("remote.configure", params).expect("an answer");
    let on = |login: &str| json!({"enabled": true, "addr": addr, "auth": "tailscale", "allowed_logins": login});

    // Only the app that owns the daemon may open the listener.
    let refused = configure(on("me@example.com"));
    assert!(
        refused["error"]["message"]
            .as_str()
            .is_some_and(|message| message.contains("owns this daemon")),
        "{refused}"
    );
    assert_eq!(mobile_health(port), None);
    host.wait("a claim", || {
        host.call("daemon.owner.claim", json!({"pid": std::process::id()}))
            .is_some_and(|reply| reply["error"].is_null())
    });

    let shell = host.wait_for_output(1)["pid"].clone();
    let before = host.status();
    let bad = configure(json!({"enabled": true, "addr": "0.0.0.0:1"}));
    assert!(!bad["error"].is_null(), "{bad}");

    let reply = configure(on("me@example.com"));
    assert_eq!(reply["result"]["listener_serving"], true, "{reply}");
    assert!(mobile_health(port).unwrap().starts_with("HTTP/1.1 200"));
    configure(on("you@example.com"));
    assert!(mobile_health(port).unwrap().starts_with("HTTP/1.1 403"));
    configure(on("me@example.com"));

    let after = host.status();
    assert_eq!(after["pid"], before["pid"]);
    assert_eq!(after["image_started_at_ms"], before["image_started_at_ms"]);
    assert_eq!(host.surface().expect("probe")["pid"], shell);

    replace_in_place(&host);
    host.wait("the listener of the new image", || {
        mobile_health(port).is_some()
    });
    assert!(mobile_health(port).unwrap().starts_with("HTTP/1.1 200"));

    configure(json!({"enabled": false}));
    assert_eq!(mobile_health(port), None);
    replace_in_place(&host);
    let status = host.call("remote.status", json!({})).expect("a status")["result"].clone();
    assert_eq!(status["listener_enabled"], false, "{status}");
    assert_eq!(status["listener_configurable"], true, "{status}");
    assert_eq!(mobile_health(port), None);
    let surface = host.surface().expect("probe");
    assert_eq!(surface["pid"], shell, "the same shell all along");
    assert_eq!(surface["live"], true);
}
