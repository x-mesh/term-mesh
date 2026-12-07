use super::*;

// ── `tm-agent file send|get` ─────────────────────────────────────────
//
// The app does the copy: it reaches every pane's host over SSH and lands the
// file in the target pane's current directory. This side only names the
// panes and the path, so it needs this Mac's app socket.

/// How long a copy may take before the CLI stops waiting. The app keeps going
/// either way; a large file over a slow link can need minutes.
const FILE_COPY_TIMEOUT: Duration = Duration::from_secs(30 * 60);

pub(crate) fn run_file_command(cmd: &FileCommand) {
    let sock = resolve_remote_app_socket().unwrap_or_else(|| {
        eprintln!(
            "Error: no term-mesh app socket in this pane. `tm-agent file` runs in panes on the Mac \
             that runs term-mesh. To move a file off this host, run \
             `tm-agent file get <path> --from <this pane>` in a pane on that Mac."
        );
        process::exit(1);
    });
    let env_surface = env::var("TERMMESH_SURFACE_ID").ok();
    let params = file_copy_params(
        cmd,
        env_surface.as_deref(),
        env::current_dir().ok().as_deref(),
    )
    .unwrap_or_else(|e| {
        eprintln!("Error: {e}");
        process::exit(1);
    });
    let response = local_rpc_call_timeout_duration(
        &PathBuf::from(sock),
        "file.copy",
        params,
        FILE_COPY_TIMEOUT,
    )
    .unwrap_or_else(|e| {
        eprintln!("Error: {e}");
        process::exit(1);
    });
    match file_copy_outcome(&response) {
        Ok(path) => {
            if file_command_json(cmd) {
                println!("{}", response["result"]);
            } else {
                println!("{path}");
            }
        }
        Err(e) => {
            eprintln!("Error: {e}");
            process::exit(1);
        }
    }
}

fn file_command_json(cmd: &FileCommand) -> bool {
    match cmd {
        FileCommand::Send { json, .. } | FileCommand::Get { json, .. } => *json,
    }
}

/// The `file.copy` request for `cmd`. `send` reads a file on this Mac, so
/// a relative path resolves from the CLI's own directory; `get` reads on the
/// source pane's host, so the app resolves it from that pane's directory.
pub(crate) fn file_copy_params(
    cmd: &FileCommand,
    env_surface: Option<&str>,
    cwd: Option<&Path>,
) -> Result<Value, String> {
    let env_surface = env_surface.map(str::trim).filter(|s| !s.is_empty());
    match cmd {
        FileCommand::Send { path, to, .. } => {
            let absolute = if Path::new(path).is_absolute() {
                PathBuf::from(path)
            } else {
                cwd.ok_or("cannot resolve a relative path: no current directory")?
                    .join(path)
            };
            // A lossy conversion would send a different path, one the app
            // then reports as missing.
            let absolute = absolute.to_str().ok_or_else(|| {
                format!(
                    "cannot send {}: the path is not valid UTF-8",
                    absolute.display()
                )
            })?;
            Ok(json!({ "path": absolute, "to_surface": to }))
        }
        FileCommand::Get { path, from, to, .. } => {
            let target = to
                .as_deref()
                .or(env_surface)
                .ok_or("no target pane: pass --to <surface> or run inside a term-mesh pane")?;
            Ok(json!({ "path": path, "from_surface": from, "to_surface": target }))
        }
    }
}

/// The path the file landed at, or the app's error message.
pub(crate) fn file_copy_outcome(response: &Value) -> Result<String, String> {
    if response["ok"].as_bool() == Some(true) {
        return response["result"]["path"]
            .as_str()
            .map(str::to_string)
            .ok_or_else(|| "the app did not say where the file landed".to_string());
    }
    let error = &response["error"];
    let message = error["message"].as_str().unwrap_or("file.copy failed");
    Err(match error["code"].as_str() {
        Some("method_not_found") => {
            "this term-mesh app does not support file.copy; update it".to_string()
        }
        Some(code) => format!("{message} ({code})"),
        None => message.to_string(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn send(path: &str) -> FileCommand {
        FileCommand::Send {
            path: path.into(),
            to: "surface:2".into(),
            json: false,
        }
    }

    #[test]
    fn send_resolves_a_relative_path_from_the_cli_directory() {
        let params = file_copy_params(
            &send("notes/a.txt"),
            None,
            Some(Path::new("/Users/me/repo")),
        )
        .unwrap();
        assert_eq!(params["path"], "/Users/me/repo/notes/a.txt");
        assert_eq!(params["to_surface"], "surface:2");
        assert!(params.get("from_surface").is_none());
    }

    #[test]
    fn send_refuses_a_directory_that_is_not_utf8() {
        use std::ffi::OsStr;
        use std::os::unix::ffi::OsStrExt;
        let cwd = Path::new(OsStr::from_bytes(b"/tmp/bad\xff"));
        let error = file_copy_params(&send("a.txt"), None, Some(cwd)).unwrap_err();
        assert!(error.contains("not valid UTF-8"), "{error}");
    }

    #[test]
    fn send_keeps_an_absolute_path() {
        let params = file_copy_params(&send("/tmp/a.txt"), None, None).unwrap();
        assert_eq!(params["path"], "/tmp/a.txt");
    }

    #[test]
    fn get_defaults_the_target_to_this_pane() {
        let cmd = FileCommand::Get {
            path: "out/log.txt".into(),
            from: "surface:5".into(),
            to: None,
            json: false,
        };
        let params = file_copy_params(&cmd, Some("ABC"), None).unwrap();
        assert_eq!(params["path"], "out/log.txt");
        assert_eq!(params["from_surface"], "surface:5");
        assert_eq!(params["to_surface"], "ABC");
    }

    #[test]
    fn get_without_a_target_is_an_error() {
        let cmd = FileCommand::Get {
            path: "a".into(),
            from: "surface:5".into(),
            to: None,
            json: false,
        };
        assert!(file_copy_params(&cmd, Some("  "), None).is_err());
    }

    #[test]
    fn outcome_reads_the_path_or_the_error() {
        let ok = json!({ "ok": true, "result": { "path": "/srv/app/a-1.txt", "bytes": 3, "host": "jw-server" } });
        assert_eq!(file_copy_outcome(&ok).unwrap(), "/srv/app/a-1.txt");
        let err =
            json!({ "ok": false, "error": { "code": "not_found", "message": "No such file: /x" } });
        assert_eq!(
            file_copy_outcome(&err).unwrap_err(),
            "No such file: /x (not_found)"
        );
        let old = json!({ "ok": false, "error": { "code": "method_not_found", "message": "Unknown method" } });
        assert!(file_copy_outcome(&old).unwrap_err().contains("update it"));
    }
}
