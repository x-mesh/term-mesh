//! Opening a link on the machine that is looking at the pane.
//!
//! Claude Code and other CLIs open a link by running `$BROWSER`, or `open` /
//! `xdg-open`. In a pane shown on another machine that opens a browser on this
//! host, where nobody is looking, and a `localhost` link means this host. A
//! pane therefore gets a small opener script. It hands a web link to this
//! daemon, which pushes it to the viewer that typed or clicked last. Without a
//! viewer that takes links, the script runs the host's own opener.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use peer_proto::v1::{envelope::Payload, Envelope, OpenUrl};
use tokio::sync::mpsc;

use super::surface::PtySurface;

/// Longest link pushed to a viewer. Far above any link a person clicks.
const MAX_URL_BYTES: usize = 8 * 1024;

/// How long the opener waits for the daemon before the host opens the link.
const RPC_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(2);

#[cfg(target_os = "macos")]
const OPENER_NAME: &str = "open";
#[cfg(not(target_os = "macos"))]
const OPENER_NAME: &str = "xdg-open";

const OPENER_DIR: &str = "link-bin";

/// A connection that asked for links from a surface it is attached to.
struct LinkViewer {
    requester: u64,
    /// Weak: a surface must not keep a closed connection's writer alive.
    outgoing: mpsc::WeakSender<Envelope>,
    seq: Arc<AtomicU64>,
}

#[derive(Default)]
pub(crate) struct LinkViewers(Mutex<Vec<LinkViewer>>);

impl LinkViewers {
    pub(crate) fn add(
        &self,
        requester: u64,
        outgoing: &mpsc::Sender<Envelope>,
        seq: &Arc<AtomicU64>,
    ) {
        let mut viewers = self.0.lock().unwrap();
        viewers.retain(|v| v.requester != requester);
        viewers.push(LinkViewer {
            requester,
            outgoing: outgoing.downgrade(),
            seq: seq.clone(),
        });
    }

    pub(crate) fn remove(&self, requester: u64) {
        self.0.lock().unwrap().retain(|v| v.requester != requester);
    }

    fn send(&self, requester: u64, surface_id: &[u8], url: &str) -> bool {
        let viewers = self.0.lock().unwrap();
        let Some(viewer) = viewers.iter().find(|v| v.requester == requester) else {
            return false;
        };
        let Some(outgoing) = viewer.outgoing.upgrade() else {
            return false;
        };
        outgoing
            .try_send(Envelope {
                seq: viewer.seq.fetch_add(1, Ordering::Relaxed) + 1,
                correlation_id: 0,
                payload: Some(Payload::OpenUrl(OpenUrl {
                    surface_id: surface_id.to_vec(),
                    url: url.to_string(),
                })),
            })
            .is_ok()
    }
}

/// Only web links leave this host. Any other scheme can start a program on the
/// viewer's machine.
fn is_web_url(url: &str) -> bool {
    let scheme_ok = ["http://", "https://"].iter().any(|scheme| {
        url.get(..scheme.len())
            .is_some_and(|head| head.eq_ignore_ascii_case(scheme))
    });
    scheme_ok && url.len() <= MAX_URL_BYTES && !url.chars().any(char::is_control)
}

/// Push `url` to the viewer driving `surface`. `false` means that this host
/// has to open it: nobody is attached, or the last person to type looks at the
/// pane in an app that does not take links, such as this machine's own.
pub(crate) fn push(surface: &PtySurface, url: &str) -> bool {
    is_web_url(url)
        && surface
            .latest_viewer()
            .is_some_and(|viewer| surface.link_viewers.send(viewer, &surface.surface_id, url))
}

/// The opener script this image installed.
static OPENER: OnceLock<PathBuf> = OnceLock::new();

/// Next to the peer state files, or under `~/.term-mesh` when that path has a
/// space, as `Application Support` does: gh splits `BROWSER` into words.
fn install_dir(state_dir: &Path, home: Option<&Path>) -> Option<PathBuf> {
    [
        Some(state_dir.to_path_buf()),
        home.map(|h| h.join(".term-mesh")),
    ]
    .into_iter()
    .flatten()
    .map(|dir| dir.join(OPENER_DIR))
    .find(|dir| !dir.to_string_lossy().contains(char::is_whitespace))
}

/// Write the opener script. Panes opened later use it.
pub(crate) fn install() {
    let workspaces = super::persist::default_workspaces_path();
    let home = std::env::var_os("HOME").map(PathBuf::from);
    let dir = workspaces
        .parent()
        .and_then(|state| install_dir(state, home.as_deref()))
        .ok_or_else(|| std::io::Error::other("no directory without a space in its path"));
    let written = dir.and_then(|dir| {
        let exe = std::env::current_exe()?;
        write_opener(&dir, &exe.to_string_lossy())
    });
    match written {
        Ok(path) => {
            let _ = OPENER.set(path);
        }
        Err(e) => tracing::warn!("link opener not installed, links open on this host: {e}"),
    }
}

fn write_opener(dir: &Path, exe: &str) -> std::io::Result<PathBuf> {
    use std::os::unix::fs::PermissionsExt;
    std::fs::create_dir_all(dir)?;
    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    let path = dir.join(OPENER_NAME);
    let staged = dir.join(format!(".{OPENER_NAME}.{}", std::process::id()));
    std::fs::write(&staged, opener_script(exe))?;
    std::fs::set_permissions(&staged, std::fs::Permissions::from_mode(0o755))?;
    std::fs::rename(&staged, &path)?;
    Ok(path)
}

/// A script and not a link to this binary: an older `term-meshd` left behind
/// by a downgrade refuses the option and the host opens the link, while the
/// same binary run as `open` would start a second daemon.
fn opener_script(exe: &str) -> String {
    let exe = exe.replace('\'', r"'\''");
    format!(
        r#"#!/bin/sh
# Written by term-meshd. Opens a web link on the machine that shows this pane.
if [ "$#" -eq 1 ]; then
  case "$1" in
    [Hh][Tt][Tt][Pp]://*|[Hh][Tt][Tt][Pp][Ss]://*)
      '{exe}' --open-url "$1" 2>/dev/null && exit 0 ;;
  esac
fi
# xdg-open runs $BROWSER, which is this script.
case "$BROWSER" in */{OPENER_DIR}/*) unset BROWSER ;; esac
for opener in /usr/bin/{OPENER_NAME} /usr/local/bin/{OPENER_NAME} /bin/{OPENER_NAME}; do
  [ -x "$opener" ] && exec "$opener" "$@"
done
echo "term-mesh: no viewer took this link and this host has no {OPENER_NAME}: $*" >&2
exit 3
"#
    )
}

/// `BROWSER` for a new pane, unless the user already chose one.
pub(crate) fn browser_env(chosen: Option<&str>) -> Option<(String, String)> {
    browser_env_for(OPENER.get()?, chosen)
}

fn browser_env_for(opener: &Path, chosen: Option<&str>) -> Option<(String, String)> {
    // A daemon started from a pane inherits the opener of another daemon.
    let ours = |value: &str| value.contains(&format!("/{OPENER_DIR}/"));
    match chosen {
        Some(value) if !value.is_empty() && !ours(value) => None,
        _ => Some(("BROWSER".to_string(), opener.to_string_lossy().into_owned())),
    }
}

/// Directory that puts the opener ahead of the host's own on `PATH`.
pub(crate) fn opener_dir() -> Option<String> {
    Some(OPENER.get()?.parent()?.to_string_lossy().into_owned())
}

/// `term-meshd --open-url`: ask the running daemon to push `url` for the pane
/// this process runs in.
pub(crate) fn request(url: &str) -> Result<(), String> {
    use std::io::{BufRead, Write};
    let surface = std::env::var("TERMMESH_SURFACE_ID").map_err(|_| "not in a pane".to_string())?;
    let run = || -> std::io::Result<serde_json::Value> {
        let mut stream =
            std::os::unix::net::UnixStream::connect(crate::socket::default_socket_path())?;
        stream.set_read_timeout(Some(RPC_TIMEOUT))?;
        stream.set_write_timeout(Some(RPC_TIMEOUT))?;
        let request = serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "link.open",
            "params": {"surface_id": surface, "url": url},
        });
        stream.write_all(format!("{request}\n").as_bytes())?;
        let mut line = String::new();
        std::io::BufReader::new(stream).read_line(&mut line)?;
        Ok(serde_json::from_str(&line)?)
    };
    let reply = run().map_err(|e| e.to_string())?;
    if reply["result"]["delivered"] == true {
        Ok(())
    } else {
        Err("no viewer took the link".to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_opener_path_never_has_a_space() {
        let state = Path::new("/Users/me/Library/Application Support/term-meshd");
        assert_eq!(
            install_dir(state, Some(Path::new("/Users/me"))),
            Some(PathBuf::from("/Users/me/.term-mesh/link-bin"))
        );
        assert_eq!(
            install_dir(Path::new("/var/lib/tm"), None),
            Some(PathBuf::from("/var/lib/tm/link-bin"))
        );
        assert_eq!(install_dir(state, Some(Path::new("/Users/a b"))), None);
    }

    #[test]
    fn only_web_links_leave_the_host() {
        for url in ["http://localhost:3000/a?b=c", "HTTPS://example.com"] {
            assert!(is_web_url(url), "{url}");
        }
        let long = format!("http://a/{}", "x".repeat(MAX_URL_BYTES));
        for url in [
            "file:///etc/passwd",
            "vscode://x",
            "http:/x",
            "localhost:3000",
            "http://a/\nb",
            "가나다라마바사",
            long.as_str(),
        ] {
            assert!(!is_web_url(url), "{url}");
        }
    }

    #[test]
    fn a_browser_the_user_chose_stays() {
        let opener = Path::new("/state/link-bin/open");
        let ours = Some(("BROWSER".to_string(), "/state/link-bin/open".to_string()));
        assert_eq!(browser_env_for(opener, Some("firefox")), None);
        assert_eq!(browser_env_for(opener, None), ours);
        assert_eq!(browser_env_for(opener, Some("")), ours);
        assert_eq!(browser_env_for(opener, Some("/other/link-bin/open")), ours);
    }

    fn run_opener(exe_exit: i32, args: &[&str]) -> (bool, String) {
        let dir = tempfile::tempdir().unwrap();
        let log = dir.path().join("log");
        let exe = dir.path().join("it's term-meshd");
        std::fs::write(
            &exe,
            format!(
                "#!/bin/sh\necho \"daemon $*\" >> '{}'\nexit {exe_exit}\n",
                log.display()
            ),
        )
        .unwrap();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o755)).unwrap();
        // The host's opener is replaced, so the test opens nothing.
        let host = dir.path().join("host-open");
        std::fs::write(
            &host,
            format!(
                "#!/bin/sh\necho \"host $* browser=$BROWSER\" >> '{}'\n",
                log.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&host, std::fs::Permissions::from_mode(0o755)).unwrap();
        let opener = write_opener(&dir.path().join(OPENER_DIR), &exe.to_string_lossy()).unwrap();
        let script = std::fs::read_to_string(&opener)
            .unwrap()
            .replace(&format!("/usr/bin/{OPENER_NAME}"), &host.to_string_lossy());
        std::fs::write(&opener, script).unwrap();
        let ok = std::process::Command::new(&opener)
            .args(args)
            .env("BROWSER", &opener)
            .status()
            .unwrap()
            .success();
        (ok, std::fs::read_to_string(&log).unwrap_or_default())
    }

    #[test]
    fn the_host_opens_what_no_viewer_took() {
        let url = "http://localhost:3000/a b&c";
        assert_eq!(
            run_opener(0, &[url]),
            (true, format!("daemon --open-url {url}\n"))
        );
        assert_eq!(
            run_opener(1, &[url]),
            (
                true,
                format!("daemon --open-url {url}\nhost {url} browser=\n")
            )
        );
        // Files and options are not links.
        assert_eq!(
            run_opener(0, &["-a", "Safari", url]),
            (true, format!("host -a Safari {url} browser=\n"))
        );
        assert_eq!(
            run_opener(0, &["notes.txt"]),
            (true, "host notes.txt browser=\n".to_string())
        );
    }
}
