#![allow(
    clippy::implicit_saturating_sub,
    clippy::manual_is_multiple_of,
    clippy::print_literal,
    clippy::ptr_arg,
    clippy::too_many_arguments,
    clippy::unused_enumerate_index,
    clippy::useless_concat,
    clippy::useless_format
)]

//! tm-agent: Unified Rust CLI for term-mesh team operations.
//!
//! Replaces both tm-rpc (agent-side) and team.py (leader-side).
//! ~1-3ms per call for all commands.

#[path = "tm_agent/autonomous.rs"]
mod autonomous;
#[path = "tm_agent/bridge.rs"]
mod bridge;
mod claude_question;
#[path = "tm_agent/daemon_cmd.rs"]
mod daemon_cmd;
#[path = "tm_agent/delegate.rs"]
mod delegate;
#[path = "tm_agent/file_cmd.rs"]
mod file_cmd;
#[path = "tm_agent/leader_turn.rs"]
mod leader_turn;
mod orchestrator;
mod peer;
mod prompts;
// term-meshd and tm-agent both include this file and each uses a different part.
#[allow(dead_code)]
#[path = "../../question_store.rs"]
mod question_store;
#[path = "tm_agent/remote_cmd.rs"]
mod remote_cmd;
#[path = "tm_agent/remote_leader.rs"]
mod remote_leader;
#[path = "tm_agent/reply.rs"]
mod reply;
#[path = "tm_agent/runbook.rs"]
mod runbook;
#[path = "tm_agent/socket_rpc.rs"]
mod socket_rpc;
#[path = "tm_agent/team.rs"]
mod team;
#[path = "tm_agent/team_notice.rs"]
mod team_notice;
#[path = "tm_agent/wait.rs"]
mod wait;
#[path = "tm_agent/watch.rs"]
mod watch;

use autonomous::*;
use bridge::*;
use clap::{Parser, Subcommand, ValueEnum};
use daemon_cmd::*;
use delegate::*;
use file_cmd::*;
use leader_turn::*;
use remote_cmd::*;
use remote_leader::*;
use reply::*;
use runbook::*;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use socket_rpc::*;
#[cfg(test)]
use std::ffi::OsString;
use std::fs;
use std::io::{BufRead, BufReader, ErrorKind, IsTerminal, Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use std::{env, process, thread};
use team::*;
use wait::*;
use watch::*;

// ── Constants ────────────────────────────────────────────────────────

const DEFAULT_AGENT_NAMES: &[&str] = &[
    "explorer", "executor", "reviewer", "debugger", "writer", "tester",
];
const DEFAULT_AGENT_COLORS: &[&str] = &["green", "blue", "yellow", "magenta", "cyan", "red"];

fn default_model_for_cli(cli: &str) -> &'static str {
    match cli {
        "codex" => "gpt-5.6-sol",
        "gemini" => "gemini-3.1-pro-preview",
        "kiro" => "sonnet",
        _ => "sonnet",
    }
}

/// Marker for "git-kit is not on this machine", so a caller can tell an
/// absent tool from a tool that ran and said no. Matched by
/// `worktree_isolation_unavailable`, never by eyeballing a message.
const GIT_KIT_MISSING: &str = "git-kit is not installed on this machine";

/// `worktree_policy` for a task that asked for isolation and ran without it.
/// Distinct from "off", which is a caller who never wanted any.
const WORKTREE_POLICY_DEGRADED: &str = "auto-degraded";

/// Whether a worktree failure means isolation is simply unavailable here.
fn worktree_isolation_unavailable(error: &str) -> bool {
    error.contains(GIT_KIT_MISSING)
}

/// Whether a failed worktree acquire should stop the delegation.
///
/// `always` is the caller demanding isolation, so an unavailable tool is a
/// real failure. `auto` is a heuristic — "isolate mutating executor work" —
/// and a heuristic that cannot run should step aside, not block the task. It
/// used to block: a peer leader delegating anything mutating died on
/// `worktree acquire failed: failed to run git-kit: No such file or directory`,
/// naming a tool the user never asked term-mesh to use, on a machine that had
/// no reason to have it. Neither peer in a two-machine project had git-kit.
fn worktree_failure_is_fatal(policy: WorktreePolicyArg, error: &str) -> bool {
    match policy {
        WorktreePolicyArg::Off => true,
        WorktreePolicyArg::Always => true,
        WorktreePolicyArg::Auto => !worktree_isolation_unavailable(error),
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, ValueEnum)]
enum WorktreePolicyArg {
    Auto,
    Always,
    Off,
}

#[cfg(test)]
mod project_sync_cli_tests {
    use super::*;
    use clap::CommandFactory;

    #[test]
    fn add_parses_single_call_warmup_and_cli_native_model_default() {
        let parsed = Cli::try_parse_from([
            "tm-agent",
            "add",
            "reviewer",
            "--name",
            "codex-reviewer",
            "--cli",
            "codex",
            "--warmup",
            "--warmup-timeout",
            "45",
        ])
        .unwrap();
        let Commands::Add {
            model,
            warmup,
            warmup_timeout,
            cli,
            ..
        } = parsed.command
        else {
            panic!("expected add command");
        };
        assert!(model.is_none());
        assert!(warmup);
        assert_eq!(warmup_timeout, 45);
        assert_eq!(default_model_for_cli(&cli), "gpt-5.6-sol");
    }

    #[test]
    fn add_rejects_warmup_timeout_without_warmup() {
        assert!(
            Cli::try_parse_from(["tm-agent", "add", "reviewer", "--warmup-timeout", "45",])
                .is_err()
        );
    }

    #[test]
    fn warmup_requires_a_success_state_and_a_pong_word() {
        assert!(warmup_task_succeeded("completed", "pong"));
        assert!(warmup_task_succeeded(
            "review_ready",
            "STATUS: DONE\n\npong"
        ));
        assert!(!warmup_task_succeeded("blocked", "pong"));
        assert!(!warmup_task_succeeded("completed", "no response"));
        assert!(!warmup_task_succeeded("completed", "ping-ponging"));
    }

    #[test]
    fn wait_help_explains_tracked_any_and_uncorrelated_messages() {
        let mut command = Cli::command();
        let wait = command
            .find_subcommand_mut("wait")
            .expect("wait subcommand");
        let help = wait.render_long_help().to_string();
        assert!(help.contains("any requires a tracked task"));
        assert!(help.contains("use msg for uncorrelated messages"));
    }

    #[test]
    fn parses_project_and_conflict_command_groups() {
        let project =
            Cli::try_parse_from(["tm-agent", "project", "scan", "00", "--request-id", "r1"])
                .unwrap();
        assert!(matches!(project.command, Commands::Project(_)));

        let conflict =
            Cli::try_parse_from(["tm-agent", "conflict", "resolve", "00", "c1", "local"]).unwrap();
        assert!(matches!(conflict.command, Commands::Conflict(_)));
    }

    #[test]
    fn parses_orchestrator_command_group_without_team_socket_flags() {
        let parsed = Cli::try_parse_from([
            "tm-agent",
            "orchestrator",
            "--json",
            "task",
            "create",
            "--request-id",
            "req-1",
            "--project-id",
            "prj_abc",
            "Implement slice",
            "--body",
            "details",
        ])
        .unwrap();
        assert!(matches!(parsed.command, Commands::Orchestrator(_)));

        let subscribe =
            Cli::try_parse_from(["tm-agent", "orchestrator", "events", "subscribe"]).unwrap();
        assert!(matches!(subscribe.command, Commands::Orchestrator(_)));

        let suspect = Cli::try_parse_from([
            "tm-agent",
            "orchestrator",
            "task",
            "suspect",
            "--request-id",
            "suspect-1",
            "tsk_abc",
            "--reason",
            "heartbeat stale",
        ])
        .unwrap();
        assert!(matches!(suspect.command, Commands::Orchestrator(_)));

        let quarantine = Cli::try_parse_from([
            "tm-agent",
            "orchestrator",
            "task",
            "quarantine",
            "--request-id",
            "quarantine-1",
            "tsk_abc",
        ])
        .unwrap();
        assert!(matches!(quarantine.command, Commands::Orchestrator(_)));
    }

    /// The short forms are aliases and positional spellings of the long
    /// commands, so both must parse to the same request.
    #[test]
    fn daemon_short_forms_match_the_long_ones() {
        // clap panics at runtime on a duplicate alias; catch it here instead.
        Cli::command().debug_assert();

        for argv in [
            ["tm-agent", "daemon", "project-presentations", "list"],
            ["tm-agent", "d", "pp", "ls"],
        ] {
            let DaemonCommand::ProjectPresentations(pp) = daemon_command(argv) else {
                panic!("expected project-presentations");
            };
            assert!(matches!(pp.command, ProjectPresentationsCommand::List));
        }

        for argv in [
            ["tm-agent", "daemon", "surface-memory", "--json"],
            ["tm-agent", "d", "mem", "--json"],
        ] {
            assert!(matches!(
                daemon_command(argv),
                DaemonCommand::SurfaceMemory { json: true }
            ));
        }

        let DaemonCommand::Replace { binary } =
            daemon_command(["tm-agent", "daemon", "replace", "/opt/term-meshd"])
        else {
            panic!("expected replace");
        };
        assert_eq!(binary, PathBuf::from("/opt/term-meshd"));

        let long = daemon_command(["tm-agent", "daemon", "replay-capacity", "--set", "2mb"]);
        let short = daemon_command(["tm-agent", "d", "replay", "2mb"]);
        for parsed in [long, short] {
            let DaemonCommand::ReplayCapacity { capacity, set } = parsed else {
                panic!("expected replay-capacity");
            };
            assert_eq!(capacity.or(set).as_deref(), Some("2mb"));
        }

        let long = daemon_command(["tm-agent", "daemon", "reset", "--scope", "projects"]);
        let short = daemon_command(["tm-agent", "d", "reset", "projects"]);
        for parsed in [long, short] {
            let DaemonCommand::Reset {
                scope_arg, scope, ..
            } = parsed
            else {
                panic!("expected reset");
            };
            assert_eq!(scope_arg.or(scope).as_deref(), Some("projects"));
        }

        // No scope on either side still means the documented default.
        let DaemonCommand::Reset {
            scope_arg, scope, ..
        } = daemon_command(["tm-agent", "d", "reset"])
        else {
            panic!("expected reset");
        };
        assert!(scope_arg.is_none() && scope.is_none());
    }

    /// A positional value and its long flag name the same thing, so passing
    /// both is a mistake rather than a merge — except for prune, where the
    /// ids of both forms are one set.
    #[test]
    fn daemon_positional_and_flag_forms_do_not_silently_merge() {
        assert!(Cli::try_parse_from(["tm-agent", "d", "replay", "2mb", "--set", "4mb"]).is_err());
        assert!(
            Cli::try_parse_from(["tm-agent", "d", "reset", "projects", "--scope", "all"]).is_err()
        );

        let DaemonCommand::ProjectPresentations(pp) = daemon_command([
            "tm-agent",
            "d",
            "pp",
            "prune",
            "team:a",
            "--project-id",
            "team:b",
        ]) else {
            panic!("expected project-presentations");
        };
        let ProjectPresentationsCommand::Prune {
            project_id_args,
            project_ids,
            ..
        } = pp.command
        else {
            panic!("expected prune");
        };
        assert_eq!(project_id_args, vec!["team:a".to_string()]);
        assert_eq!(project_ids, vec!["team:b".to_string()]);
    }

    fn daemon_command<const N: usize>(argv: [&str; N]) -> DaemonCommand {
        daemon_group(argv)
            .command
            .expect("expected a daemon subcommand")
    }

    #[test]
    fn forced_project_prune_still_requires_explicit_apply() {
        for apply in [false, true] {
            let mut args = vec!["tm-agent", "daemon", "pp", "prune", "--force", "team:one"];
            if apply {
                args.push("--apply");
            }
            let parsed = Cli::try_parse_from(args).expect("force prune parses");
            let Commands::Daemon(group) = parsed.command else {
                panic!("daemon");
            };
            let Some(DaemonCommand::ProjectPresentations(pp)) = group.command else {
                panic!("pp");
            };
            let ProjectPresentationsCommand::Prune {
                force,
                apply: actual,
                project_id_args,
                ..
            } = pp.command
            else {
                panic!("prune");
            };
            assert!(force);
            assert_eq!(actual, apply);
            assert_eq!(project_id_args, vec!["team:one"]);
        }
    }

    #[test]
    fn daemon_interactive_is_opt_in_and_leaves_bare_daemon_alone() {
        // Bare `daemon` parses with no subcommand; the dispatcher prints help.
        let bare = daemon_group(["tm-agent", "d"]);
        assert!(!bare.interactive && bare.command.is_none());

        let group = daemon_group(["tm-agent", "d", "-i"]);
        assert!(group.interactive && group.command.is_none());

        let DaemonCommand::Doctor { json, interactive } =
            daemon_command(["tm-agent", "d", "doctor", "-i"])
        else {
            panic!("expected doctor");
        };
        assert!(interactive && !json);

        // The picker prints a report, so it cannot also be raw JSON.
        assert!(Cli::try_parse_from(["tm-agent", "d", "doctor", "-i", "--json"]).is_err());

        // A subcommand still parses next to the group flag; the dispatcher
        // rejects that pair, which keeps the message specific.
        let mixed = daemon_group(["tm-agent", "d", "-i", "doctor"]);
        assert!(mixed.interactive && mixed.command.is_some());
    }

    /// The daemon composes `repair_argv`, so the picker runs only the
    /// `daemon` repairs it knows and prints anything else for the operator.
    #[test]
    fn daemon_repair_argv_runs_only_daemon_repairs() {
        let prune = json!({ "repair_argv": [
            "tm-agent", "daemon", "project-presentations", "prune",
            "--project-id", "team:a", "--apply"
        ]});
        let argv = daemon_repair_argv(&prune).expect("prune is runnable");
        assert!(daemon_repair_runs(&argv).1.is_some());

        let inspect = json!({ "repair_argv": [
            "tm-agent", "daemon", "project-presentations", "list"
        ]});
        let argv = daemon_repair_argv(&inspect).expect("list is runnable");
        assert!(daemon_repair_runs(&argv).1.is_none());

        let reset = json!({ "repair_argv": [
            "tm-agent", "daemon", "reset", "--scope", "projects", "--apply"
        ]});
        assert!(daemon_repair_argv(&reset).is_some());

        for refused in [
            json!({ "repair_argv": [] }),
            json!({ "repair_argv": ["sh", "-c", "rm -rf /"] }),
            json!({ "repair_argv": ["tm-agent", "peer", "status", "--host", "h"] }),
            json!({ "repair_argv": ["tm-agent", "daemon", "replay-capacity", "--set", "1mb"] }),
            json!({ "repair_argv": ["tm-agent", "daemon", 7] }),
            json!({ "remedy": "start term-meshd" }),
        ] {
            assert!(
                daemon_repair_argv(&refused).is_none(),
                "must not run {refused}"
            );
        }
    }

    /// The picker shows the dry run, then repeats exactly that command with
    /// `--apply`. Both halves come from one argv so they cannot drift.
    #[test]
    fn daemon_repair_runs_splits_the_dry_run_from_the_applied_one() {
        let argv: Vec<String> = [
            "tm-agent",
            "daemon",
            "project-presentations",
            "prune",
            "--apply",
            "--project-id",
            "team:a",
        ]
        .iter()
        .map(|arg| arg.to_string())
        .collect();
        let (dry_run, applied) = daemon_repair_runs(&argv);
        // `--apply` goes wherever the daemon put it; every other argument
        // keeps its place, so the two runs address the same record.
        assert_eq!(
            dry_run,
            vec![
                "tm-agent",
                "daemon",
                "project-presentations",
                "prune",
                "--project-id",
                "team:a"
            ]
        );
        assert_eq!(applied.as_deref(), Some(argv.as_slice()));

        let inspect: Vec<String> = ["tm-agent", "daemon", "project-presentations", "list"]
            .iter()
            .map(|arg| arg.to_string())
            .collect();
        let (dry_run, applied) = daemon_repair_runs(&inspect);
        assert_eq!(dry_run, inspect);
        assert!(applied.is_none());
    }

    fn daemon_group<const N: usize>(argv: [&str; N]) -> DaemonCommands {
        let parsed = Cli::try_parse_from(argv).unwrap();
        let Commands::Daemon(daemon) = parsed.command else {
            panic!("expected daemon command");
        };
        daemon
    }

    #[test]
    fn daemon_errors_preserve_stable_machine_code() {
        let error = decode_daemon_response(json!({
            "error": { "code": -32601, "message": "USER_PRESENCE_REQUIRED: approve locally" }
        }))
        .unwrap_err();
        assert_eq!(error, "USER_PRESENCE_REQUIRED: approve locally");
    }

    #[test]
    fn peer_ensure_requires_all_identity_and_policy_flags() {
        let parsed = Cli::try_parse_from([
            "tm-agent",
            "peer",
            "ensure",
            "--host",
            "root@jw-server",
            "--key",
            "runner-smoke",
            "--cwd",
            "/app/runner",
            "--executable",
            "/bin/sh",
            "--arg=-lc",
            "--arg",
            "exec sleep 60",
            "--policy",
            "on-daemon-restart",
        ])
        .unwrap();
        assert!(matches!(parsed.command, Commands::Peer(_)));

        let missing_policy = Cli::try_parse_from([
            "tm-agent",
            "peer",
            "ensure",
            "--host",
            "root@jw-server",
            "--key",
            "runner-smoke",
            "--cwd",
            "/app/runner",
            "--executable",
            "/bin/sh",
        ]);
        assert!(missing_policy.is_err());
    }

    #[test]
    fn peer_attach_accepts_exact_surface_id_with_host() {
        let parsed = Cli::try_parse_from([
            "tm-agent",
            "peer",
            "attach",
            "--host",
            "root@jw-server",
            "--surface-id",
            "00112233445566778899aabbccddeeff",
        ])
        .unwrap();
        assert!(matches!(parsed.command, Commands::Peer(_)));
    }

    #[test]
    fn peer_terminate_requires_host_and_exact_surface_flag() {
        let parsed = Cli::try_parse_from([
            "tm-agent",
            "peer",
            "terminate",
            "--host",
            "root@jw-server",
            "--surface-id",
            "00112233445566778899aabbccddeeff",
            "--remote-socket",
            "/run/user/0/tm-peer.sock",
        ])
        .unwrap();
        assert!(matches!(parsed.command, Commands::Peer(_)));
        assert!(Cli::try_parse_from(
            ["tm-agent", "peer", "terminate", "--host", "root@jw-server",]
        )
        .is_err());
    }

    #[test]
    fn peer_help_names_the_implemented_contract() {
        let mut command = Cli::command();
        let peer = command
            .find_subcommand_mut("peer")
            .unwrap()
            .find_subcommand_mut("ensure")
            .unwrap();
        let mut help = Vec::new();
        peer.write_long_help(&mut help).unwrap();
        let help = String::from_utf8(help).unwrap();
        for flag in [
            "--host",
            "--key",
            "--cwd",
            "--executable",
            "--arg",
            "--policy",
        ] {
            assert!(help.contains(flag), "missing {flag} from help: {help}");
        }

        let terminate = command
            .find_subcommand_mut("peer")
            .unwrap()
            .find_subcommand_mut("terminate")
            .unwrap();
        let mut help = Vec::new();
        terminate.write_long_help(&mut help).unwrap();
        let help = String::from_utf8(help).unwrap();
        for flag in ["--host", "--surface-id", "--remote-socket"] {
            assert!(help.contains(flag), "missing {flag} from help: {help}");
        }
    }

    #[test]
    fn delegate_parses_deps_after_panel_and_forwards_them_to_unified_rpc() {
        let parsed = Cli::try_parse_from([
            "tm-agent",
            "delegate",
            "builder",
            "--panel",
            "panel-2",
            "--deps",
            "337a5e71",
            "--title",
            "Build after review",
            "run the build",
        ])
        .unwrap();
        let Commands::Delegate {
            agent,
            text,
            title,
            deps,
            panel,
            ..
        } = parsed.command
        else {
            panic!("expected delegate command");
        };
        assert_eq!(agent, "builder");
        assert_eq!(text, "run the build");
        assert_eq!(title.as_deref(), Some("Build after review"));
        assert_eq!(deps, vec!["337a5e71"]);
        assert_eq!(panel.as_deref(), Some("panel-2"));

        let params = delegate_rpc_params(
            "team-a",
            &agent,
            &text,
            title.as_deref().unwrap(),
            1,
            &[],
            &deps,
            None,
            None,
            None,
            panel.as_deref(),
            Some("instance-2"),
            "delegate-test-request",
            None,
            None,
        );
        assert_eq!(params["depends_on"], json!(["337a5e71"]));
        assert_eq!(params["panel_id"], "panel-2");
        assert_eq!(params["agent_instance_id"], "instance-2");
        // Unstated route/wave are omitted, not sent as null: absence is what
        // "the leader did not classify this" looks like on the board.
        assert!(params.get("route").is_none());
        assert!(params.get("wave_id").is_none());
    }

    /// Measurement-only fields. They must reach the board verbatim when stated
    /// and stay absent when not — a blank flag value must not create an empty
    /// route that later reads as a real classification.
    #[test]
    fn delegate_params_carry_stated_route_and_wave_and_omit_blank_ones() {
        let stated = delegate_rpc_params(
            "team-a",
            "executor",
            "own the parser lane",
            "Parser lane",
            2,
            &[],
            &[],
            None,
            None,
            None,
            None,
            None,
            "request-route",
            Some("parallel"),
            Some("wave-7"),
        );
        assert_eq!(stated["route"], "parallel");
        assert_eq!(stated["wave_id"], "wave-7");

        let blank = delegate_rpc_params(
            "team-a",
            "executor",
            "own the parser lane",
            "Parser lane",
            2,
            &[],
            &[],
            None,
            None,
            None,
            None,
            None,
            "request-route",
            Some("   "),
            Some(""),
        );
        assert!(blank.get("route").is_none());
        assert!(blank.get("wave_id").is_none());

        let worktree = worktree_task_create_params(
            "team-a",
            "executor",
            "Parser lane",
            2,
            &[],
            &[],
            None,
            None,
            None,
            WorktreePolicyArg::Auto,
            "request-route",
            Some("parallel"),
            Some("wave-7"),
        );
        assert_eq!(worktree["route"], "parallel");
        assert_eq!(worktree["wave_id"], "wave-7");
    }

    #[test]
    fn instance_scoped_commands_parse_supported_selectors() {
        let send = Cli::try_parse_from([
            "tm-agent", "send", "--panel", "panel-2", "reviewer", "message",
        ])
        .unwrap();
        assert!(matches!(
            send.command,
            Commands::Send {
                panel: Some(ref panel),
                agent_instance_id: None,
                ..
            } if panel == "panel-2"
        ));

        let expect_reply = Cli::try_parse_from([
            "tm-agent",
            "send",
            "reviewer",
            "message",
            "--expect-reply",
            "--reply-timeout",
            "45",
        ])
        .unwrap();
        assert!(matches!(
            expect_reply.command,
            Commands::Send {
                expect_reply: true,
                reply_timeout: 45,
                ..
            }
        ));
        assert!(Cli::try_parse_from([
            "tm-agent",
            "send",
            "reviewer",
            "check this",
            "--expect-reply",
            "--no-report",
        ])
        .is_err());

        let join =
            Cli::try_parse_from(["tm-agent", "send", "worker", "nudge", "--join-turn"]).unwrap();
        assert!(matches!(
            join.command,
            Commands::Send {
                join_turn: true,
                ..
            }
        ));
        let plain = Cli::try_parse_from(["tm-agent", "send", "worker", "task"]).unwrap();
        assert!(matches!(
            plain.command,
            Commands::Send {
                join_turn: false,
                ..
            }
        ));
        assert!(
            Cli::try_parse_from(["tm-agent", "send", "--mesh", "host/a", "x", "--join-turn"])
                .is_err(),
            "a mesh target is not a headless agent"
        );
        assert_eq!(
            headless_send_params("a@team", "nudge", true),
            json!({"agent_id": "a@team", "text": "nudge\n", "join_turn": true})
        );
        assert_eq!(
            headless_send_params("a@team", "task", false)["join_turn"],
            false
        );
        assert!(join_turn_needs_headless(false, "pane-agent").is_ok());
        assert_eq!(
            join_turn_needs_headless(true, "pane-agent"),
            Err("--join-turn applies to headless agents only; pane-agent is not one".to_string())
        );

        let remove = Cli::try_parse_from([
            "tm-agent",
            "remove",
            "builder",
            "--agent-instance-id",
            "instance-2",
        ])
        .unwrap();
        assert!(matches!(
            remove.command,
            Commands::Remove {
                panel: None,
                agent_instance_id: Some(ref id),
                ..
            } if id == "instance-2"
        ));

        let delegate = Cli::try_parse_from([
            "tm-agent",
            "delegate",
            "reviewer",
            "inspect",
            "--agent-instance-id",
            "instance-2",
        ])
        .unwrap();
        assert!(matches!(
            delegate.command,
            Commands::Delegate {
                panel: None,
                agent_instance_id: Some(ref id),
                ..
            } if id == "instance-2"
        ));

        let detach =
            Cli::try_parse_from(["tm-agent", "detach", "builder", "--panel", "panel-2"]).unwrap();
        assert!(matches!(
            detach.command,
            Commands::Detach {
                panel: Some(ref panel),
                agent_instance_id: None,
                ..
            } if panel == "panel-2"
        ));

        assert!(Cli::try_parse_from([
            "tm-agent",
            "send",
            "reviewer",
            "message",
            "--panel",
            "panel-2",
            "--agent-instance-id",
            "instance-2",
        ])
        .is_err());
        assert!(Cli::try_parse_from([
            "tm-agent",
            "send",
            "reviewer",
            "check this",
            "--expect-reply",
            "--reply-timeout",
            "0",
        ])
        .is_err());
    }

    #[test]
    fn send_task_flag_parses_and_rejects_conflicting_or_empty_values() {
        Cli::try_parse_from(["tm-agent", "send", "worker", "retry", "--task", "2bbc7758"])
            .expect("--task binds a send to an existing task");
        Cli::try_parse_from([
            "tm-agent",
            "send",
            "worker",
            "retry",
            "--task",
            "2bbc7758",
            "--no-report",
            "--agent-instance-id",
            "instance-2",
        ])
        .expect("--task combines with the instance selector and --no-report");
        Cli::try_parse_from(["tm-agent", "send", "worker", "retry"])
            .expect("a send without --task stays an independent turn");

        let conflict = Cli::try_parse_from([
            "tm-agent",
            "send",
            "worker",
            "retry",
            "--task",
            "2bbc7758",
            "--expect-reply",
        ])
        .err()
        .expect("--task and --expect-reply are two different completion contracts");
        assert_eq!(conflict.kind(), clap::error::ErrorKind::ArgumentConflict);

        let empty = Cli::try_parse_from(["tm-agent", "send", "worker", "retry", "--task", ""])
            .err()
            .expect("an empty task id names no task");
        assert_eq!(empty.kind(), clap::error::ErrorKind::InvalidValue);
    }

    fn followup_task(status: &str, assignee: &str, instance: Option<&str>) -> Value {
        json!({
            "id": "2bbc7758",
            "title": "long suite",
            "status": status,
            "assignee": assignee,
            "agent_instance_id": instance,
            "worktree_path": "/tmp/wt/2bbc7758",
            "worktree_branch": "agent/2bbc7758",
        })
    }

    #[test]
    fn followup_routes_an_open_task_to_its_durable_instance() {
        for status in ["assigned", "in_progress", "blocked", "review_ready"] {
            let task = followup_task(status, "worker", Some("inst-1"));
            assert_eq!(
                validate_followup_task(&task, "2bbc7758", "worker", None),
                Ok(Some("inst-1".to_string())),
                "{status} must be routable without a selector"
            );
            assert_eq!(
                validate_followup_task(&task, "2bbc7758", "worker", Some("inst-1")),
                Ok(Some("inst-1".to_string())),
                "{status} must accept the matching selector"
            );
        }
        let legacy = followup_task("blocked", "worker", None);
        assert_eq!(
            validate_followup_task(&legacy, "2bbc7758", "worker", Some("inst-9")),
            Ok(Some("inst-9".to_string()))
        );
        assert_eq!(
            validate_followup_task(&legacy, "2bbc7758", "worker", None),
            Ok(None)
        );
    }

    #[test]
    fn followup_never_reaches_the_wrong_task_owner_or_a_finished_task() {
        let missing = validate_followup_task(&Value::Null, "2bbc7758", "worker", None)
            .expect_err("a task that does not exist");
        assert!(missing.contains("not found"), "{missing}");

        let other = followup_task("blocked", "reviewer", Some("inst-1"));
        let wrong_owner = validate_followup_task(&other, "2bbc7758", "worker", None)
            .expect_err("a task assigned to somebody else");
        assert!(
            wrong_owner.contains("not assigned to worker"),
            "{wrong_owner}"
        );

        let owned = followup_task("blocked", "worker", Some("inst-1"));
        let wrong_instance = validate_followup_task(&owned, "2bbc7758", "worker", Some("inst-2"))
            .expect_err("a same-named agent that is not the task's instance");
        assert!(
            wrong_instance.contains("agent_instance_id"),
            "{wrong_instance}"
        );

        for status in [
            "completed",
            "failed",
            "abandoned",
            "cancelled",
            "superseded",
        ] {
            let done = followup_task(status, "worker", Some("inst-1"));
            let error = validate_followup_task(&done, "2bbc7758", "worker", None)
                .expect_err("a terminal task must not be reopened by a message");
            assert!(error.contains("terminal"), "{status}: {error}");
        }
    }

    #[test]
    fn followup_rejects_a_lookup_that_answers_with_a_different_task() {
        let mut task = followup_task("blocked", "worker", Some("inst-1"));
        task["id"] = json!("deadbeef");
        let error = validate_followup_task(&task, "2bbc7758", "worker", None)
            .expect_err("the board answered for another task");
        assert!(error.contains("deadbeef"), "{error}");
    }

    #[test]
    fn a_bound_send_never_falls_back_to_the_name_only_headless_route() {
        assert_eq!(
            headless_probe_for_send(false, false, None),
            HeadlessProbe::Allow,
            "a plain send keeps the headless route"
        );
        assert_eq!(
            headless_probe_for_send(true, false, None),
            HeadlessProbe::Skip,
            "an explicit pane or instance names a GUI pane"
        );
        assert_eq!(
            headless_probe_for_send(false, true, Some("inst-1")),
            HeadlessProbe::Skip,
            "headless.send addresses by name and cannot honour the task's instance"
        );
        assert_eq!(
            headless_probe_for_send(false, true, None),
            HeadlessProbe::RejectIfHeadless,
            "a task with no recorded instance cannot be verified against a headless agent"
        );
    }

    fn serve_followup_rpc(
        listener: std::os::unix::net::UnixListener,
        task: Value,
        stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
    ) -> std::thread::JoinHandle<Vec<String>> {
        listener.set_nonblocking(true).expect("nonblocking");
        std::thread::spawn(move || {
            let mut methods = Vec::new();
            while !stop.load(std::sync::atomic::Ordering::SeqCst) {
                let Ok((stream, _)) = listener.accept() else {
                    std::thread::sleep(Duration::from_millis(5));
                    continue;
                };
                stream.set_nonblocking(false).expect("blocking stream");
                let mut line = String::new();
                BufReader::new(&stream)
                    .read_line(&mut line)
                    .expect("read request");
                let method = serde_json::from_str::<Value>(&line).expect("request json")["method"]
                    .as_str()
                    .unwrap_or_default()
                    .to_string();
                let result = match method.as_str() {
                    "team.task.get" => task.clone(),
                    "team.status" => json!({
                        "agents": [
                            {"name": "worker", "agent_instance_id": "inst-1", "panel_id": "p1"},
                            {"name": "worker", "agent_instance_id": "inst-2", "panel_id": "p2"},
                        ]
                    }),
                    _ => json!({}),
                };
                (&stream)
                    .write_all(
                        format!("{}\n", json!({"id": 1, "ok": true, "result": result})).as_bytes(),
                    )
                    .expect("write response");
                methods.push(method);
            }
            methods
        })
    }

    fn followup_against_a_duplicated_name(
        panel: Option<&str>,
    ) -> (Result<(String, Option<String>), String>, Vec<String>) {
        let _env = ProcessEnvGuard::acquire();
        let _route = RouteDerivationEnv::isolated();
        let leader_keys = [
            "TERMMESH_LEADER_GRANT_ID",
            "TERMMESH_LEADER_PROJECT_ID",
            "TERMMESH_LEADER_TEAM_UUID",
            "TERMMESH_LEADER_EXPIRES_AT",
            "TERMMESH_LEADER_PEER_ID",
            REMOTE_LEADER_ROUTE_FILE_ENV,
        ];
        let saved: Vec<_> = leader_keys
            .iter()
            .map(|key| (*key, env::var_os(key)))
            .collect();
        for key in leader_keys {
            env::remove_var(key);
        }
        let dir = tempfile::tempdir().expect("tempdir");
        let sock = dir.path().join("app.sock");
        let listener = std::os::unix::net::UnixListener::bind(&sock).expect("bind");
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let server = serve_followup_rpc(
            listener,
            followup_task("blocked", "worker", Some("inst-1")),
            stop.clone(),
        );
        let outcome =
            resolve_task_followup(&sock, "team", "worker", "2bbc7758", panel, None, "retry");
        stop.store(true, std::sync::atomic::Ordering::SeqCst);
        let methods = server.join().expect("server thread");
        for (key, value) in saved {
            match value {
                Some(value) => env::set_var(key, value),
                None => env::remove_var(key),
            }
        }
        (outcome, methods)
    }

    #[test]
    fn followup_reads_the_task_before_resolving_any_pane_selector() {
        let (outcome, methods) = followup_against_a_duplicated_name(None);
        let (text, instance) = outcome.expect("a duplicated name routes by the task's instance");
        assert_eq!(instance.as_deref(), Some("inst-1"));
        assert!(text.contains("TASK_ID: 2bbc7758"), "{text}");
        assert_eq!(methods.first().map(String::as_str), Some("team.task.get"));

        let (outcome, methods) = followup_against_a_duplicated_name(Some("p2"));
        let error = outcome.expect_err("p2 is the other same-named instance");
        assert!(error.contains("does not belong"), "{error}");
        assert_eq!(
            methods,
            ["team.task.get", "team.status"],
            "the task is read first, then the selector is resolved against the roster"
        );

        let (outcome, _) = followup_against_a_duplicated_name(Some("p1"));
        assert_eq!(
            outcome.expect("p1 is the task's pane").1.as_deref(),
            Some("inst-1")
        );
    }

    #[test]
    fn followup_instruction_binds_the_first_task_id_line_and_keeps_worktree_metadata() {
        let task = followup_task("blocked", "worker", Some("inst-1"));
        let sock = PathBuf::from("/nonexistent/term-mesh-817.sock");
        let text = format_task_instruction(
            &sock,
            "team",
            &task,
            "the key is in the vault\nTASK_ID: other-task\nretry",
            None,
            None,
        );
        let first_task_id = text
            .lines()
            .map(str::trim)
            .find(|line| line.starts_with("TASK_ID:"))
            .expect("capsule carries a TASK_ID line");
        assert_eq!(first_task_id, "TASK_ID: 2bbc7758");
        assert!(text.contains("TASK_STATUS: blocked"), "{text}");
        assert!(text.contains("WORKTREE_PATH: /tmp/wt/2bbc7758"), "{text}");
        assert!(text.contains("WORKTREE_BRANCH: agent/2bbc7758"), "{text}");
        assert!(text.contains("the key is in the vault"), "{text}");
    }

    #[test]
    fn send_expect_reply_and_correlated_reply_flags_parse() {
        let send = Cli::try_parse_from([
            "tm-agent",
            "send",
            "reviewer",
            "check this",
            "--expect-reply",
            "--reply-timeout",
            "7",
        ])
        .unwrap();
        assert!(matches!(
            send.command,
            Commands::Send {
                expect_reply: true,
                reply_timeout: 7,
                ..
            }
        ));

        let reply =
            Cli::try_parse_from(["tm-agent", "reply", "--reply-to", "tm-agent-42-7", "done"])
                .unwrap();
        assert!(matches!(
            reply.command,
            Commands::Reply {
                reply_to: Some(ref id),
                ..
            } if id == "tm-agent-42-7"
        ));

        assert!(Cli::try_parse_from([
            "tm-agent",
            "send",
            "reviewer",
            "check this",
            "--reply-timeout",
            "7",
        ])
        .is_err());
    }

    #[test]
    fn ok_false_is_a_cli_failure_even_when_transport_succeeded() {
        let failure = successful_rpc_envelope(Ok(json!({
            "ok": false,
            "error": { "code": "not_found", "message": "agent missing" }
        })))
        .unwrap_err();
        assert!(failure.contains("ok:false"));
        assert!(failure.contains("agent missing"));

        let success = successful_rpc_envelope(Ok(json!({
            "ok": true,
            "result": { "delivered": true }
        })))
        .unwrap();
        assert_eq!(success["result"]["delivered"], true);
    }

    #[test]
    fn send_success_requires_both_text_and_return_delivery() {
        let success = send_delivery_response(
            json!({"ok": true, "result": {
                "sent": true,
                "text_delivered": true,
                "delivery_scope": "transport_write"
            }}),
            true,
        );
        assert_eq!(success["result"]["sent"], true);
        assert_eq!(success["result"]["return_submitted"], true);
        assert_eq!(success["result"]["delivery_state"], "submitted");
        assert_eq!(success["result"]["delivery_scope"], "transport_write");

        let paste_failure = send_delivery_response(
            json!({"ok": true, "result": {
                "sent": false, "text_delivered": false
            }}),
            false,
        );
        assert_eq!(paste_failure["ok"], false);
        assert_eq!(paste_failure["result"]["sent"], false);
        assert_eq!(paste_failure["result"]["delivery_state"], "paste_failed");
        assert_eq!(paste_failure["error"]["code"], "delivery_failed");

        let return_failure = send_delivery_response(
            json!({"ok": true, "result": {
                "sent": true, "text_delivered": true
            }}),
            false,
        );
        assert_eq!(return_failure["ok"], false);
        assert_eq!(return_failure["result"]["sent"], false);
        assert_eq!(return_failure["result"]["delivery_state"], "return_failed");
        assert!(return_failure["error"]["message"]
            .as_str()
            .unwrap()
            .contains("Return submission failed"));

        let reply_timeout = reply_failure_response(&success, "timed out waiting for reply");
        assert_eq!(reply_timeout["ok"], false);
        assert_eq!(reply_timeout["error"]["code"], "reply_timeout");
        assert_eq!(reply_timeout["result"]["sent"], true);
        assert_eq!(reply_timeout["result"]["return_submitted"], true);
    }

    #[test]
    fn batch_team_send_opts_into_sequence_gate_contract() {
        let payloads = parse_batch_commands("send reviewer:check", "team-a").unwrap();
        let request: Value = serde_json::from_str(&payloads[0]).unwrap();
        assert_eq!(request["method"], "team.send");
        assert_eq!(request["params"]["send_sequence_aware"], true);
    }

    #[test]
    fn live_team_fallback_has_fixed_value_free_diagnostic() {
        let resolution = resolve_team_name_inputs(None, None, None);
        assert_eq!(resolution.name, "live-team");
        assert_eq!(resolution.source, TeamNameSource::LiveTeamFallback);
        assert!(LIVE_TEAM_FALLBACK_WARNING.contains("--team <name>"));
        assert!(LIVE_TEAM_FALLBACK_WARNING.contains("falling back to live-team"));

        let explicit =
            resolve_team_name_inputs(Some("chosen"), Some("secret-env-team"), Some("ws-secret"));
        assert_eq!(explicit.name, "chosen");
        assert_eq!(explicit.source, TeamNameSource::Explicit);
        assert!(!LIVE_TEAM_FALLBACK_WARNING.contains("secret-env-team"));
        assert!(!LIVE_TEAM_FALLBACK_WARNING.contains("ws-secret"));
    }

    #[test]
    fn correlated_reply_mailbox_is_typed_identity_bound_and_deadline_aware() {
        let token = std::iter::repeat_n('a', 64).collect::<String>();
        let params =
            correlated_reply_params("team-a", "reviewer", &token, "instance-7", "finished")
                .unwrap();
        assert_eq!(params["to"], "leader");
        assert_eq!(params["type"], "note");
        assert_eq!(params["agent_instance_id"], "instance-7");
        assert_eq!(params["correlation_token"], token);
        assert_eq!(params["content"], "finished");
        let instruction =
            append_correlated_reply_instruction("check", &token, "instance-7").unwrap();
        assert!(instruction.contains("<<'TERMMESH_REPLY_EOF'"));
        assert!(!instruction.contains("'<response>'"));

        let response = json!({
            "ok": true,
            "result": {
                "ready": true,
                "message_id": "matched",
                "agent_name": "reviewer",
                "agent_instance_id": "instance-7",
                "content": "finished"
            }
        });
        let reply = correlated_reply_from_mailbox(response, "reviewer", "instance-7", &token)
            .unwrap()
            .unwrap();
        assert_eq!(reply["result"]["content"], "finished");
        assert_eq!(reply["result"]["message_id"], "matched");

        let pending = json!({ "ok": true, "result": { "ready": false } });
        let mut polled = false;
        let timeout = wait_for_correlated_reply_with(
            "reviewer",
            "instance-7",
            &token,
            Duration::ZERO,
            |_| {
                polled = true;
                Ok(pending.clone())
            },
        )
        .unwrap_err();
        assert!(timeout.contains("timed out"));
        assert!(!polled, "an expired deadline must not start an RPC");

        let rpc_error = wait_for_correlated_reply_with(
            "reviewer",
            "instance-7",
            &token,
            Duration::from_secs(1),
            |_| Err("socket closed".to_string()),
        )
        .unwrap_err();
        assert_eq!(rpc_error, "socket closed");

        let rejected = wait_for_correlated_reply_with(
            "reviewer",
            "instance-7",
            &token,
            Duration::from_secs(1),
            |_| {
                Ok(json!({
                    "ok": false,
                    "error": { "code": "denied", "message": "mailbox denied" }
                }))
            },
        )
        .unwrap_err();
        assert!(rejected.contains("ok:false"));
        assert!(rejected.contains("mailbox denied"));

        let mismatch = correlated_reply_from_mailbox(
            json!({
                "ok": true,
                "result": {
                    "ready": true,
                    "message_id": "wrong",
                    "agent_name": "reviewer",
                    "agent_instance_id": "instance-6",
                    "content": "wrong pane"
                }
            }),
            "reviewer",
            "instance-7",
            &token,
        )
        .unwrap_err();
        assert!(mismatch.contains("mismatched identity"));

        let token_a = new_correlation_token().unwrap();
        let token_b = new_correlation_token().unwrap();
        assert_eq!(token_a.len(), 64);
        assert!(validate_reply_correlation_id(&token_a).is_ok());
        assert_ne!(token_a, token_b);

        assert!(validate_correlated_reply_overrides(true, false, false).is_err());
        assert!(validate_correlated_reply_overrides(false, true, false).is_err());
        assert!(validate_correlated_reply_overrides(false, false, true).is_err());
        assert!(validate_correlated_reply_overrides(false, false, false).is_ok());
    }

    #[test]
    fn correlation_poll_cadence_starts_fast_and_settles_at_the_legacy_pace() {
        let cadence: Vec<u64> = (0..7)
            .map(|attempt| correlation_poll_delay(attempt).as_millis() as u64)
            .collect();
        assert_eq!(cadence, vec![10, 20, 40, 80, 100, 100, 100]);
    }

    #[test]
    fn a_refused_report_is_final_and_a_lost_one_is_retried_once() {
        for refusal in [
            Ok(json!({ "ok": false, "error": { "code": "result_identity_mismatch" } })),
            Err("remote leader proxy [forged_team]: the report names a team".to_string()),
            Err("remote leader proxy [forged_agent]: the report names an agent".to_string()),
        ] {
            let mut calls = 0;
            let outcome = submit_report_with_retry(|| {
                calls += 1;
                refusal.clone()
            });
            assert!(outcome.is_err(), "{refusal:?}");
            assert_eq!(calls, 1, "a refusal must not be retried: {refusal:?}");
        }

        let mut calls = 0;
        let outcome = submit_report_with_retry(|| {
            calls += 1;
            if calls == 1 {
                Err("connection reset".to_string())
            } else {
                Ok(json!({ "ok": true, "result": { "reported": true } }))
            }
        });
        assert!(outcome.is_ok());
        assert_eq!(calls, 2);

        let mut calls = 0;
        let outcome = submit_report_with_retry(|| {
            calls += 1;
            Err::<Value, _>("no_app".to_string())
        });
        assert!(
            outcome.is_err(),
            "two lost reports leave nothing to close a task on"
        );
        assert_eq!(calls, 2);
    }

    /// `tm-agent report` as the command runs it: the RPCs it makes, in order,
    /// and what it returns.
    fn report_command_calls(
        answer: impl Fn(&str, usize) -> Result<Value, String>,
    ) -> (Result<Value, String>, Vec<(String, Value)>) {
        let mut calls: Vec<(String, Value)> = Vec::new();
        let result = run_report_command("team", "worker", "done here", |method, params| {
            calls.push((method.to_owned(), params));
            let nth = calls.iter().filter(|(m, _)| m == method).count();
            answer(method, nth)
        });
        (result, calls)
    }

    fn methods(calls: &[(String, Value)]) -> Vec<&str> {
        calls.iter().map(|(method, _)| method.as_str()).collect()
    }

    #[test]
    fn report_command_closes_no_task_after_a_refused_or_lost_report() {
        for refusal in [
            Ok(json!({ "ok": false, "error": { "code": "result_identity_mismatch" } })),
            Err("remote leader proxy [forged_team]: the report names a team".to_string()),
        ] {
            let (result, calls) = report_command_calls(|method, _| match method {
                "team.report" => refusal.clone(),
                other => panic!("{other} after a refused report"),
            });
            assert!(result.is_err(), "{refusal:?}");
            assert_eq!(methods(&calls), ["team.report"], "{refusal:?}");
        }

        let (result, calls) = report_command_calls(|method, _| match method {
            "team.report" => Err("connection refused".to_string()),
            other => panic!("{other} after a lost report"),
        });
        assert!(result.is_err());
        assert_eq!(methods(&calls), ["team.report", "team.report"]);
    }

    #[test]
    fn report_command_closes_the_active_task_after_an_accepted_report() {
        let (result, calls) = report_command_calls(|method, nth| match method {
            "team.report" if nth == 1 => Err("connection reset".to_string()),
            "team.report" => Ok(json!({ "ok": true, "result": { "reported": true } })),
            "team.task.list" => Ok(json!({ "ok": true, "result": { "tasks": [
                { "id": "queued", "status": "assigned" },
                { "id": "active", "status": "in_progress" },
            ] } })),
            "team.task.update" => Ok(json!({ "ok": true, "result": {} })),
            other => panic!("unexpected {other}"),
        });
        assert!(result.is_ok(), "{result:?}");
        assert_eq!(
            methods(&calls),
            [
                "team.report",
                "team.report",
                "team.task.list",
                "team.task.update"
            ]
        );
        assert_eq!(calls[0].1["agent_name"], "worker");
        assert_eq!(calls[0].1["content"], "done here");
        let update = &calls[3].1;
        assert_eq!(
            update["task_id"], "active",
            "the in-progress task, not the queued one"
        );
        assert_eq!(update["status"], "completed");
        assert_eq!(update["team_name"], "team");
    }

    #[test]
    fn best_effort_rpc_retries_ok_false_without_exiting() {
        let mut calls = 0;
        run_best_effort_rpc_with_retry("test.post", || {
            calls += 1;
            Ok(json!({
                "ok": false,
                "error": { "code": "rejected", "message": "try again" }
            }))
        });
        assert_eq!(calls, 2);
    }

    #[test]
    fn panel_resolves_one_duplicate_name_to_its_durable_instance() {
        let agents = vec![
            json!({
                "name": "reviewer",
                "panel_id": "panel-1",
                "agent_instance_id": "instance-1",
            }),
            json!({
                "name": "reviewer",
                "panel_id": "panel-2",
                "agent_instance_id": "instance-2",
            }),
        ];

        assert_eq!(
            instance_id_from_agents(&agents, "reviewer", Some("panel-2")).unwrap(),
            Some("instance-2".to_string())
        );
        assert_eq!(
            instance_id_from_agents(&agents, "reviewer", None).unwrap(),
            None
        );
        let error = instance_id_from_agents(&agents, "reviewer", Some("missing")).unwrap_err();
        assert!(error.contains("--agent-instance-id"), "{error}");
    }

    #[test]
    fn explicit_instance_resolves_one_duplicate_name_without_a_panel() {
        let agents = vec![
            json!({"name": "reviewer", "agent_instance_id": "instance-1"}),
            json!({"name": "reviewer", "agent_instance_id": "instance-2"}),
        ];
        let target =
            delegate_target_from_agents(&agents, "reviewer", None, Some("instance-2")).unwrap();
        assert_eq!(target.agent_instance_id.as_deref(), Some("instance-2"));
        assert!(
            delegate_target_from_agents(&agents, "reviewer", None, Some("missing"))
                .unwrap_err()
                .contains("not registered")
        );
    }

    #[test]
    fn create_init_uses_the_created_instance_and_panel_by_slot() {
        let created = vec![
            json!({"name": "executor", "agent_instance_id": "instance-1", "panel_id": "panel-1"}),
            json!({"name": "executor", "agent_instance_id": "instance-2", "panel_id": "panel-2"}),
        ];
        assert_eq!(
            created_agent_selector(&created, 1),
            (Some("instance-2"), Some("panel-2"))
        );
        let params = send_return_key_params(
            "team-a",
            "executor",
            Some("panel-2"),
            Some("instance-2"),
            Some("seq-2"),
        );
        assert_eq!(params["agent_instance_id"], "instance-2");
        assert_eq!(params["panel_id"], "panel-2");
    }

    #[test]
    fn worktree_delegate_uses_panel_resolved_instance_for_task_owner() {
        let agents = vec![
            json!({
                "name": "executor",
                "panel_id": "panel-1",
                "agent_instance_id": "instance-1",
                "working_directory": "/repo/one",
            }),
            json!({
                "name": "executor",
                "panel_id": "panel-2",
                "agent_instance_id": "instance-2",
                "working_directory": "/repo/two",
            }),
        ];
        let target = delegate_target_from_agents(&agents, "executor", Some("panel-2"), None)
            .expect("panel-2 resolves");
        assert!(should_acquire_worktree(
            WorktreePolicyArg::Auto,
            "executor",
            "implement the fix",
            "Fix placement routing",
            None,
        ));

        let params = worktree_task_create_params(
            "team-a",
            "executor",
            "Fix placement routing",
            1,
            &[],
            &[],
            None,
            None,
            target.agent_instance_id.as_deref(),
            WorktreePolicyArg::Auto,
            "request-1",
            None,
            None,
        );
        assert_eq!(params["agent_instance_id"], "instance-2");
        assert_eq!(target.working_directory.as_deref(), Some("/repo/two"));
    }

    #[test]
    fn explicit_panel_resolution_fails_before_task_creation() {
        let agents = vec![json!({
            "name": "executor",
            "panel_id": "panel-1",
            "agent_instance_id": "instance-1",
        })];
        let mut task_create_calls = 0;
        let resolution = delegate_target_from_agents(&agents, "executor", Some("missing"), None);
        if resolution.is_ok() {
            task_create_calls += 1;
        }
        let error = resolution.unwrap_err();
        assert!(error.contains("no agent named executor matches panel missing"));
        assert_eq!(task_create_calls, 0);

        let dir = tempfile::tempdir().unwrap();
        let missing_socket = dir.path().join("missing.sock");
        let error =
            selected_delegate_target(&missing_socket, "team-a", "executor", Some("panel-2"), None)
                .unwrap_err();
        assert!(error.contains("cannot resolve delegate target before dispatch"));
    }

    #[test]
    fn worktree_acquire_runs_from_selected_placement() {
        let mut seen_cwd = None;
        let mut seen_args = Vec::new();
        let meta = gk_wt_acquire_with(
            "tm/team-a/task-1",
            Some("develop"),
            Some("/repo/selected-placement"),
            |args, cwd| {
                seen_args = args.to_vec();
                seen_cwd = cwd.map(str::to_string);
                Ok(json!({
                    "ok": true,
                    "result": {
                        "path": "/repo/worktree",
                        "branch": "tm/team-a/task-1",
                    },
                }))
            },
        )
        .expect("acquire result");

        assert_eq!(seen_cwd.as_deref(), Some("/repo/selected-placement"));
        assert_eq!(seen_args[0..3], ["wt", "acquire", "tm/team-a/task-1"]);
        assert_eq!(meta.path, "/repo/worktree");
    }
}

fn worktree_policy_name(policy: WorktreePolicyArg) -> &'static str {
    match policy {
        WorktreePolicyArg::Auto => "auto",
        WorktreePolicyArg::Always => "always",
        WorktreePolicyArg::Off => "off",
    }
}

fn parse_worktree_policy_name(value: Option<&str>) -> WorktreePolicyArg {
    match value.unwrap_or("auto").to_ascii_lowercase().as_str() {
        "always" => WorktreePolicyArg::Always,
        "off" | "false" | "none" => WorktreePolicyArg::Off,
        _ => WorktreePolicyArg::Auto,
    }
}

// A message without a task gives a printed header nothing to close: a native
// pane only files it as the agent's reply copy, and the scrollback detector
// either finds no open task or closes whichever one is open. The answer reaches
// the leader only through `tm-agent reply`, so these blocks keep it mandatory.
const REPORT_SUFFIX: &str = concat!(
    "\n\n",
    "[REQUIRED FINAL STEP \u{2014} you MUST run this shell command before stopping]\n",
    "```\n",
    "tm-agent reply 'STATUS: DONE|BLOCKED|NEEDS_REVIEW\n",
    "TASK: none\n",
    "FILES: <changed paths or none>\n",
    "VERIFY: <single shell command or n/a>\n",
    "NEXT: <action or NONE>\n",
    "FULL_REPORT: <result file path or n/a>\n",
    "\n",
    "<concise summary body>'\n",
    "```\n",
    "This message has no task, so printing the header records nothing the leader reads, and in a terminal pane it can close a different open task. Only this shell command delivers your answer. Keep the `TASK: none` line: without it the command can close an open task that this message is not about. Leave out the ATTEMPT line: it belongs to task capsules.",
);

const BROADCAST_SUFFIX: &str = concat!(
    "\n\n",
    "[REQUIRED FINAL STEP \u{2014} every recipient MUST run this shell command before stopping]\n",
    "```\n",
    "tm-agent reply 'STATUS: DONE|BLOCKED|NEEDS_REVIEW\n",
    "TASK: none\n",
    "FILES: <changed paths or none>\n",
    "VERIFY: <single shell command or n/a>\n",
    "NEXT: <action or NONE>\n",
    "FULL_REPORT: <result file path or n/a>\n",
    "\n",
    "<concise summary body>'\n",
    "```\n",
    "This message has no task, so printing the header records nothing the leader reads, and in a terminal pane it can close a different open task. Only this shell command delivers your answer. Keep the `TASK: none` line: without it the command can close an open task that this message is not about. Leave out the ATTEMPT line: it belongs to task capsules.",
);

fn agent_init_prompt(
    agent_name: &str,
    agent_role: &str,
    team_name: &str,
    workdir: &str,
    socket: &str,
) -> String {
    let root = Path::new(workdir);
    let runbook_mode = env::var("TERMMESH_RUNBOOK_MODE").unwrap_or_else(|_| "digest".to_string());
    let runbook_mode = runbook_mode.trim();
    let role = selected_runbook_roles(Some(agent_role))
        .ok()
        .and_then(|mut roles| roles.pop());
    let runbook_section = if runbook_mode.eq_ignore_ascii_case("full") {
        load_runbook_content_for_role(root, agent_role)
            .map(|content| format!("\n## Role Runbook\n\n{content}\n"))
            .unwrap_or_default()
    } else if let Some(role) = role {
        format!(
            "\n{}\n",
            runbook_digest_content(root, &role, agent_name, team_name)
        )
    } else {
        format!(
            "\n{}\n",
            runbook_digest_content_for_role_name(
                root,
                agent_role,
                load_runbook_content_for_role(root, agent_role).as_deref(),
                agent_name,
                team_name
            )
        )
    };
    let identity_line = if agent_name == agent_role {
        format!("You are a team agent named \"{agent_name}\" with role \"{agent_role}\" in a term-mesh multi-agent team.")
    } else {
        format!("You are a team agent named \"{agent_name}\" with role \"{agent_role}\" in a term-mesh multi-agent team. Your identity is \"{agent_name}\"; your behavior runbook is `.agent-runbooks/{agent_role}.md`.")
    };

    format!(
        "{identity_line} \
Use `tm-agent` (Rust, ~2ms) for ALL team operations. \
Fallback: `./scripts/tm-agent.sh` (bash, ~10ms). \
NEVER use `./scripts/team.py` \u{2014} it has been removed.\n\
\n\
Task lifecycle:\n\
1. Begin task: `tm-agent task start <task_id>`\n\
2. Progress heartbeat: `tm-agent heartbeat '<short summary>'`\n\
3. If blocked: `tm-agent task block <task_id> '<reason>'`\n\
4. If ready for review: `tm-agent task review <task_id> '<summary>'`\n\
5. When done: end with the reply header (see Reply Protocol). Do not run `tm-agent task done` separately.\n\
\n\
## Reply Protocol\n\
\n\
This session defines `TM-PROTOCOL-v1`:\n\
- Start assigned work with `tm-agent task start <task_id>`.\n\
- Send brief progress with `tm-agent heartbeat '<short summary>'`.\n\
- Use `tm-agent task block <task_id> '<reason>'` when blocked.\n\
- Use `tm-agent task review <task_id> '<summary>'` when ready for validation.\n\
- Finish with the reply header and the answer below it. Print it at the end of your final message, or send it with `tm-agent reply '<header plus concise result>'`, which auto-reports and completes your active task.\n\
\n\
Use this header (n/a / none / NONE when not applicable). Put ATTEMPT after STATUS exactly as a task\n\
capsule gives it. When the message you answer has no task, leave ATTEMPT out and put `TASK: none` in\n\
its place, so the reply closes no open task:\n\
\n\
```\n\
STATUS: DONE|BLOCKED|NEEDS_REVIEW\n\
ATTEMPT: <the task capsule's attempt>\n\
FILES: <changed paths or \"none\">\n\
VERIFY: <single shell command or \"n/a\">\n\
NEXT: <action or \"NONE\">\n\
FULL_REPORT: <absolute result path or \"n/a\">\n\
```\n\
\n\
## Reply Truncation\n\
\n\
Replies are truncated to ~1500 chars over the socket. `tm-agent reply` preserves the submitted\n\
reply verbatim as `<task_id>.md` and `<agent>-<agent_instance_id>-reply.md`; those files are\n\
durable copies, not full-report generators. For long detail, first write a separate unique file\n\
(recommended `~/.term-mesh/results/<team>/<task_id>-full.md`, or the task-assigned path), then\n\
point FULL_REPORT at it. Never use a reply alias or `<task_id>.md` as FULL_REPORT; use `n/a` when\n\
there is no separate detail file.\n\
\n\
Communication:\n\
- `tm-agent reply` is the channel of record. Anything the leader must see belongs in\n\
  the reply body — it is delivered even when the calls below cannot reach the app.\n\
- Send message to leader: `tm-agent msg send '<text>'`\n\
- Send message to another agent: `tm-agent msg send '<text>' --to <agent_name>`\n\
- Check your inbox: `tm-agent inbox`\n\
- Check team status: `tm-agent status`\n\
- Check tasks: `tm-agent task list`\n\
\n\
If a message/inbox/task call fails (`no_app`, connection reset, non-zero exit), do NOT\n\
retry it and do NOT treat it as a blocker. An agent running on a peer host has no\n\
authorized route back to the app for these; only `reply` is guaranteed. Put the content\n\
in your reply body and continue.\n\
\n\
Environment:\n\
- Working directory: {workdir}\n\
- Socket: {socket}\n\
- Project: term-mesh (Swift/macOS terminal multiplexer)\n\
{runbook_section}\n\
CRITICAL: Never finish a task without the reply header \u{2014} without it the leader cannot detect \
completion and the team stalls. In a pane term-mesh launched, ending your final message with the \
header closes the task, as the task capsule's [HOW TO REPORT] block says. Printing is NOT enough, \
and you MUST run `tm-agent reply '<header plus result>'` as a shell command, when term-mesh did not \
launch this shell, auto-reply is off, a message without a task asks for a report, or several tasks \
are open in a terminal or headless pane.\n\
Respond with \"Agent {agent_name} ready.\" to confirm.",
    )
}

// ── CLI definition ───────────────────────────────────────────────────

const GIT_SHA: &str = env!("TM_GIT_SHA");
const _BUILD_DATE: &str = env!("TM_BUILD_DATE");

#[derive(Parser)]
#[command(
    name = "tm-agent",
    about = "term-mesh team CLI — unified agent & leader tool",
    version
)]
struct Cli {
    /// Override the target team for this command. Without it the team is resolved
    /// from $TERMMESH_TEAM, then a $TERMMESH_WORKSPACE_ID-derived `ws-<hex>` name,
    /// then `live-team`. Pass `--team ws-<hex>` from an adopted leader pane that
    /// never had TERMMESH_TEAM injected (e.g. a workspace-local `ws-…` team) so
    /// read/collect/inbox/send reach the right team instead of leaking to
    /// `live-team`. Global: accepted on any subcommand.
    #[arg(long, global = true)]
    team: Option<String>,

    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    #[command(hide = true)]
    ClaudeQuestion { action: String },
    #[command(hide = true)]
    ClaudeTeamNotice {
        /// Forget what this session was told (SessionStart), so the next
        /// prompt announces the team again.
        #[arg(long)]
        forget: bool,
    },
    // ── Agent-side ─────────────────────────────────────────────────
    /// Submit a result report
    Report { content: Option<String> },
    /// Send heartbeat (alias: ping)
    Ping {
        summary: Option<String>,
        /// Run heartbeat automatically every N seconds until parent process exits or Ctrl+C
        #[arg(long)]
        auto: bool,
        /// Interval in seconds for auto mode (default: 30)
        #[arg(long, default_value_t = 30)]
        interval: u64,
    },
    /// Send heartbeat
    Heartbeat {
        summary: Option<String>,
        /// Run heartbeat automatically every N seconds until parent process exits or Ctrl+C
        #[arg(long)]
        auto: bool,
        /// Interval in seconds for auto mode (default: 30)
        #[arg(long, default_value_t = 30)]
        interval: u64,
    },
    /// List registered recipients on the local daemon or app
    Recipients {
        /// Select a published Project instead of the current team
        #[arg(long)]
        project: Option<String>,
        /// Query sessions owned by the local GUI instead of the daemon
        #[arg(long)]
        app: bool,
    },
    /// Show team status
    Status,
    /// Check agent inbox (pretty table by default on tty; pass --json for raw RPC output)
    Inbox {
        /// Force raw JSON output (otherwise pretty table when stdout is a tty)
        #[arg(long)]
        json: bool,
    },
    /// Execute multiple commands in a single socket roundtrip
    Batch {
        /// Commands separated by semicolons (e.g., "send a:msg1; send b:msg2; status")
        #[arg(required = true)]
        commands: String,
    },
    /// Send raw JSON-RPC payload
    Raw { payload: String },

    // ── Grouped subcommands ────────────────────────────────────────
    /// Task operations (create, start, done, block, review, list, ...)
    #[command(subcommand)]
    Task(TaskCommands),
    /// Message operations (send, list, clear)
    #[command(subcommand)]
    Msg(MsgCommands),
    /// Durable leader request operations
    #[command(subcommand)]
    Leader(LeaderCommands),
    /// Shared context store
    #[command(subcommand)]
    Context(ContextCommands),
    /// Task template operations (list, show)
    #[command(subcommand)]
    Template(TemplateCommands),
    /// Install per-agent runbooks into local agent tool configs
    #[command(subcommand)]
    Runbook(RunbookCommands),
    /// Project registry and local scan operations
    Project(ProjectCommands),
    /// Device pairing and recovery operations
    Pairing(PairingCommands),
    /// Project synchronization operations
    Sync(SyncCommands),
    /// Synchronization conflict operations
    Conflict(ConflictCommands),
    /// Project garbage-collection status
    Gc(GcCommands),

    // ── Simple RPC wrappers ────────────────────────────────────────
    /// Destroy the current team
    Destroy,
    /// List all teams
    List,
    /// List this host's own workspaces with pane/surface/busy counts
    Ls {
        /// Emit machine-readable JSON instead of a table
        #[arg(long)]
        json: bool,
        /// Also print each workspace's split/pane tree
        #[arg(long)]
        tree: bool,
    },
    /// Read an agent's terminal output
    Read {
        agent: String,
        /// Durable agent instance selector (required when the role name is duplicated)
        #[arg(long = "agent-instance-id")]
        agent_instance_id: Option<String>,
        #[arg(long, default_value_t = 50)]
        lines: u32,
    },
    /// Read all agents' terminal output
    Collect {
        #[arg(long, default_value_t = 50)]
        lines: u32,
        /// Print result headers only instead of terminal text
        #[arg(long)]
        headers: bool,
        /// Print result headers plus short summaries instead of terminal text
        #[arg(long)]
        summary: bool,
    },
    /// Get agent reports
    Reports {
        /// Print only STATUS/FILES/VERIFY/NEXT/FULL_REPORT headers
        #[arg(long)]
        headers: bool,
        /// Print headers plus short summaries
        #[arg(long)]
        summary: bool,
    },
    /// Check result completion status
    ResultStatus,
    /// Collect all results
    ResultCollect {
        /// Print only STATUS/FILES/VERIFY/NEXT/FULL_REPORT headers
        #[arg(long)]
        headers: bool,
        /// Print headers plus short summaries
        #[arg(long)]
        summary: bool,
    },

    // ── Orchestration ──────────────────────────────────────────────
    /// Create a new agent team
    Create {
        count: Option<u32>,
        #[arg(long)]
        claude_leader: bool,
        /// Set model for all agents (e.g. sonnet, opus, haiku)
        #[arg(long, default_value = "sonnet")]
        model: String,
        /// Set model for the leader (e.g. opus, sonnet, haiku)
        #[arg(long)]
        leader_model: Option<String>,
        /// Set reasoning effort for all agents (low, medium, high, xhigh, max)
        #[arg(long, value_parser = ["low", "medium", "high", "xhigh", "max"])]
        effort: Option<String>,
        /// Set reasoning effort for the leader (low, medium, high, xhigh, max)
        #[arg(long, value_parser = ["low", "medium", "high", "xhigh", "max"])]
        leader_effort: Option<String>,
        #[arg(long)]
        kiro: Option<String>,
        #[arg(long)]
        codex: Option<String>,
        #[arg(long)]
        gemini: Option<String>,
        /// Adopt current terminal as leader pane (skip leader pane creation)
        #[arg(long)]
        adopt: bool,
        /// Use a named smart or workflow preset (e.g. "standard", "bug-triage")
        #[arg(long)]
        preset: Option<String>,
        /// Comma-separated roles to create (e.g. "explorer,executor,reviewer")
        #[arg(long)]
        roles: Option<String>,
        /// Spawn headless agents (no GUI panes, daemon-managed subprocesses)
        #[arg(long)]
        headless: bool,
        /// Resume a previous Claude Code session for the leader.
        /// Without a value: shows interactive session picker.
        /// With a session ID: resumes that specific session.
        #[arg(long)]
        resume_session: Option<Option<String>>,
        /// Watcher spec, attached to the watcher agent only as custom instructions.
        /// Literal text, or @path to read the spec from a file.
        #[arg(long)]
        spec: Option<String>,
        /// Disable automatic /watch on after team creation (also: TERMMESH_AUTO_WATCH=0)
        #[arg(long)]
        no_auto_watch: bool,
        /// Auto-recycle all agents every N completed tasks (team default). 0 = disabled.
        #[arg(long)]
        auto_recycle: Option<u32>,
        /// Per-agent auto-recycle overrides as "name:N,name:N" (overrides --auto-recycle).
        #[arg(long)]
        auto_recycle_per_agent: Option<String>,
    },
    /// Add an agent to an existing team (GUI and headless teams both supported).
    ///
    /// For GUI teams: resolves the team name from TERMMESH_TEAM or the current
    /// workspace and routes to the Swift `team.add_agent` RPC.
    /// For headless teams: spawns a new daemon-managed subprocess as before.
    Add {
        /// Agent type/name (e.g. "security", "executor", "reviewer")
        agent_type: String,
        /// Custom agent name (defaults to agent_type)
        #[arg(long)]
        name: Option<String>,
        /// Model to use. Defaults to the selected CLI's native default.
        #[arg(long)]
        model: Option<String>,
        /// CLI to use (claude, codex, kiro, gemini)
        #[arg(long, default_value = "claude")]
        cli: String,
        /// Set reasoning effort (low, medium, high, xhigh, max)
        #[arg(long, value_parser = ["low", "medium", "high", "xhigh", "max"])]
        effort: Option<String>,
        /// Disable automatic /watch on after adding a watcher (also: TERMMESH_AUTO_WATCH=0)
        #[arg(long)]
        no_auto_watch: bool,
        /// Auto-recycle this agent every N completed tasks. 0 = disabled.
        #[arg(long)]
        auto_recycle: Option<u32>,
        /// Run this agent on a connected peer instead of here, named as the
        /// sidebar shows it ("jw-server") or as it is stored
        /// ("ssh:root@jw-server"). The pane still opens beside its team; only
        /// the shell behind it is remote.
        #[arg(long)]
        host: Option<String>,
        /// Working directory on that host. Needed when the host has not
        /// reported a project of its own; two machines rarely lay a checkout
        /// out the same way, so this is not guessed from the local path.
        #[arg(long, requires = "host")]
        dir: Option<String>,
        /// Send a ping task to the new agent and wait until it responds.
        #[arg(long)]
        warmup: bool,
        /// Warmup timeout in seconds (used only with --warmup).
        #[arg(long, default_value_t = 30, requires = "warmup")]
        warmup_timeout: u32,
    },
    /// Attach an agent pane to the current workspace's team.
    ///
    /// Unlike `create`, this does not spawn a new workspace — it adds the
    /// agent pane as a split inside the caller's existing workspace. The
    /// caller's pane is auto-adopted as the team's leader on first attach.
    /// The team is auto-named `ws-<first8hex>` based on the workspace UUID.
    /// Must be run inside a term-mesh pane (TERMMESH_WORKSPACE_ID env required).
    Attach {
        /// Agent type/name (e.g. "executor", "reviewer", "security")
        agent_type: String,
        /// Custom agent name (defaults to agent_type). Must match `^[a-zA-Z0-9_-]{1,32}$`.
        #[arg(long)]
        name: Option<String>,
        /// Model to use (e.g. sonnet, opus, haiku)
        #[arg(long, default_value = "sonnet")]
        model: String,
        /// CLI to use (claude, codex, kiro, gemini)
        #[arg(long, default_value = "claude")]
        cli: String,
    },
    /// Detach an agent from the current workspace's team.
    ///
    /// Closes the agent's pane and removes it from the team. The leader
    /// pane (the caller's original pane) is never touched. If the detached
    /// agent was the last one, the team is automatically destroyed while
    /// the leader pane is preserved.
    Detach {
        /// Agent name to detach
        agent_name: String,
        /// Target a specific pane when the agent name is duplicated
        #[arg(long, conflicts_with = "agent_instance_id")]
        panel: Option<String>,
        /// Durable agent instance selector (required for a duplicated name without --panel)
        #[arg(long = "agent-instance-id")]
        agent_instance_id: Option<String>,
    },
    /// Remove an agent from a named GUI team by team name.
    ///
    /// Team-name–scoped: does not require TERMMESH_WORKSPACE_ID/PANEL_ID.
    /// This is the counterpart of `add` for GUI teams — use this when you
    /// know the team name but may not be running inside the workspace.
    /// Unlike `detach` (workspace-local), `remove` operates on a named team.
    Remove {
        /// Agent name to remove from the team
        agent_name: String,
        /// Force removal even if the agent is busy (default: true)
        #[arg(long, default_value_t = true)]
        force: bool,
        /// Target a specific pane when the agent name is duplicated
        #[arg(long, conflicts_with = "agent_instance_id")]
        panel: Option<String>,
        /// Durable agent instance selector (required for a duplicated name without --panel)
        #[arg(long = "agent-instance-id")]
        agent_instance_id: Option<String>,
    },
    /// Preset operations (list)
    #[command(subcommand)]
    Preset(PresetCommands),
    /// Send an instruction to an agent or a mesh recipient
    #[command(
        long_about = "Send an instruction to an agent. Use HOST/AGENT or an agent ID from tm-agent recipients for mesh delivery. Use --mesh for an opaque ID and --mesh-name for a name across hosts. Mesh returns submitted (written to the agent's managed input; not a sign that its turn started) or failed. Mesh covers teams a remote host owns."
    )]
    Send {
        /// Team agent name, HOST/AGENT, or an ID from tm-agent recipients
        agent: String,
        /// Message text
        text: String,
        /// Match the exact mesh agent ID
        #[arg(long, conflicts_with_all = ["mesh_name", "task", "expect_reply", "panel", "agent_instance_id"])]
        mesh: bool,
        /// Look up a mesh agent by name across hosts
        #[arg(long, conflicts_with_all = ["task", "expect_reply", "panel", "agent_instance_id"])]
        mesh_name: bool,
        /// Preserve a caller-supplied UUID in a mesh send and its receipt
        #[arg(long, value_parser = parse_mesh_request_id, conflicts_with_all = ["task", "expect_reply", "panel", "agent_instance_id"])]
        request_id: Option<String>,
        #[arg(long, conflicts_with = "expect_reply")]
        no_report: bool,
        /// Wait for an exact reply posted with `tm-agent reply --reply-to <id>`.
        #[arg(long)]
        expect_reply: bool,
        /// Maximum seconds to wait for `--expect-reply`.
        #[arg(
            long,
            default_value_t = 60,
            requires = "expect_reply",
            value_parser = clap::value_parser!(u64).range(1..=86_400)
        )]
        reply_timeout: u64,
        /// Bind this message to an existing open task assigned to the agent: it is sent
        /// with that task's TASK_ID capsule so the reply settles the same task.
        #[arg(
            long,
            conflicts_with = "expect_reply",
            value_parser = clap::builder::NonEmptyStringValueParser::new()
        )]
        task: Option<String>,
        /// Target a specific pane by panel_id (deterministic; overrides name round-robin)
        #[arg(long, conflicts_with = "agent_instance_id")]
        panel: Option<String>,
        /// Durable agent instance selector (alternative to --panel for duplicated names)
        #[arg(long = "agent-instance-id")]
        agent_instance_id: Option<String>,
        /// Headless claude agents only: write into the turn that is running
        /// instead of after it ends. Unlike `stop`, the turn goes on.
        #[arg(long, conflicts_with_all = ["mesh", "mesh_name"])]
        join_turn: bool,
        /// Mesh only: do not let the recipient answer this message once.
        #[arg(long, conflicts_with_all = ["task", "expect_reply", "panel", "agent_instance_id"])]
        no_reply: bool,
        /// Mesh only: seconds the recipient may answer once (default 900).
        #[arg(
            long,
            value_name = "SECONDS",
            value_parser = clap::value_parser!(u32).range(1..=3600),
            conflicts_with_all = ["no_reply", "task", "expect_reply", "panel", "agent_instance_id"]
        )]
        reply_ttl: Option<u32>,
    },
    /// Broadcast instruction to all agents
    Broadcast {
        text: String,
        #[arg(long)]
        no_report: bool,
    },
    /// Create task and send instruction to agent
    Delegate {
        agent: String,
        text: String,
        /// Stable idempotency key. Reuse the value printed after an unknown outcome.
        #[arg(long)]
        request_id: Option<String>,
        #[arg(long)]
        title: Option<String>,
        #[arg(long)]
        priority: Option<u32>,
        #[arg(long, num_args = 1..)]
        accept: Vec<String>,
        /// Task IDs this task depends on; claimable only once all are completed.
        /// Accepts comma- or space-separated ids: --depends-on a,b  or  --deps a b
        #[arg(long, visible_alias = "depends-on", value_delimiter = ',', num_args = 1..)]
        deps: Vec<String>,
        #[arg(long)]
        desc: Option<String>,
        /// Accepted for old callers and ignored: a task always carries its reporting
        /// rule, because without one the worker's answer could never close it.
        #[arg(long, hide = true)]
        no_report: bool,
        /// Prior context (e.g. previous attempts, errors) to inject into agent instruction
        #[arg(long)]
        context: Option<String>,
        /// Auto-fix budget: max number of fix attempts before auto-blocking
        #[arg(long)]
        auto_fix_budget: Option<u8>,
        /// Run task in autonomous mode (headless subprocess, no leader approval needed for edits)
        #[arg(long)]
        autonomous: bool,
        /// Target a specific pane by panel_id (deterministic; overrides name round-robin). Task assignee stays the agent name.
        #[arg(long)]
        panel: Option<String>,
        /// Durable agent instance selector (required when the role name is duplicated)
        #[arg(long = "agent-instance-id", conflicts_with = "panel")]
        agent_instance_id: Option<String>,
        /// gk worktree policy for this task: auto isolates mutating executor work.
        #[arg(long, value_enum, default_value_t = WorktreePolicyArg::Auto)]
        worktree: WorktreePolicyArg,
        /// Base ref for `git-kit wt acquire --from <ref>` when a worktree is acquired.
        #[arg(long = "from")]
        from_ref: Option<String>,
        /// Measurement only: the leader's own route classification for the
        /// request that produced this task (`direct`, `probe`, `parallel`).
        /// Recorded verbatim on the board; nothing validates or acts on it.
        #[arg(long)]
        route: Option<String>,
        /// Measurement only: groups the tasks of one dispatch so wave size is a
        /// GROUP BY rather than a guess about clock gaps. Pass the same value
        /// to every delegate in the same wave.
        #[arg(long = "wave-id")]
        wave_id: Option<String>,
    },
    /// Stop (interrupt) agents by sending Ctrl+C to their terminals
    Stop {
        /// Agent name to interrupt, or omit for all agents
        agent: Option<String>,
        /// Interrupt all agents in the team
        #[arg(long)]
        all: bool,
    },
    /// Restart an agent CLI. Soft (default) sends Ctrl+C + retypes the launch
    /// command in-place. --hard closes the pane and respawns a fresh one in
    /// the same slot (scrollback lost; recovers stuck/IME-swallowed surfaces).
    Restart {
        /// Agent name to restart
        agent: String,
        /// Hard restart: close + respawn the pane (panelId changes; scrollback lost).
        #[arg(long, default_value_t = false)]
        hard: bool,
    },
    /// Safely recycle an idle/stopped agent pane to drop accumulated context.
    ///
    /// This is a guarded semantic wrapper around `restart <agent> --hard`.
    /// It rejects active non-terminal tasks by default so task state must be
    /// checkpointed into the board/results before the transcript is discarded.
    Recycle {
        /// Agent name to recycle
        agent: String,
        /// Bypass the active-task guard after manually checkpointing state.
        #[arg(long, default_value_t = false)]
        force: bool,
    },
    /// Wait for agent signals (report, msg, blocked, review_ready, idle, any).
    /// any requires a tracked task and ends once every tracked task has
    /// settled (completed, review_ready, blocked, failed, cancelled). Only
    /// without --tasks/--task does a message from every agent end it too;
    /// use msg for uncorrelated messages.
    Wait {
        #[arg(long, default_value_t = 120)]
        timeout: u32,
        #[arg(long, default_value_t = 3)]
        interval: u32,
        #[arg(long, default_value = "report")]
        mode: String,
        #[arg(long)]
        task: Option<String>,
        /// Comma-separated list of task IDs to wait for (overrides agent-based
        /// tracking). Cannot be combined with --task.
        #[arg(long)]
        tasks: Option<String>,
        /// Comma-separated list of agent names to wait for (default: all agents)
        #[arg(long)]
        agents: Option<String>,
    },
    /// Delegate a task to all agents (broadcast with task tracking)
    FanOut {
        text: String,
        #[arg(long)]
        title: Option<String>,
        #[arg(long)]
        priority: Option<u32>,
        /// Accepted for old callers and ignored: a task always carries its reporting
        /// rule, because without one the worker's answer could never close it.
        #[arg(long, hide = true)]
        no_report: bool,
        /// Comma-separated list of agents to target (default: all)
        #[arg(long)]
        agents: Option<String>,
        /// Prior context (e.g. previous attempts, errors) to inject into agent instruction
        #[arg(long)]
        context: Option<String>,
        /// Auto-fix budget: max number of fix attempts before auto-blocking
        #[arg(long)]
        auto_fix_budget: Option<u8>,
        /// gk worktree policy for each delegated task.
        #[arg(long, value_enum, default_value_t = WorktreePolicyArg::Auto)]
        worktree: WorktreePolicyArg,
        /// Base ref for `git-kit wt acquire --from <ref>` when worktrees are acquired.
        #[arg(long = "from")]
        from_ref: Option<String>,
    },
    /// Get concise agent status (status + task + messages + terminal)
    Brief {
        agent: String,
        #[arg(long, default_value_t = 30)]
        lines: u32,
    },
    /// Answer once a mesh request this session received from another host.
    /// The request's header names the command; the answer goes only to the
    /// session that sent the request.
    MeshReply {
        /// The request id from the message header.
        request_id: String,
        /// The answer text.
        #[arg(
            required_unless_present = "message_file",
            conflicts_with = "message_file"
        )]
        text: Vec<String>,
        /// Read the answer from a UTF-8 file (`-` for stdin).
        #[arg(long, value_name = "PATH")]
        message_file: Option<PathBuf>,
    },
    /// Reply to leader with auto-report
    Reply {
        text: Vec<String>,
        #[arg(long)]
        from: Option<String>,
        /// Post a one-shot reply correlated to `send --expect-reply`.
        #[arg(long = "reply-to")]
        reply_to: Option<String>,
        /// Explicit task id to close (skips auto-selection when multiple active tasks exist)
        #[arg(long = "task-id")]
        task_id: Option<String>,
        /// Durable agent instance selector. Required for an implicit reply from a duplicated role.
        #[arg(long = "agent-instance-id")]
        agent_instance_id: Option<String>,
    },
    /// Stream daemon events (default), or control autonomous drift-watch via the
    /// `on`/`off`/`status` subcommands (watcher Phase 2, daemon `watch.*` RPC).
    Watch {
        /// Drift-watch control subcommand. Omit to stream daemon events instead.
        #[command(subcommand)]
        action: Option<WatchAction>,
        /// (stream) Comma-separated event kinds (default: task_done,reply,heartbeat_stale)
        #[arg(long, value_name = "KINDS")]
        on_event: Option<String>,
        /// (stream) Stop after N seconds (default: 0 = run until Ctrl+C)
        #[arg(long, default_value_t = 0)]
        timeout: u32,
        /// (stream) Filter to events belonging to a specific leader session
        #[arg(long, value_name = "SESSION_ID")]
        leader_session: Option<String>,
    },
    /// Bridge reply events with XMB_TASK headers into xm-build tasks.json updates
    /// (deprecated: superseded by xk-bridge, kept as a compatibility alias)
    XmbBridge {
        /// Stop after N seconds (default: 0 = run until Ctrl+C)
        #[arg(long, default_value_t = 0)]
        timeout: u32,
        /// Filter to events belonging to a specific leader session
        #[arg(long, value_name = "SESSION_ID")]
        leader_session: Option<String>,
    },
    /// Bridge reply/task_status events into x-kit .xm state: XK_TASK/XK_CORR
    /// headers (legacy XMB_TASK accepted) update x-build tasks.json, append
    /// agent_step entries to the active .xm trace, and record task_complete
    /// metrics. Contract: x-kit docs/term-mesh-integration.md.
    XkBridge {
        /// Stop after N seconds (default: 0 = run until Ctrl+C)
        #[arg(long, default_value_t = 0)]
        timeout: u32,
        /// Filter to events belonging to a specific leader session
        #[arg(long, value_name = "SESSION_ID")]
        leader_session: Option<String>,
    },
    /// Claim the next available pending task (work-stealing)
    Claim,
    /// Suggest the best agent for a task description based on capability mapping
    Suggest {
        /// Task description to match against agent capabilities
        task: Vec<String>,
    },
    /// Warm up agents (send pong task, wait for response, print latency)
    Warmup {
        /// Specific agent to warm up (default: all agents)
        agent: Option<String>,
        /// Timeout in seconds (default: 30)
        #[arg(long, default_value_t = 30)]
        timeout: u32,
    },
    /// Run a research task across idle agents
    Research {
        /// Topic to research
        topic: String,
        /// Number of agents to assign (0 = all idle)
        #[arg(long, default_value_t = 0)]
        agents: u32,
        /// Number of research rounds
        #[arg(long, default_value_t = 5)]
        budget: u32,
        /// Timeout in seconds
        #[arg(long, default_value_t = 600)]
        timeout: u64,
        /// Research depth (shallow|deep|exhaustive)
        #[arg(long, default_value = "deep")]
        depth: String,
        /// Allow web search
        #[arg(long)]
        web: bool,
        /// Focus hint for the research
        #[arg(long)]
        focus: Option<String>,
        /// Skip post-research discussion phase
        #[arg(long)]
        no_discuss: bool,
    },

    /// Solve a problem collaboratively via board stigmergy
    Solve {
        /// Problem description
        problem: String,
        /// Number of agents to assign (0 = all idle)
        #[arg(long, default_value_t = 0)]
        agents: u32,
        /// Number of solve rounds per agent
        #[arg(long, default_value_t = 5)]
        budget: u32,
        /// Timeout in seconds
        #[arg(long, default_value_t = 600)]
        timeout: u64,
        /// Verification command to check solution
        #[arg(long)]
        verify: Option<String>,
        /// Target file/directory to focus on
        #[arg(long)]
        target: Option<String>,
        /// Skip post-solve discussion phase
        #[arg(long)]
        no_discuss: bool,
    },

    /// Reach consensus on a question via board deliberation
    Consensus {
        /// Question to deliberate
        question: String,
        /// Number of agents to assign (0 = all idle)
        #[arg(long, default_value_t = 0)]
        agents: u32,
        /// Number of deliberation rounds per agent
        #[arg(long, default_value_t = 4)]
        budget: u32,
        /// Timeout in seconds
        #[arg(long, default_value_t = 600)]
        timeout: u64,
        /// Comma-separated perspectives for agents
        #[arg(long)]
        perspectives: Option<String>,
        /// Skip post-consensus discussion phase
        #[arg(long)]
        no_discuss: bool,
    },

    /// Execute emergent work via swarm task board
    Swarm {
        /// Goal to achieve
        goal: String,
        /// Number of agents to assign (0 = all idle)
        #[arg(long, default_value_t = 0)]
        agents: u32,
        /// Number of rounds per agent
        #[arg(long, default_value_t = 10)]
        budget: u32,
        /// Timeout in seconds
        #[arg(long, default_value_t = 900)]
        timeout: u64,
        /// Comma-separated seed tasks
        #[arg(long)]
        seed: Option<String>,
        /// Skip post-swarm discussion phase
        #[arg(long)]
        no_discuss: bool,
    },

    // ── Legacy hyphenated aliases (hidden) ───────────────────────────
    /// Alias: task-get → task get
    #[command(name = "task-get", hide = true)]
    TaskGet { id: String },
    /// Alias: task-start → task start
    #[command(name = "task-start", hide = true)]
    TaskStart { task_id: String },
    /// Alias: task-done → task done
    #[command(name = "task-done", hide = true)]
    TaskDone {
        task_id: String,
        result: Option<String>,
    },
    /// Alias: task-block → task block
    #[command(name = "task-block", hide = true)]
    TaskBlock {
        task_id: String,
        reason: Option<String>,
    },
    /// Alias: task-list → task list
    #[command(name = "task-list", hide = true)]
    TaskList,
    /// Alias: tasks → task list
    #[command(name = "tasks", hide = true)]
    Tasks,
    /// Alias: task-create → task create
    #[command(name = "task-create", hide = true)]
    TaskCreate2 {
        title: String,
        #[arg(long)]
        assign: Option<String>,
        #[arg(long)]
        desc: Option<String>,
        #[arg(long)]
        priority: Option<u32>,
        #[arg(long, num_args = 1..)]
        accept: Vec<String>,
        /// Task IDs this task depends on; claimable only once all are completed.
        /// Accepts comma- or space-separated ids: --depends-on a,b  or  --deps a b
        #[arg(long, visible_alias = "depends-on", value_delimiter = ',', num_args = 1..)]
        deps: Vec<String>,
        #[arg(long, value_enum, default_value_t = WorktreePolicyArg::Auto)]
        worktree: WorktreePolicyArg,
        #[arg(long = "from")]
        from_ref: Option<String>,
    },
    /// Alias: task-update → task update
    #[command(name = "task-update", hide = true)]
    TaskUpdate2 {
        id: String,
        status: String,
        result: Option<String>,
    },
    /// Alias: task-review → task review
    #[command(name = "task-review", hide = true)]
    TaskReview2 { id: String, summary: Option<String> },
    /// Alias: task-reassign → task reassign
    #[command(name = "task-reassign", hide = true)]
    TaskReassign2 { id: String, agent: String },
    /// Alias: task-unblock → task unblock
    #[command(name = "task-unblock", hide = true)]
    TaskUnblock2 {
        id: String,
        #[arg(long)]
        correction: Option<String>,
    },
    /// Alias: task-clear → task clear
    #[command(name = "task-clear", hide = true)]
    TaskClear2,

    /// Diagnose environment: sockets, daemons, teams, version mismatches
    Doctor {
        /// Show extra detail (process paths, full socket list)
        #[arg(long)]
        verbose: bool,
        /// Output as JSON instead of human-readable text
        #[arg(long)]
        json: bool,
    },

    /// Peer-federation operations (attach to a remote term-mesh host).
    Peer(PeerCommands),

    /// Daemon-local diagnostics/configuration (talks directly to the
    /// term-meshd socket — no team/app socket required).
    #[command(visible_alias = "d")]
    Daemon(DaemonCommands),

    /// Copy a file into a pane's current directory, on this Mac or a peer.
    /// Never overwrites: a taken name becomes name-1.ext. Prints where the
    /// file landed.
    File(FileCommands),

    /// Mobile remote control: expose this pane to the tailnet mobile page
    /// (`/rc` skill, docs/mobile-remote-control.md). Talks directly to the
    /// term-meshd socket like `daemon`.
    Remote(RemoteCommands),

    /// Distributed workspace coordinator control-plane operations.
    ///
    /// Talks directly to TERMMESH_COORDINATOR_UNIX_PATH or the default
    /// tm-coordinator.sock, never through the app/team socket.
    Orchestrator(orchestrator::OrchestratorCommands),
}

#[derive(clap::Args)]
struct PeerCommands {
    #[command(subcommand)]
    command: PeerCommand,
}

#[derive(clap::Args)]
struct DaemonCommands {
    /// Diagnose, then pick a repair from the findings instead of typing one.
    /// Takes no subcommand: bare `daemon` still prints help.
    #[arg(short = 'i', long)]
    interactive: bool,
    #[command(subcommand)]
    command: Option<DaemonCommand>,
}

#[derive(Subcommand)]
enum DaemonCommand {
    /// Get or set the peer PTY-surface replay buffer capacity — bytes of
    /// recent PTY output replayed to a newly attached relay
    /// (`peer.replay_capacity` RPC). Omit `--set` to just print the current
    /// value.
    #[command(visible_alias = "replay")]
    ReplayCapacity {
        /// New capacity as a positional value — the short form of `--set`.
        #[arg(value_name = "CAPACITY", conflicts_with = "set")]
        capacity: Option<String>,
        /// New capacity: plain byte count, or with a k/kb (KiB) or m/mb
        /// (MiB) suffix, e.g. `262144`, `256kb`, `2mb`. Omit to only read
        /// the current value.
        #[arg(long)]
        set: Option<String>,
    },
    /// Replace the running daemon with another term-meshd binary in place,
    /// keeping its shells, their history and their screens (`daemon.replace`
    /// RPC). The daemon refuses, and stays as it is, when the binary cannot
    /// read its state or when it runs something a replacement would lose.
    /// A socket in TERMMESH_DAEMON_SOCKET is the only daemon it tries.
    Replace {
        /// Absolute path of the term-meshd binary to become.
        #[arg(value_name = "BINARY")]
        binary: PathBuf,
    },
    /// Show what each peer PTY surface holds in memory: the screen model
    /// (and how much of it is compressed) and the replay buffer
    /// (`peer.surface_memory` RPC).
    #[command(visible_alias = "mem")]
    SurfaceMemory {
        /// Print the raw RPC result.
        #[arg(long)]
        json: bool,
    },
    /// Inspect or prune this host's durable Project manifests
    /// (`peer-project-presentations.json`). Records another installation
    /// owns cannot be deleted over the peer protocol; this is the
    /// host-side path for them.
    #[command(visible_alias = "pp")]
    ProjectPresentations(ProjectPresentationsCommands),
    /// Clear durable peer state so names a dead leader still holds stop
    /// blocking new Projects. Unlike `project-presentations prune` this does
    /// not require the record to be unresumable — a project folder does not
    /// vanish when its leader dies, so an ordinary prune skips it forever.
    ///
    /// Reports only unless --apply. Each file is backed up next to itself
    /// first. With the daemon up, live surfaces and the default workspace are
    /// refused and reported; with the daemon down there is nothing to ask
    /// about liveness, so the whole file goes.
    Reset {
        /// Scope as a positional value — the short form of `--scope`.
        #[arg(value_name = "SCOPE", conflicts_with = "scope",
              value_parser = ["projects", "workspaces", "all"])]
        scope_arg: Option<String>,
        /// projects = Project manifests, workspaces = named workspaces
        /// (removing one kills that workspace's shells), all = both.
        /// Defaults to `all`.
        #[arg(long, value_parser = ["projects", "workspaces", "all"])]
        scope: Option<String>,
        /// Perform the reset instead of previewing it.
        #[arg(long)]
        apply: bool,
    },
    /// Check this host for the state that makes a Project look healthy while
    /// being broken, and report a safe next step when one is available.
    ///
    /// Read-only: it changes nothing, so it is always safe to run first.
    ///
    /// Checks the daemon answers for (`peer.doctor`): manifests naming a
    /// surface nothing holds, and manifests naming a surface older than
    /// themselves. It also reports more than one trusted term-meshd process.
    Doctor {
        /// Print the raw report instead of the human summary.
        #[arg(long)]
        json: bool,
        /// Offer each finding's repair as a numbered choice. Same picker as
        /// `daemon -i`. Needs a terminal on stdin.
        #[arg(short = 'i', long, conflicts_with = "json")]
        interactive: bool,
    },
}

#[derive(clap::Args)]
struct ProjectPresentationsCommands {
    #[command(subcommand)]
    command: ProjectPresentationsCommand,
}

#[derive(Subcommand)]
enum ProjectPresentationsCommand {
    /// List every manifest with its referenced/live surface counts, owner
    /// and whether the recorded directory still exists.
    #[command(visible_alias = "ls")]
    List,
    /// Remove manifests nothing can resume. Without --project-id only
    /// records whose directory is gone and whose surfaces are all dead are
    /// candidates. --force also selects live records and existing directories. Reports
    /// only unless --apply is given; an applied prune writes a timestamped
    /// .bak copy next to the file first. A workspace is removed with them
    /// only when no other Project is in it and nobody used anything in it.
    Prune {
        /// Project IDs as positional values — the short form of
        /// `--project-id`. Combined with any `--project-id` given.
        #[arg(value_name = "PROJECT_ID")]
        project_id_args: Vec<String>,
        /// Restrict to these Project IDs (repeatable). Explicitly named
        /// records are removed even if their directory still exists.
        #[arg(long = "project-id")]
        project_ids: Vec<String>,
        /// Perform the removal instead of previewing it.
        #[arg(long)]
        apply: bool,
        /// Stop the selected projects, including live leaders and agents.
        /// Without Project IDs, select every manifest. Requires --apply to
        /// change anything. Keep project folders and surfaces shared by other projects.
        #[arg(long)]
        force: bool,
    },
}

#[derive(clap::Args)]
struct FileCommands {
    #[command(subcommand)]
    command: FileCommand,
}

#[derive(Subcommand)]
enum FileCommand {
    /// Send a file from this Mac into a pane
    Send {
        /// File on this Mac; a relative path starts from this directory
        path: String,
        /// Target pane: surface ref (surface:3) or id
        #[arg(long)]
        to: String,
        /// Print the app's JSON result
        #[arg(long)]
        json: bool,
    },
    /// Copy a file out of a pane, into this pane or another one
    Get {
        /// File on the source pane's host; a relative path starts from that
        /// pane's current directory
        path: String,
        /// Source pane: surface ref (surface:3) or id
        #[arg(long)]
        from: String,
        /// Target pane. Defaults to this pane ($TERMMESH_SURFACE_ID)
        #[arg(long)]
        to: Option<String>,
        /// Print the app's JSON result
        #[arg(long)]
        json: bool,
    },
}

#[derive(clap::Args)]
struct RemoteCommands {
    #[command(subcommand)]
    command: RemoteCommand,
}

#[derive(Subcommand)]
enum RemoteCommand {
    /// Expose this pane to the mobile page (`remote.on`). Running it again
    /// replaces the entry and restarts the TTL.
    On {
        /// Keys the page may send: `safe` (Enter/Esc/Tab/arrows/y/n/1-9/C-c)
        /// or `none`.
        #[arg(long, default_value = "safe", value_parser = ["safe", "none"])]
        keys: String,
        /// Lifetime such as `12h`, `30m`, `2d`, or plain seconds. Default 24h;
        /// the daemon clamps to 60s..7d.
        #[arg(long)]
        ttl: Option<String>,
        /// Surface id. Defaults to this pane's $TERMMESH_SURFACE_ID.
        #[arg(long)]
        surface: Option<String>,
        /// Register as the team leader: text from the page goes through the
        /// durable leader request board instead of being typed. Auto-detected
        /// for leader panes the app launched; adopted leaders pass it with
        /// `--team`.
        #[arg(long)]
        leader: bool,
        /// Expose a team agent's pane as a chat: the page shows its
        /// structured transcript and sends turns. NAME defaults to this
        /// pane's own $TERMMESH_AGENT_NAME, which is also what a bare
        /// `remote on` does inside a team agent pane; naming another agent
        /// needs the leader pane (or `--team`).
        #[arg(
            long,
            value_name = "AGENT",
            num_args = 0..=1,
            default_missing_value = "",
            conflicts_with = "leader"
        )]
        agent: Option<String>,
        /// Terminal mirror instead of chat: the page shows the screen and
        /// types into it. Alone it exposes this pane's surface; with
        /// `--agent NAME` it mirrors that agent's terminal pane.
        #[arg(long)]
        terminal: bool,
        /// App control socket that owns the surface. Defaults to this pane's
        /// $TERMMESH_SOCKET_PATH.
        #[arg(long)]
        app_socket: Option<String>,
        /// Agent CLI label for the page (claude, codex, ...). Auto-detected
        /// from the environment when omitted.
        #[arg(long)]
        cli: Option<String>,
        /// Title for the page. Defaults to the working directory name.
        #[arg(long)]
        title: Option<String>,
        /// Print the raw RPC result.
        #[arg(long)]
        json: bool,
    },
    /// Stop exposing this pane (`remote.off`).
    Off {
        /// Surface id. Defaults to this pane's $TERMMESH_SURFACE_ID.
        #[arg(long)]
        surface: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// Show this pane's exposure, or every exposed surface with `--all`.
    Status {
        /// Surface id. Defaults to this pane's $TERMMESH_SURFACE_ID.
        #[arg(long)]
        surface: Option<String>,
        /// List every exposed surface on this daemon.
        #[arg(long)]
        all: bool,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Subcommand)]
enum PeerCommand {
    /// Check that a remote term-meshd peer socket is reachable and authenticates.
    Status {
        /// Explicit SSH target, for example root@jw-server.
        #[arg(long)]
        host: String,
        /// Explicit remote peer socket; omit to auto-detect it.
        #[arg(long)]
        remote_socket: Option<String>,
    },
    /// Create or reuse one deterministic remote PTY surface.
    Ensure {
        /// Explicit SSH target, for example root@jw-server.
        #[arg(long)]
        host: String,
        /// Explicit remote peer socket; omit to auto-detect it.
        #[arg(long)]
        remote_socket: Option<String>,
        /// Caller-owned logical surface key.
        #[arg(long)]
        key: String,
        /// Absolute working directory on the remote host.
        #[arg(long)]
        cwd: PathBuf,
        /// Absolute executable path on the remote host.
        #[arg(long)]
        executable: PathBuf,
        /// One executable argument; repeat for multiple arguments.
        #[arg(long = "arg", visible_alias = "args", allow_hyphen_values = true)]
        args: Vec<String>,
        /// Lifecycle policy: never or on-daemon-restart.
        #[arg(long, value_enum)]
        policy: PeerRestartPolicyArg,
    },
    /// Terminate one exact ensured remote surface.
    Terminate {
        /// Explicit SSH target, for example root@jw-server.
        #[arg(long)]
        host: String,
        /// Exact full surface ID returned by `peer ensure`.
        #[arg(long)]
        surface_id: String,
        /// Explicit remote peer socket; omit to auto-detect it.
        #[arg(long)]
        remote_socket: Option<String>,
    },
    /// List the surfaces a peer-federation host exposes.
    ///
    /// Prints one surface per line: `<title>  <cols>x<rows>  <status>  <id>`
    /// where status is "live" or "dead". Exits after printing.
    List {
        /// Local peer-federation Unix socket (direct mode).
        #[arg(conflicts_with = "host")]
        socket: Option<PathBuf>,
        /// Explicit SSH target. Opens a temporary forwarded socket.
        #[arg(long, conflicts_with = "socket", required_unless_present = "socket")]
        host: Option<String>,
    },
    /// Attach to a surface exposed by a peer-federation host.
    ///
    /// Without `--name` or `--surface-id`, attaches to the first surface listed by the host.
    /// Stream PtyData from the host to stdout; relay stdin as Input.
    /// Ctrl-] detaches in interactive mode; stdin EOF detaches otherwise.
    Attach {
        /// Local peer-federation Unix socket (legacy direct mode).
        #[arg(conflicts_with = "host")]
        socket: Option<PathBuf>,
        /// Explicit SSH target. Opens a temporary forwarded socket.
        #[arg(long, conflicts_with = "socket", required_unless_present = "socket")]
        host: Option<String>,
        /// Title of the surface to attach to; defaults to the first listed.
        #[arg(long, conflicts_with = "surface_id")]
        name: Option<String>,
        /// Full surface ID returned by `peer ensure`; skips picker selection.
        #[arg(long, conflicts_with = "name")]
        surface_id: Option<String>,
        /// Strip ANSI/OSC escape sequences from the streamed output.
        #[arg(long)]
        plain: bool,
    },
    /// Send one or more keys to a surface, then detach.
    ///
    /// Keys are names (`Enter`, `Up`, `Down`, `Tab`, `Esc`, `C-c`, …) or
    /// literal tokens (`2`, `y`). Multiple keys are sent in order:
    /// `peer send-key --name shell Down Down Enter`.
    SendKey {
        /// Local peer-federation Unix socket (direct mode).
        #[arg(long, conflicts_with = "host")]
        socket: Option<PathBuf>,
        /// Explicit SSH target. Opens a temporary forwarded socket.
        #[arg(long, conflicts_with = "socket", required_unless_present = "socket")]
        host: Option<String>,
        /// Title of the surface; defaults to the first listed.
        #[arg(long, conflicts_with = "surface_id")]
        name: Option<String>,
        /// Full surface ID; skips picker selection.
        #[arg(long, conflicts_with = "name")]
        surface_id: Option<String>,
        /// Keys to send, in order.
        #[arg(required = true)]
        keys: Vec<String>,
    },
    /// Print a surface's current screen once, escapes stripped, then exit.
    ///
    /// Read-only: never sends input, so it won't disturb the surface. Useful
    /// for a bridge to sample "what's on screen right now" without scraping.
    Snapshot {
        /// Local peer-federation Unix socket (direct mode).
        #[arg(long, conflicts_with = "host")]
        socket: Option<PathBuf>,
        /// Explicit SSH target. Opens a temporary forwarded socket.
        #[arg(long, conflicts_with = "socket", required_unless_present = "socket")]
        host: Option<String>,
        /// Title of the surface; defaults to the first listed.
        #[arg(long, conflicts_with = "surface_id")]
        name: Option<String>,
        /// Full surface ID; skips picker selection.
        #[arg(long, conflicts_with = "name")]
        surface_id: Option<String>,
    },
    /// Benchmark peer-relay latency/throughput (P8 measurement harness).
    ///
    /// Point it at a forwarded `ssh -L` socket vs the host's real socket to
    /// isolate the SSH tunnel's contribution. Not interactive — prints
    /// metrics and exits. See docs/peer-p8-measurement.md.
    Bench {
        /// Path to the host's peer-federation unix socket.
        socket: PathBuf,
        /// Which measurements: rtt | wire | throughput | all.
        #[arg(long, default_value = "all")]
        mode: String,
        /// Samples per latency mode (after 3 warmup samples).
        #[arg(long, default_value_t = 30)]
        iterations: usize,
        /// Surface to attach to for rtt/throughput; defaults to the first.
        #[arg(long)]
        name: Option<String>,
        /// Emit a single JSON line instead of a human table.
        #[arg(long)]
        json: bool,
    },
}

#[derive(Clone, Copy, Debug, ValueEnum)]
enum PeerRestartPolicyArg {
    Never,
    OnDaemonRestart,
}

#[derive(clap::Args)]
struct ProjectCommands {
    #[command(subcommand)]
    command: ProjectCommand,
}

#[derive(Subcommand)]
enum ProjectCommand {
    Add {
        path: PathBuf,
        /// Explicit project id (64 hex) — register under a chosen id so a second
        /// machine can share it for cross-machine sync. Omitted → random.
        #[arg(long)]
        id: Option<String>,
    },
    List,
    Status {
        project: String,
    },
    Pause {
        project: String,
    },
    Resume {
        project: String,
    },
    Scan {
        project: String,
        #[arg(long)]
        request_id: Option<String>,
    },
}

#[derive(clap::Args)]
struct PairingCommands {
    #[command(subcommand)]
    command: PairingCommand,
}

#[derive(Subcommand)]
enum PairingCommand {
    List {
        project: String,
    },
    Approve {
        project: String,
        request: String,
    },
    Revoke {
        project: String,
        device: String,
    },
    #[command(name = "recovery-export")]
    RecoveryExport {
        project: String,
    },
    #[command(name = "recovery-import")]
    RecoveryImport {
        project: String,
    },
}

#[derive(clap::Args)]
struct SyncCommands {
    #[command(subcommand)]
    command: SyncCommand,
}

#[derive(Subcommand)]
enum SyncCommand {
    Start {
        project: String,
        #[arg(long)]
        peer: Option<String>,
        #[arg(long)]
        request_id: Option<String>,
    },
    Status {
        project: String,
        operation: String,
    },
    Cancel {
        project: String,
        operation: String,
    },
    /// Dev/test bootstrap — identity phase: ensure this daemon's TLS identity for
    /// a project and print its certificate hash (feeds the roster).
    BootstrapIdentity {
        #[arg(long)]
        project: String,
        #[arg(long)]
        device: String,
    },
    /// Dev/test bootstrap — apply phase: provision this daemon from a JSON
    /// descriptor (`{project_id, recovery, dek_key_id, dek_key, device_id, epoch,
    /// roster[], peers[]}`). Pass a file path, or `-` to read stdin.
    BootstrapTrust {
        #[arg(long)]
        descriptor: String,
    },
    /// Dev/test — responder: bind a listener for a provisioned project and serve
    /// incoming syncs. Prints the bound address for the initiator's address book.
    Serve {
        #[arg(long)]
        project: String,
        #[arg(long)]
        bind: String,
    },
}

#[derive(clap::Args)]
struct ConflictCommands {
    #[command(subcommand)]
    command: ConflictCommand,
}

#[derive(Subcommand)]
enum ConflictCommand {
    List {
        project: String,
    },
    Get {
        project: String,
        conflict: String,
    },
    Resolve {
        project: String,
        conflict: String,
        choice: String,
    },
}

#[derive(clap::Args)]
struct GcCommands {
    #[command(subcommand)]
    command: GcCommand,
}

#[derive(Subcommand)]
enum GcCommand {
    /// Summarize what term-mesh is holding on disk, by category
    Status {
        /// Optional project id — selects the legacy project-scoped response
        project: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// List every reclaim candidate with the reasons and the blockers
    Plan {
        /// Limit to a category (repeatable): daemon_worktrees, gitkit_worktrees,
        /// project_checkouts, team_results, team_boards, headless_archives,
        /// worktree_meta, logs, build_caches. peer_surfaces (idle shells of
        /// this machine's daemon) is scanned only when named here.
        #[arg(long = "category", value_name = "ID")]
        categories: Vec<String>,
        /// Extra directory to search for agent project checkouts (repeatable)
        #[arg(long = "root", value_name = "PATH")]
        roots: Vec<String>,
        /// Also size the build caches, including the Cargo targets of primary
        /// repositories — walks Xcode derived data, so it is slow
        #[arg(long)]
        deep: bool,
        /// peer_surfaces: days a shell must be idle with nobody attached
        /// (default 7)
        #[arg(long, value_name = "DAYS")]
        idle_days: Option<u64>,
        #[arg(long)]
        json: bool,
    },
    /// Reclaim what the plan marks safe. Reports only unless --apply is given.
    Sweep {
        /// Actually delete. Without this the command only shows what it would do.
        #[arg(long)]
        apply: bool,
        /// Also reclaim worktrees git cannot open at all. Every other blocker
        /// (uncommitted changes, unmerged commits, an active session) still holds.
        #[arg(long)]
        force: bool,
        #[arg(long = "category", value_name = "ID")]
        categories: Vec<String>,
        #[arg(long = "root", value_name = "PATH")]
        roots: Vec<String>,
        /// Include regenerable build caches (worktree and primary repository
        /// Cargo targets) in the sweep plan
        #[arg(long)]
        deep: bool,
        /// peer_surfaces: days a shell must be idle with nobody attached
        /// (default 7). Ending a shell needs --category peer_surfaces.
        #[arg(long, value_name = "DAYS")]
        idle_days: Option<u64>,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Subcommand)]
enum TaskCommands {
    /// Create a task (use --template <name> to load from a template)
    Create {
        /// Task title (optional when --template is used)
        title: Option<String>,
        #[arg(long)]
        assign: Option<String>,
        #[arg(long)]
        desc: Option<String>,
        #[arg(long)]
        priority: Option<u32>,
        #[arg(long, num_args = 1..)]
        accept: Vec<String>,
        /// Task IDs this task depends on; claimable only once all are completed.
        /// Accepts comma- or space-separated ids: --depends-on a,b  or  --deps a b
        #[arg(long, visible_alias = "depends-on", value_delimiter = ',', num_args = 1..)]
        deps: Vec<String>,
        /// Load task from a template (builtin: analysis, review, implement)
        #[arg(long)]
        template: Option<String>,
        /// Template variable substitution: --var key=value (repeatable)
        #[arg(long, value_parser = parse_template_var)]
        var: Vec<(String, String)>,
        /// Store a worktree policy on the task for later delegate/claim handling.
        #[arg(long, value_enum, default_value_t = WorktreePolicyArg::Auto)]
        worktree: WorktreePolicyArg,
        /// Base ref hint for future worktree acquisition.
        #[arg(long = "from")]
        from_ref: Option<String>,
    },
    /// Mark task as in_progress
    Start { task_id: String },
    /// Mark task as done with optional result
    Done {
        task_id: String,
        result: Option<String>,
    },
    /// Mark task as blocked with reason
    Block {
        task_id: String,
        reason: Option<String>,
    },
    /// Submit task for review
    Review { id: String, summary: Option<String> },
    /// Get task details
    Get { id: String },
    /// List all tasks (pretty table by default on tty; pass --json for raw RPC output)
    List {
        /// Force raw JSON output (otherwise pretty table when stdout is a tty)
        #[arg(long)]
        json: bool,
        /// Filter by assignee
        #[arg(long)]
        assignee: Option<String>,
        /// Filter by status (e.g. in_progress, assigned, completed)
        #[arg(long)]
        status: Option<String>,
        /// Show only active tasks (assigned + in_progress, excluding stale)
        #[arg(long)]
        active: bool,
    },
    /// Compute coordination timings from durable board timestamps
    Metrics {
        /// Durable leader request id (defaults to the latest request)
        #[arg(long)]
        request_id: Option<String>,
    },
    /// Show this agent's current active task (one-line summary)
    Current {
        /// Force raw JSON output
        #[arg(long)]
        json: bool,
    },
    /// Update task status
    Update {
        id: String,
        status: String,
        result: Option<String>,
    },
    /// Reassign task to another agent
    Reassign { id: String, agent: String },
    /// Unblock a task
    Unblock {
        id: String,
        #[arg(long)]
        correction: Option<String>,
    },
    /// Split a task into subtasks
    Split {
        id: String,
        title: String,
        #[arg(long)]
        assign: Option<String>,
    },
    /// Record a fix attempt (increments fix counter, auto-blocks when budget exhausted)
    #[command(name = "fix-attempt")]
    FixAttempt { task_id: String },
    /// Clear all tasks
    Clear,
    /// Finish the gk worktree attached to a task.
    #[command(name = "finish-worktree")]
    FinishWorktree {
        task_id: String,
        #[arg(long, default_value = "parent")]
        to: String,
        #[arg(long)]
        cleanup: bool,
        #[arg(long)]
        push: bool,
    },
}

#[derive(Subcommand)]
enum MsgCommands {
    /// Send a message (to leader by default, --to for specific agent)
    Send {
        content: String,
        #[arg(long)]
        to: Option<String>,
    },
    /// List messages
    List {
        #[arg(long, name = "from")]
        from_agent: Option<String>,
        #[arg(long)]
        to: Option<String>,
        #[arg(long)]
        limit: Option<u32>,
    },
    /// Clear message queue
    Clear,
}

#[derive(Subcommand)]
enum LeaderCommands {
    /// Durable request queue
    #[command(subcommand)]
    Request(LeaderRequestCommands),
    /// Per-turn measurement records
    #[command(subcommand)]
    Turn(LeaderTurnCommands),
}

#[derive(Subcommand)]
enum LeaderTurnCommands {
    /// Record the route this turn took. Measurement only: appends one line to
    /// `~/.term-mesh/logs/turns.log`, so it works with no daemon running and
    /// costs a leader nothing on a plain direct-answer turn. The one socket
    /// read, a bounded `team.status` for an omitted `--checkout-mode`, is
    /// best-effort and never stops the line from being written.
    ///
    /// The count of these lines is only half the measurement. The harness hooks
    /// write `turn_start`/`turn_end` independently; the gap
    /// `count(turn_start) - count(turn_route)` is the number of turns where the
    /// leader never reported a route, which is the number this exists to expose.
    Route {
        /// Identifies the turn. Omit it and the id is read from the harness
        /// hook's per-surface state stack (`.turn-current-<surface>`), which is
        /// what makes the two independent record streams joinable: a value the
        /// leader invents would never match the `turn_start` the hook wrote.
        #[arg(long = "turn-id")]
        turn_id: Option<String>,
        /// The leader's own classification: `direct`, `probe`, or `parallel`.
        /// Stored verbatim — an unrecognized value is recorded, never rejected
        /// and never normalized, because rejecting one would drop exactly the
        /// anomalies worth seeing.
        #[arg(long)]
        route: String,
        /// How the request was classified before the route was chosen.
        #[arg(long = "task-shape")]
        task_shape: Option<String>,
        /// Authoritative worker-capacity snapshot for this turn. Omit it and
        /// the roster count is read from the participation control file when
        /// the app recorded one; unknown capacity always fails closed.
        #[arg(long = "available-workers")]
        available_workers: Option<u32>,
        /// A risk condition that applied to this turn. Repeatable; every
        /// occurrence collects into one `risk_reasons` array.
        #[arg(long = "risk-reason")]
        risk_reason: Vec<String>,
        /// Groups this turn with the dispatch wave it produced. Same value as
        /// the `--wave-id` passed to `delegate`.
        #[arg(long = "wave-id")]
        wave_id: Option<String>,
        /// Checkout mode used by the candidate worker worktrees. Omit it and
        /// the team's own `checkout_mode` is recorded when the app reports one.
        #[arg(long = "checkout-mode")]
        checkout_mode: Option<String>,
        /// Number of dependency-ready mutating slices.
        #[arg(long = "ready-mutating-slices")]
        ready_mutating_slices: Option<u32>,
        /// Confirms that worker ownership sets are disjoint.
        #[arg(long)]
        ownership_disjoint: bool,
        /// Confirms that the leader lane is disjoint from worker lanes.
        #[arg(long)]
        leader_lane_disjoint: bool,
        /// Number of concurrent write overlaps observed for this turn.
        #[arg(long = "concurrent-write-overlap")]
        concurrent_write_overlap: Option<u32>,
        /// Confirms that integration runs serially.
        #[arg(long)]
        serial_integration: bool,
        /// Resource health result for the execution host.
        #[arg(long = "resource-health")]
        resource_health: Option<String>,
        /// Why no eligible worker task exists in a delegated turn that
        /// dispatched nothing. Only a `direct` route with a non-blank reason
        /// exempts the turn from the Stop hook's one continuation.
        #[arg(long = "no-dispatch-reason")]
        no_dispatch_reason: Option<String>,
    },
    /// Read-only report of one Project's leader turn health, built from the
    /// same `leader_participation_health` gate the execution-host safety net
    /// uses (`apply_participation_health_scope`). Touches no socket and no
    /// daemon: it only reads `~/.term-mesh/logs/turns.log`, so it works when
    /// the Project is a peer's execution host with nothing else running.
    Health {
        /// Project whose turns.log rows to measure.
        #[arg(long)]
        project: String,
        /// Emit the report as JSON instead of one human-readable line.
        #[arg(long)]
        json: bool,
    },
}

#[derive(Subcommand)]
enum LeaderRequestCommands {
    /// List queued and claimed requests
    List {
        #[arg(long)]
        include_completed: bool,
    },
    /// Atomically claim and print one full request
    Take { request_id: String },
    /// Mark a request completed
    Complete { request_id: String },
    /// Change the Project's configured delegation level. Active work keeps its
    /// current snapshot; the next request receives the pending value.
    Configure { level: String },
}

#[derive(Subcommand)]
enum ContextCommands {
    /// Set a context key-value pair
    Set { key: String, value: String },
    /// Get a context value by key
    Get { key: String },
    /// List all context entries
    List,
}

#[derive(Subcommand)]
enum PresetCommands {
    /// List all available presets
    List,
}

#[derive(Subcommand)]
enum TemplateCommands {
    /// List available task templates (builtin + ~/.term-mesh/templates/)
    List,
    /// Show template details
    Show { name: String },
}

#[derive(Subcommand)]
enum RunbookCommands {
    /// Show runbook install status for this repo
    Status,
    /// Create .agent-runbooks/ source files only
    Init {
        /// Print planned changes without writing files
        #[arg(long)]
        dry_run: bool,
        /// Replace existing source runbooks with the defaults, edits included
        #[arg(long)]
        force: bool,
    },
    /// Install runbooks for one tool or all supported tools
    Install {
        /// claude, codex, opencode, gemini, or all
        #[arg(long, default_value = "all")]
        tool: String,
        /// Install only one role runbook
        #[arg(long)]
        agent: Option<String>,
        /// Print planned changes without writing files
        #[arg(long)]
        dry_run: bool,
        /// Also replace existing source runbooks and non-managed projections
        #[arg(long)]
        force: bool,
    },
    /// Print compact runbook digest(s) for prompt-efficient agent init
    Digest {
        /// Show only one role digest
        #[arg(long)]
        agent: Option<String>,
    },
}

/// `tm-agent watch <on|off|status>` — daemon-side autonomous drift-watch control
/// (watcher Phase 2). Routes to the term-meshd `watch.*` RPCs.
#[derive(Subcommand)]
enum WatchAction {
    /// Enable autonomous drift-watch for a team
    On {
        /// Team id to watch
        team: String,
        /// Check interval in seconds (default: daemon default, 300s)
        #[arg(long)]
        every: Option<u64>,
        /// Watched agent name (default: all workers on the team)
        #[arg(long)]
        target: Option<String>,
        /// Watcher stance: critic | advisor | pair
        #[arg(long, default_value = "critic")]
        stance: String,
        /// Watcher CLI: claude | codex | gemini | kiro
        #[arg(long, default_value = "claude")]
        cli: String,
        /// Watcher model
        #[arg(long, default_value = "sonnet")]
        model: String,
        /// Oversight spec text, or @path to read live each cycle
        #[arg(long)]
        spec: Option<String>,
        /// Executions-per-direction ratio (default 5 → every 6th check is direction)
        #[arg(long)]
        ratio: Option<u32>,
        /// Working dir whose .xm/watch/config.json persists this (default: cwd)
        #[arg(long)]
        working_dir: Option<String>,
        /// App (Swift) socket the daemon uses to drive a GUI watcher pane (§4).
        /// Auto-resolved from TERMMESH_SOCKET / detection when omitted; pass it
        /// explicitly from an adopted leader pane that lacks TERMMESH_SOCKET.
        #[arg(long)]
        app_socket: Option<String>,
    },
    /// Disable autonomous drift-watch for a team (config persisted, disabled)
    Off {
        /// Team id to stop watching
        team: String,
    },
    /// Show watch status for one team, or all teams when omitted
    Status {
        /// Team id (optional — omit for all teams)
        team: Option<String>,
    },
    /// Force one drift check immediately, bypassing the cadence timer.
    ///
    /// Self-test surface for `/watch test`: lets the leader confirm the watch
    /// pipeline actually fires (watcher spawn → verdict → board append) without
    /// waiting a full `--every` interval. Rejected when the watch is disabled or
    /// a check is already in flight.
    Trigger {
        /// Team id to fire a check for (required by watch.trigger_now)
        team: String,
    },
    /// Diagnose (and optionally repair) a phantom watcher.
    ///
    /// A phantom watcher is listed in the team registry but has no live pane —
    /// `tm-agent status` shows it (often with `heartbeat_age_seconds: null`) yet
    /// no pane exists, so enabling watch makes every tick fail with
    /// `recycle failed: workspace_missing`. `doctor` probes liveness (team.read +
    /// status panel_id), guards a fresh-spawn race, and repairs by recreating the
    /// pane through the team's own creation path (detach+attach for `ws-*`
    /// workspace-local teams, remove+add for `create`-based teams). It repairs at
    /// most once, then fails loud — never loops.
    Doctor {
        /// Team id to check (e.g. `ws-1a2b3c4d` or a create-based team name)
        team: String,
        /// Watcher agent name (default: `watcher`)
        watcher: Option<String>,
        /// Diagnose only — never repair a confirmed phantom (dry-run)
        #[arg(long)]
        no_repair: bool,
        /// Fresh-spawn race guard: poll liveness up to N seconds at 1s intervals
        #[arg(long)]
        probe_timeout: Option<u64>,
        /// CLI to use when recreating the watcher pane (default: current watcher CLI)
        #[arg(long)]
        cli: Option<String>,
        /// Emit machine-readable JSON (always on — accepted for explicitness)
        #[arg(long)]
        json: bool,
    },
}

fn run_project_sync_command(sock: &PathBuf, command: &Commands) -> Result<Value, String> {
    let (method, params) = match command {
        Commands::Project(group) => match &group.command {
            ProjectCommand::Add { path, id } => (
                "project.add",
                json!({ "root_path": path.to_string_lossy(), "project_id": id }),
            ),
            ProjectCommand::List => ("project.list", json!({})),
            ProjectCommand::Status { project } => {
                ("project.status", json!({ "project_id": project }))
            }
            ProjectCommand::Pause { project } => {
                ("project.pause", json!({ "project_id": project }))
            }
            ProjectCommand::Resume { project } => {
                ("project.resume", json!({ "project_id": project }))
            }
            ProjectCommand::Scan {
                project,
                request_id,
            } => (
                "project.scan",
                json!({
                    "project_id": project,
                    "request_id": request_id.clone().unwrap_or_else(local_request_id),
                    "kind": "manifest_scan",
                }),
            ),
        },
        Commands::Pairing(group) => match &group.command {
            PairingCommand::List { project } => ("pairing.list", json!({ "project_id": project })),
            PairingCommand::Approve { project, request } => (
                "pairing.approve",
                json!({ "project_id": project, "request_id": request }),
            ),
            PairingCommand::Revoke { project, device } => (
                "pairing.revoke",
                json!({ "project_id": project, "device_id": device }),
            ),
            PairingCommand::RecoveryExport { project } => {
                ("pairing.recovery_export", json!({ "project_id": project }))
            }
            PairingCommand::RecoveryImport { project } => {
                ("pairing.recovery_import", json!({ "project_id": project }))
            }
        },
        Commands::Sync(group) => match &group.command {
            SyncCommand::Start {
                project,
                peer,
                request_id,
            } => (
                "sync.start",
                json!({
                    "project_id": project,
                    "peer_id": peer,
                    "request_id": request_id.clone().unwrap_or_else(local_request_id),
                    "kind": "manifest_scan",
                }),
            ),
            SyncCommand::Status { project, operation } => (
                "sync.status",
                json!({ "project_id": project, "operation_id": operation }),
            ),
            SyncCommand::Cancel { project, operation } => (
                "sync.cancel",
                json!({ "project_id": project, "operation_id": operation }),
            ),
            SyncCommand::BootstrapIdentity { project, device } => (
                "sync.bootstrap_identity",
                json!({ "project_id": project, "device_id": device }),
            ),
            SyncCommand::BootstrapTrust { descriptor } => {
                // The descriptor JSON matches the RPC params 1:1, so forward it
                // verbatim (file path, or `-` for stdin).
                let raw = if descriptor == "-" {
                    let mut buf = String::new();
                    std::io::Read::read_to_string(&mut std::io::stdin(), &mut buf).map_err(
                        |error| format!("failed to read descriptor from stdin: {error}"),
                    )?;
                    buf
                } else {
                    std::fs::read_to_string(descriptor).map_err(|error| {
                        format!("failed to read descriptor '{descriptor}': {error}")
                    })?
                };
                let params: Value = serde_json::from_str(&raw)
                    .map_err(|error| format!("descriptor is not valid JSON: {error}"))?;
                ("sync.bootstrap_trust", params)
            }
            SyncCommand::Serve { project, bind } => (
                "sync.serve",
                json!({ "project_id": project, "bind_addr": bind }),
            ),
        },
        Commands::Conflict(group) => match &group.command {
            ConflictCommand::List { project } => {
                ("conflict.list", json!({ "project_id": project }))
            }
            ConflictCommand::Get { project, conflict } => (
                "conflict.get",
                json!({ "project_id": project, "conflict_id": conflict }),
            ),
            ConflictCommand::Resolve {
                project,
                conflict,
                choice,
            } => (
                "conflict.resolve",
                json!({
                    "project_id": project,
                    "conflict_id": conflict,
                    "choice": choice,
                }),
            ),
        },
        // `Commands::Gc` is handled by `cmd_gc`, which renders a table instead
        // of dumping the raw envelope.
        _ => return Err("INTERNAL_ERROR: unsupported project sync command".to_string()),
    };
    daemon_result(sock, method, params)
}

fn pretty(v: &Value) -> String {
    serde_json::to_string_pretty(v).unwrap_or_default()
}

/// True when stdout is a terminal — used to default pretty output without
/// breaking pipes/scripts that parse raw JSON.
fn stdout_is_tty() -> bool {
    std::io::stdout().is_terminal()
}

/// Compact "12s" / "3m" / "2h" / "5d" age strings.
fn humanize_age_secs(secs: i64) -> String {
    if secs < 0 {
        return "0s".to_string();
    }
    if secs < 60 {
        format!("{secs}s")
    } else if secs < 3600 {
        format!("{}m", secs / 60)
    } else if secs < 86400 {
        format!("{}h", secs / 3600)
    } else {
        format!("{}d", secs / 86400)
    }
}

/// Truncate to `n` chars (unicode-aware), append `…` when cut.
fn truncate_chars(s: &str, n: usize) -> String {
    let chars: Vec<char> = s.chars().collect();
    if chars.len() <= n {
        s.to_string()
    } else {
        let mut out: String = chars.into_iter().take(n.saturating_sub(1)).collect();
        out.push('…');
        out
    }
}

/// Icon + status label for a task row.
fn task_status_glyph(
    status: &str,
    is_stale: bool,
    needs_attention: bool,
) -> (&'static str, &'static str) {
    match status {
        "in_progress" => ("★", "in_progress"),
        "assigned" if is_stale => ("⏳", "stale"),
        "assigned" => ("◯", "assigned"),
        "completed" => ("✓", "completed"),
        "blocked" => ("✗", "blocked"),
        "failed" => ("✗", "failed"),
        "cancelled" => ("✗", "cancelled"),
        "abandoned" => ("✗", "abandoned"),
        "review_ready" | "needs_review" => ("🔍", "review"),
        _ if needs_attention => ("⏳", status_or_unknown(status)),
        _ => ("·", status_or_unknown(status)),
    }
}

fn status_or_unknown(s: &str) -> &'static str {
    // Convert dynamic str into a small static set without leaking; fall back to "?".
    match s {
        "open" => "open",
        "queued" => "queued",
        "running" => "running",
        "pending" => "pending",
        _ => "?",
    }
}

/// Render `team.task.list` response as a compact table.
fn format_task_list_pretty(v: &Value) -> String {
    let tasks = match v["result"]["tasks"].as_array() {
        Some(t) => t,
        None => return "(no tasks)".to_string(),
    };
    if tasks.is_empty() {
        return "(no tasks)".to_string();
    }
    let now_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let mut lines: Vec<String> = Vec::with_capacity(tasks.len() + 1);
    lines.push(format!(
        "{:<2} {:<11} {:<8} {:<12} {:<5} {:>6}  {}",
        "", "status", "id", "assignee", "prio", "age", "title"
    ));
    for t in tasks {
        let status = t["status"].as_str().unwrap_or("?");
        let is_stale = t["is_stale"].as_bool().unwrap_or(false);
        let needs_attn = t["needs_attention"].as_bool().unwrap_or(false);
        let (icon, label) = task_status_glyph(status, is_stale, needs_attn);
        let id = t["id"].as_str().unwrap_or("");
        let id_short: String = id.chars().take(8).collect();
        let assignee = t["assignee"].as_str().unwrap_or("-");
        let prio = t["priority"].as_u64().unwrap_or(0);
        let age = task_age_seconds(t, now_secs);
        let title = t["title"].as_str().unwrap_or("");
        lines.push(format!(
            "{:<2} {:<11} {:<8} {:<12} P{:<4} {:>6}  {}",
            icon,
            label,
            id_short,
            truncate_chars(assignee, 12),
            prio,
            humanize_age_secs(age),
            truncate_chars(title, 60)
        ));
    }
    lines.join("\n")
}

/// One-line summary for a single task (used by `task current`).
fn format_task_oneline(t: &Value) -> String {
    let now_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let status = t["status"].as_str().unwrap_or("?");
    let is_stale = t["is_stale"].as_bool().unwrap_or(false);
    let needs_attn = t["needs_attention"].as_bool().unwrap_or(false);
    let (icon, label) = task_status_glyph(status, is_stale, needs_attn);
    let id = t["id"].as_str().unwrap_or("");
    let id_short: String = id.chars().take(8).collect();
    let prio = t["priority"].as_u64().unwrap_or(0);
    let age = task_age_seconds(t, now_secs);
    let title = t["title"].as_str().unwrap_or("");
    format!(
        "{} {} [P{}] {} {} — \"{}\"",
        icon,
        id_short,
        prio,
        label,
        humanize_age_secs(age),
        truncate_chars(title, 80)
    )
}

/// Best-effort age in seconds — prefers server-supplied `stale_seconds` or a
/// timestamp delta from `last_progress_at`/`updated_at`/`created_at`.
fn task_age_seconds(t: &Value, now_secs: i64) -> i64 {
    if let Some(s) = t["stale_seconds"].as_i64() {
        return s.max(0);
    }
    for field in ["last_progress_at", "updated_at", "created_at"] {
        if let Some(ts) = t[field].as_str() {
            if let Some(d) = parse_rfc3339_to_unix(ts) {
                return (now_secs - d).max(0);
            }
        }
    }
    0
}

/// Minimal ISO-8601/RFC3339 parser (`2026-05-18T02:07:14Z`) → unix seconds.
fn parse_rfc3339_to_unix(s: &str) -> Option<i64> {
    if s.len() < 20 || !s.ends_with('Z') {
        return None;
    }
    let year: i64 = s.get(0..4)?.parse().ok()?;
    let month: i64 = s.get(5..7)?.parse().ok()?;
    let day: i64 = s.get(8..10)?.parse().ok()?;
    let hour: i64 = s.get(11..13)?.parse().ok()?;
    let minute: i64 = s.get(14..16)?.parse().ok()?;
    let second: i64 = s.get(17..19)?.parse().ok()?;
    // Days from civil — Howard Hinnant's formula.
    let y = if month <= 2 { year - 1 } else { year };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as i64;
    let m = month as i64;
    let d = day as i64;
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146097 + doe - 719468;
    Some(days * 86400 + hour * 3600 + minute * 60 + second)
}

/// Render `team.inbox` response as a compact table.
fn format_inbox_pretty(v: &Value) -> String {
    let items = match v["result"]["items"].as_array() {
        Some(i) => i,
        None => return "(empty inbox)".to_string(),
    };
    if items.is_empty() {
        return "(empty inbox)".to_string();
    }
    let mut lines: Vec<String> = Vec::with_capacity(items.len() + 1);
    lines.push(format!(
        "{:<2} {:<8} {:<10} {:<12} {:<5} {:>6}  {}",
        "", "kind", "status", "from", "prio", "age", "summary/title"
    ));
    for it in items {
        let kind = it["kind"].as_str().unwrap_or("?");
        let status = it["status"].as_str().unwrap_or("-");
        let is_stale = it["is_stale"].as_bool().unwrap_or(false);
        let age = it["age_seconds"].as_i64().unwrap_or(0);
        let from = it["agent_name"].as_str().unwrap_or("-");
        let prio = it["priority"].as_u64().unwrap_or(0);
        let title = it["task_title"]
            .as_str()
            .or_else(|| it["summary"].as_str())
            .or_else(|| it["reason"].as_str())
            .unwrap_or("");
        let icon = match kind {
            _ if is_stale => "⏳",
            "task" => "★",
            "report" => "📄",
            "note" => "·",
            _ => "·",
        };
        lines.push(format!(
            "{:<2} {:<8} {:<10} {:<12} P{:<4} {:>6}  {}",
            icon,
            truncate_chars(kind, 8),
            truncate_chars(status, 10),
            truncate_chars(from, 12),
            prio,
            humanize_age_secs(age),
            truncate_chars(title, 60)
        ));
    }
    lines.join("\n")
}

/// Run heartbeat in a loop every `interval` seconds.
/// Stops when the parent process exits (detected via kill -0) or SIGINT/SIGTERM.
fn run_heartbeat_auto(
    sock: &PathBuf,
    team: &str,
    agent: &str,
    interval: u64,
    message: Option<&str>,
) -> Result<Value, String> {
    use std::sync::atomic::{AtomicBool, Ordering};

    static STOP: AtomicBool = AtomicBool::new(false);

    extern "C" fn handle_signal(_: libc::c_int) {
        STOP.store(true, Ordering::SeqCst);
    }
    unsafe {
        libc::signal(
            libc::SIGINT,
            handle_signal as *const () as libc::sighandler_t,
        );
        libc::signal(
            libc::SIGTERM,
            handle_signal as *const () as libc::sighandler_t,
        );
    }

    let ppid = unsafe { libc::getppid() };
    let msg = message.unwrap_or("working...");

    eprintln!(
        "auto-heartbeat started (interval={}s, ppid={}, send SIGINT/SIGTERM to stop)",
        interval, ppid
    );

    loop {
        // Send heartbeat
        let _ = rpc_call(
            sock,
            "team.agent.heartbeat",
            json!({
                "team_name": team,
                "agent_name": agent,
                "summary": msg,
            }),
        );

        // Sleep in 100ms chunks to react to signals quickly
        let ticks = interval * 10;
        for _ in 0..ticks {
            if STOP.load(Ordering::SeqCst) {
                eprintln!("auto-heartbeat stopped (signal).");
                return Ok(json!({"ok": true, "stopped": "signal"}));
            }
            thread::sleep(Duration::from_millis(100));
        }

        // Check if parent process is still alive (kill -0)
        let alive = unsafe { libc::kill(ppid, 0) == 0 };
        if !alive {
            eprintln!("auto-heartbeat stopped (parent exited).");
            return Ok(json!({"ok": true, "stopped": "parent_exited"}));
        }
    }
}

// ── Helpers ──────────────────────────────────────────────────────────

fn append_report_suffix(text: &str, no_report: bool) -> String {
    if no_report {
        text.to_string()
    } else {
        format!("{text}{REPORT_SUFFIX}")
    }
}

fn shell_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\\''"))
}

fn terminal_safe(value: &str) -> String {
    let mut safe = String::with_capacity(value.len());
    for ch in value.chars() {
        match ch {
            '\n' => safe.push_str("\\n"),
            '\r' => safe.push_str("\\r"),
            '\t' => safe.push_str("\\t"),
            ch if ch.is_control() => safe.push_str(&format!("\\u{{{:04X}}}", ch as u32)),
            ch => safe.push(ch),
        }
    }
    safe
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum MeshLookup {
    Id,
    Name,
}

#[derive(Debug, PartialEq, Eq)]
struct MeshSelector<'a> {
    host: Option<&'a str>,
    agent: &'a str,
    lookup: MeshLookup,
}

fn is_mesh_uuid(value: &str) -> bool {
    value.len() == 36
        && value.bytes().enumerate().all(|(index, byte)| {
            if matches!(index, 8 | 13 | 18 | 23) {
                byte == b'-'
            } else {
                byte.is_ascii_hexdigit()
            }
        })
}

fn parse_mesh_request_id(value: &str) -> Result<String, &'static str> {
    is_mesh_uuid(value)
        .then(|| value.to_owned())
        .ok_or("request ID must be a UUID")
}

fn mesh_selector(
    target: &str,
    explicit: Option<MeshLookup>,
) -> Result<Option<MeshSelector<'_>>, &'static str> {
    let (host, agent) = match target.rsplit_once('/') {
        Some((host, agent)) if !host.trim().is_empty() && !agent.trim().is_empty() => {
            (Some(host), agent)
        }
        Some(_) => return Err("expected HOST/AGENT"),
        None => (None, target),
    };
    let daemon_id = agent
        .split_once('@')
        .is_some_and(|(name, team)| !name.is_empty() && !team.is_empty());
    let uuid = is_mesh_uuid(agent);
    if explicit.is_some() && agent.trim().is_empty() {
        return Err("expected an agent name or ID");
    }
    let lookup = explicit.or_else(|| {
        if daemon_id || uuid {
            Some(MeshLookup::Id)
        } else {
            host.map(|_| MeshLookup::Name)
        }
    });
    Ok(lookup.map(|lookup| MeshSelector {
        host,
        agent,
        lookup,
    }))
}

#[derive(serde::Deserialize)]
struct MeshRecipient {
    host: String,
    host_key: Option<String>,
    agent_id: String,
    agent_name: String,
    team_name: String,
    can_receive: bool,
    unavailable_reason: Option<String>,
}

fn mesh_failed(reason: impl AsRef<str>, request_id: Option<&str>) -> Value {
    json!({
        "ok": false, "state": "failed", "delivered": false,
        "reason": reason.as_ref(), "request_id": request_id,
    })
}

/// Whether a host answered `team.recipients` by saying it has no such team.
fn recipient_team_missing(response: &Value, team: &str) -> bool {
    response["error"]["code"] == "not_found"
        || response["error"]["message"].as_str() == Some(format!("team not found: {team}").as_str())
}

/// The daemon's recipients for `team`, or the app's when the daemon has no
/// such team. A workspace team made by the review board switch lives only in
/// the app, so the daemon answers `team not found` for it. The daemon's answer
/// stands when the app cannot be reached or does not have the team either.
fn recipients_falling_back_to_app(
    daemon: Result<Value, String>,
    team: Option<&str>,
    app: impl FnOnce() -> Result<Value, String>,
) -> Result<Value, String> {
    let Some(team) = team else { return daemon };
    if !matches!(&daemon, Ok(response) if recipient_team_missing(response, team)) {
        return daemon;
    }
    match app() {
        Ok(response)
            if !recipient_team_missing(&response, team) && response.get("error").is_none() =>
        {
            Ok(response)
        }
        _ => daemon,
    }
}

fn mesh_recipients(sock: &PathBuf, team: &str) -> Result<Vec<MeshRecipient>, String> {
    let response = rpc_call(sock, "team.recipients", json!({ "team_name": team }))?;
    if recipient_team_missing(&response, team) {
        return Ok(Vec::new());
    }
    let response = successful_rpc_envelope(Ok(response))?;
    let rows = response["result"]["recipients"]
        .as_array()
        .ok_or_else(|| "missing mesh recipient catalog".to_string())?;
    rows.iter()
        .map(|row| {
            if !row
                .get("host_key")
                .is_some_and(|key| key.is_null() || key.is_string())
            {
                return Err("mesh recipient is missing a valid host_key".to_string());
            }
            serde_json::from_value(row.clone())
                .map_err(|error| format!("invalid mesh recipient: {error}"))
        })
        .collect()
}

fn resolve_mesh_recipient<'a>(
    selector: &MeshSelector<'_>,
    catalogs: &'a [(bool, Vec<MeshRecipient>)],
) -> Result<(bool, &'a MeshRecipient), Value> {
    let matches: Vec<_> = catalogs
        .iter()
        .flat_map(|(daemon, rows)| rows.iter().map(move |row| (*daemon, row)))
        .filter(|(_, row)| {
            selector.host.is_none_or(|host| {
                row.host == host
                    || row.host_key.as_deref() == Some(host)
                    || (host == "local" && row.host_key.is_none())
            }) && match selector.lookup {
                MeshLookup::Id => row.agent_id == selector.agent,
                MeshLookup::Name => row.agent_name == selector.agent,
            }
        })
        .collect();
    match matches.as_slice() {
        [target] => Ok(*target),
        [] => Err(mesh_failed("recipient_not_found", None)),
        _ => {
            let mut error = mesh_failed("recipient_ambiguous", None);
            error["candidates"] = Value::Array(
                matches
                    .into_iter()
                    .map(|(_, row)| {
                        json!({
                            "host": row.host, "host_key": row.host_key, "agent_id": row.agent_id,
                            "agent_name": row.agent_name, "team_name": row.team_name,
                        })
                    })
                    .collect(),
            );
            Err(error)
        }
    }
}

fn mesh_send_result(response: Result<Value, String>, expected_id: Option<&str>) -> Value {
    let response = match response {
        Ok(response) => response,
        Err(reason) => return mesh_failed(reason, expected_id),
    };
    if rpc_response_failed(&response) {
        let error = &response["error"];
        let reason = error["message"]
            .as_str()
            .or_else(|| error.as_str())
            .unwrap_or("mesh_send_failed");
        return mesh_failed(
            reason,
            expected_id.or_else(|| error["data"]["request_id"].as_str()),
        );
    }
    let receipt = &response["result"];
    let request_id = receipt["request_id"].as_str();
    if expected_id.is_some() && request_id != expected_id {
        return mesh_failed("invalid_mesh_receipt", expected_id);
    }
    match receipt["state"].as_str() {
        Some(state @ ("submitted" | "delivered")) if request_id.is_some() => json!({
            "ok": true, "state": state, "delivered": state == "delivered",
            "request_id": request_id, "agent_id": receipt["agent_id"],
            "reply_offered": receipt["reply_offered"].as_bool().unwrap_or(false),
        }),
        _ => mesh_failed("invalid_mesh_receipt", request_id),
    }
}

/// Whether a mesh send offers the recipient one answer, and for how long.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct MeshReplyOptions {
    offer: bool,
    ttl_seconds: Option<u32>,
}

fn mesh_reply_options(command: &Commands) -> MeshReplyOptions {
    match command {
        Commands::Send {
            no_reply,
            reply_ttl,
            ..
        } => MeshReplyOptions {
            offer: !*no_reply,
            ttl_seconds: *reply_ttl,
        },
        _ => MeshReplyOptions {
            offer: false,
            ttl_seconds: None,
        },
    }
}

/// Who sends, as the pane's environment says. The app checks it before it
/// grants the recipient an answer: a leader by its request token, an agent
/// by its instance and pane. Any other caller sends without a sender.
fn mesh_sender(env: impl Fn(&str) -> Option<String>) -> Option<Value> {
    let get = |name: &str| env(name).filter(|value| !value.trim().is_empty());
    let team = get("TERMMESH_TEAM")?;
    if let Some(token) = get("TERMMESH_LEADER_REQUEST_TOKEN") {
        return Some(json!({
            "kind": "leader", "team_name": team, "leader_request_token": token,
        }));
    }
    let instance = get("TERMMESH_AGENT_INSTANCE_ID")?;
    let panel = get("TERMMESH_PANEL_ID").or_else(|| get("TERMMESH_SURFACE_ID"))?;
    Some(json!({
        "kind": "agent", "team_name": team, "agent_instance_id": instance, "panel_id": panel,
    }))
}

/// The ids this session may have been addressed by: a team agent by its
/// instance, a leader by its pane. The app tries each against the reply
/// slots this host recorded.
fn mesh_reply_agent_ids(env: impl Fn(&str) -> Option<String>) -> Vec<String> {
    let mut ids: Vec<String> = Vec::new();
    for name in [
        "TERMMESH_AGENT_INSTANCE_ID",
        "TERMMESH_PANEL_ID",
        "TERMMESH_SURFACE_ID",
    ] {
        if let Some(value) = env(name).map(|value| value.trim().to_owned()) {
            if !value.is_empty() && !ids.contains(&value) {
                ids.push(value);
            }
        }
    }
    ids
}

fn mesh_reply_text(words: &[String], file: Option<&Path>) -> Result<String, String> {
    let text = match file {
        Some(path) if path == Path::new("-") => {
            let mut text = String::new();
            std::io::stdin()
                .read_to_string(&mut text)
                .map_err(|error| format!("message_file_unreadable: {error}"))?;
            text
        }
        Some(path) => {
            fs::read_to_string(path).map_err(|error| format!("message_file_unreadable: {error}"))?
        }
        None => words.join(" "),
    };
    if text.trim().is_empty() {
        return Err("invalid_reply".to_owned());
    }
    Ok(text)
}

fn mesh_reply_result(response: Result<Value, String>, request_id: &str) -> Value {
    let response = match response {
        Ok(response) => response,
        Err(reason) => return mesh_failed(reason, Some(request_id)),
    };
    if rpc_response_failed(&response) {
        let error = &response["error"];
        let reason = error["message"]
            .as_str()
            .or_else(|| error.as_str())
            .unwrap_or("mesh_reply_failed");
        return mesh_failed(reason, Some(request_id));
    }
    let receipt = &response["result"];
    match (receipt["state"].as_str(), receipt["request_id"].as_str()) {
        (Some("submitted"), Some(id)) if id.eq_ignore_ascii_case(request_id) => json!({
            "ok": true, "state": "submitted", "delivered": false, "request_id": id,
        }),
        _ => mesh_failed("invalid_reply_receipt", Some(request_id)),
    }
}

fn send_mesh_reply(request_id: &str, text: &str, agent_ids: &[String]) -> Value {
    if remote_leader_route().is_some() {
        return mesh_failed(
            "mesh_reply_requires_local_control_connection",
            Some(request_id),
        );
    }
    if agent_ids.is_empty() {
        return mesh_failed("reply_slot_not_found", Some(request_id));
    }
    let app = resolve_remote_app_socket()
        .map(PathBuf::from)
        .filter(is_socket_alive)
        .or_else(|| resolve_app_socket(None).map(PathBuf::from));
    let Some(app) = app else {
        return mesh_failed("app_socket_not_found", Some(request_id));
    };
    mesh_reply_result(
        rpc_call_timeout(
            &app,
            "team.mesh.reply.send",
            json!({ "request_id": request_id, "text": text, "agent_ids": agent_ids }),
            95,
        ),
        request_id,
    )
}

fn send_mesh_message(
    selector: &MeshSelector<'_>,
    team: &str,
    text: &str,
    request_id: Option<&str>,
    reply: MeshReplyOptions,
) -> Value {
    if remote_leader_route().is_some() {
        return mesh_failed("mesh_send_requires_local_control_connection", None);
    }
    let app = resolve_remote_app_socket()
        .map(PathBuf::from)
        .filter(is_socket_alive)
        .or_else(|| resolve_app_socket(None).map(PathBuf::from));
    let Some(app) = app else {
        return mesh_failed("app_socket_not_found", None);
    };
    let app_rows = match mesh_recipients(&app, team) {
        Ok(rows) => rows,
        Err(reason) => return mesh_failed(reason, None),
    };
    let mut catalogs = vec![(false, app_rows)];
    if let Some(daemon) = detect_daemon_socket().filter(|daemon| *daemon != app) {
        match mesh_recipients(&daemon, team) {
            Ok(rows) => catalogs.push((true, rows)),
            Err(reason) => return mesh_failed(reason, None),
        }
    }
    let (daemon, recipient) = match resolve_mesh_recipient(selector, &catalogs) {
        Ok(recipient) => recipient,
        Err(error) => return error,
    };
    let owner_must_check = recipient.host_key.is_some()
        && recipient.unavailable_reason.as_deref() == Some("query_owning_host");
    if !recipient.can_receive && !owner_must_check {
        return mesh_failed(
            recipient
                .unavailable_reason
                .as_deref()
                .unwrap_or("recipient_unavailable"),
            None,
        );
    }
    let mut params = json!({
        "host_key": recipient.host_key, "team_name": recipient.team_name,
        "agent_id": recipient.agent_id, "text": text,
    });
    if daemon {
        params["local_backend"] = json!("daemon");
    }
    if let Some(request_id) = request_id {
        params["request_id"] = json!(request_id);
    }
    // An answer is the default; old apps ignore these fields.
    if !reply.offer {
        params["reply"] = json!(false);
    } else {
        if let Some(ttl) = reply.ttl_seconds {
            params["reply_ttl_seconds"] = json!(ttl);
        }
        if let Some(sender) = mesh_sender(|name| env::var(name).ok()) {
            params["sender"] = sender;
        }
    }
    mesh_send_result(
        rpc_call_timeout(&app, "team.mesh.send", params, 95),
        request_id,
    )
}

/// The output of `send` to a mesh target, or `None` when the target is a
/// team agent and the team send runs instead.
fn mesh_send_command<F>(command: &Commands, send: F) -> Option<Value>
where
    F: FnOnce(&MeshSelector<'_>, &str, Option<&str>) -> Value,
{
    let Commands::Send {
        agent,
        text,
        mesh,
        mesh_name,
        request_id,
        expect_reply,
        task,
        panel,
        agent_instance_id,
        no_reply,
        reply_ttl,
        ..
    } = command
    else {
        return None;
    };
    let lookup = if *mesh {
        Some(MeshLookup::Id)
    } else if *mesh_name {
        Some(MeshLookup::Name)
    } else {
        None
    };
    let request_id = request_id.as_deref();
    match mesh_selector(agent, lookup) {
        Ok(Some(selector)) => {
            let mut response = if *expect_reply
                || task.is_some()
                || panel.is_some()
                || agent_instance_id.is_some()
            {
                mesh_failed("mesh targets cannot use --expect-reply, --task, --panel, or --agent-instance-id", None)
            } else {
                send(&selector, text, request_id)
            };
            if response["request_id"].is_null() {
                response["request_id"] = json!(request_id);
            }
            Some(response)
        }
        Err(reason) => Some(mesh_failed(reason, request_id)),
        Ok(None) if request_id.is_some() => Some(mesh_failed(
            "--request-id requires a mesh target",
            request_id,
        )),
        Ok(None) if *no_reply || reply_ttl.is_some() => Some(mesh_failed(
            "--no-reply and --reply-ttl require a mesh target",
            None,
        )),
        Ok(None) => None,
    }
}

#[cfg(test)]
mod protocol_guard_tests {
    use super::*;

    #[test]
    fn taskless_report_blocks_keep_the_command_and_say_there_is_no_task() {
        for block in [REPORT_SUFFIX, BROADCAST_SUFFIX] {
            assert!(block.contains("MUST run this shell command"));
            assert!(block.contains("has no task"));
            for field in ["STATUS:", "FILES:", "VERIFY:", "NEXT:", "FULL_REPORT:"] {
                assert!(block.contains(field), "{field}");
            }
            assert!(!block.contains("\nATTEMPT:"));
            assert!(block.contains("NEEDS_REVIEW\nTASK: none\nFILES:"));
        }
    }

    fn parse(args: &[&str]) -> Cli {
        Cli::try_parse_from(args).expect("parse")
    }

    #[test]
    fn empty_or_blank_instructions_are_refused_for_delegate_and_fan_out() {
        for text in ["", "   ", " \t\n "] {
            assert!(empty_instruction_error(
                &parse(&["tm-agent", "delegate", "executor", text]).command
            )
            .is_some());
            assert!(
                empty_instruction_error(&parse(&["tm-agent", "fan-out", text]).command).is_some()
            );
        }
        assert!(empty_instruction_error(
            &parse(&["tm-agent", "delegate", "executor", "fix it"]).command
        )
        .is_none());
        assert!(
            empty_instruction_error(&parse(&["tm-agent", "fan-out", "fix it"]).command).is_none()
        );
        assert!(
            empty_instruction_error(&parse(&["tm-agent", "send", "executor", ""]).command)
                .is_none()
        );
    }

    #[test]
    fn queued_notice_only_for_a_send_queued_behind_a_turn() {
        let queued = json!({"result": {"delivery_scope": "queued_local", "text_delivered": true}});
        let written =
            json!({"result": {"delivery_scope": "transport_write", "text_delivered": true}});
        let notice = queued_behind_turn_notice(&queued, "executor").expect("notice");
        assert!(notice.contains("executor") && notice.contains("queued"));
        assert!(queued_behind_turn_notice(&written, "executor").is_none());
        assert!(queued_behind_turn_notice(&json!({}), "executor").is_none());
        let positioned = json!({"result": {"queued_behind_turn": true, "queue_position": 2}});
        assert!(queued_behind_turn_notice(&positioned, "executor")
            .expect("notice")
            .contains("queue position 2"));
        let not_queued =
            json!({"result": {"queued_behind_turn": false, "delivery_scope": "transport_write"}});
        assert!(queued_behind_turn_notice(&not_queued, "executor").is_none());
    }
}

#[cfg(test)]
mod mesh_send_tests {
    use super::*;

    #[test]
    fn recipients_fall_back_to_the_app_only_when_the_daemon_lacks_the_team() {
        let missing =
            || Ok(json!({"id": 1, "error": {"code": -32601, "message": "team not found: ws-1"}}));
        let rows = |who: &str| Ok(json!({"id": 1, "result": {"recipients": [{"agent_id": who}]}}));
        let pick =
            |daemon: Result<Value, String>, team: Option<&str>, app: Result<Value, String>| {
                recipients_falling_back_to_app(daemon, team, || app)
            };

        assert_eq!(pick(missing(), Some("ws-1"), rows("app")), rows("app"));
        assert_eq!(
            pick(rows("daemon"), Some("ws-1"), rows("app")),
            rows("daemon")
        );
        assert_eq!(pick(missing(), Some("ws-1"), missing()), missing());
        assert_eq!(
            pick(
                missing(),
                Some("ws-1"),
                Err("recipient host socket not found".into())
            ),
            missing()
        );
        assert_eq!(
            pick(
                missing(),
                Some("ws-1"),
                Ok(json!({"id": 1, "error": {"code": -32000, "message": "boom"}}))
            ),
            missing()
        );
        // A host may say the team is missing by code instead of by message.
        let missing_by_code =
            || Ok(json!({"id": 1, "error": {"code": "not_found", "message": "no such team"}}));
        assert_eq!(
            pick(missing_by_code(), Some("ws-1"), rows("app")),
            rows("app")
        );
        assert_eq!(
            pick(rows("daemon"), Some("ws-1"), missing_by_code()),
            rows("daemon")
        );
        assert_eq!(pick(missing(), Some("ws-1"), missing_by_code()), missing());
        // A daemon error about something else is not a missing team.
        let other = || {
            Ok(json!({"id": 1, "error": {"code": -32000, "message": "host has no team subsystem"}}))
        };
        assert_eq!(pick(other(), Some("ws-1"), rows("app")), other());
        // A project lookup names no team, so it never falls back.
        assert_eq!(pick(missing(), None, rows("app")), missing());
        let mut app_called = false;
        let _ = recipients_falling_back_to_app(rows("daemon"), Some("ws-1"), || {
            app_called = true;
            rows("app")
        });
        assert!(
            !app_called,
            "a daemon that has the team is the only host asked"
        );
    }

    #[test]
    fn mesh_reply_parses_text_or_a_file_but_not_both() {
        let parse = |args: &[&str]| {
            let mut all = vec!["tm-agent", "mesh-reply"];
            all.extend_from_slice(args);
            Cli::try_parse_from(all)
        };
        let words = parse(&["44dcecc3-db10-43b1-aef4-3145d61c293d", "all", "done"]).unwrap();
        assert!(matches!(
            words.command,
            Commands::MeshReply { ref text, message_file: None, .. } if text == &["all", "done"]
        ));
        let file = parse(&["r", "--message-file", "-"]).unwrap();
        assert!(matches!(
            file.command,
            Commands::MeshReply { message_file: Some(ref path), .. } if path == Path::new("-")
        ));
        assert!(parse(&["r"]).is_err(), "an answer needs text");
        assert!(parse(&["r", "x", "--message-file", "f"]).is_err());
        assert_eq!(
            mesh_reply_text(&["  ".to_owned()], None),
            Err("invalid_reply".to_owned())
        );
    }

    #[test]
    fn mesh_reply_names_the_ids_this_session_answers_to() {
        let env = |pairs: &'static [(&'static str, &'static str)]| {
            move |name: &str| {
                pairs
                    .iter()
                    .find(|(key, _)| *key == name)
                    .map(|(_, value)| (*value).to_owned())
            }
        };
        assert_eq!(
            mesh_reply_agent_ids(env(&[
                ("TERMMESH_AGENT_INSTANCE_ID", "inst"),
                ("TERMMESH_PANEL_ID", "PANE"),
                ("TERMMESH_SURFACE_ID", "PANE"),
            ])),
            vec!["inst".to_owned(), "PANE".to_owned()]
        );
        assert!(mesh_reply_agent_ids(env(&[("TERMMESH_PANEL_ID", " ")])).is_empty());
    }

    #[test]
    fn mesh_reply_reports_the_host_receipt_or_its_reason() {
        let id = "44DCECC3-DB10-43B1-AEF4-3145D61C293D";
        let ok = mesh_reply_result(
            Ok(json!({"result": {"state": "submitted", "request_id": id}})),
            &id.to_lowercase(),
        );
        assert_eq!(ok["ok"], true);
        assert_eq!(ok["request_id"], id);
        let refused = mesh_reply_result(
            Ok(json!({"error": {"code": "mesh_reply_failed", "message": "reply_grant_used"}})),
            id,
        );
        assert_eq!(refused["reason"], "reply_grant_used");
        assert_eq!(refused["request_id"], id);
        let other = mesh_reply_result(
            Ok(json!({"result": {"state": "submitted", "request_id": "other"}})),
            id,
        );
        assert_eq!(other["reason"], "invalid_reply_receipt");
        assert_eq!(
            mesh_reply_result(Err("app_socket_not_found".into()), id)["reason"],
            "app_socket_not_found"
        );
        assert_eq!(
            send_mesh_reply(id, "x", &[])["reason"],
            "reply_slot_not_found"
        );
    }

    #[test]
    fn a_mesh_send_names_its_sender_from_the_pane_environment() {
        let env = |pairs: &'static [(&'static str, &'static str)]| {
            move |name: &str| {
                pairs
                    .iter()
                    .find(|(key, _)| *key == name)
                    .map(|(_, value)| (*value).to_owned())
            }
        };
        assert_eq!(
            mesh_sender(env(&[
                ("TERMMESH_TEAM", "t"),
                ("TERMMESH_LEADER_REQUEST_TOKEN", "tok"),
                ("TERMMESH_AGENT_INSTANCE_ID", "i"),
            ])),
            Some(json!({"kind": "leader", "team_name": "t", "leader_request_token": "tok"}))
        );
        assert_eq!(
            mesh_sender(env(&[
                ("TERMMESH_TEAM", "t"),
                ("TERMMESH_AGENT_INSTANCE_ID", "i"),
                ("TERMMESH_PANEL_ID", "p"),
            ])),
            Some(
                json!({"kind": "agent", "team_name": "t", "agent_instance_id": "i", "panel_id": "p"})
            )
        );
        assert_eq!(
            mesh_sender(env(&[
                ("TERMMESH_TEAM", "t"),
                ("TERMMESH_AGENT_INSTANCE_ID", "i")
            ])),
            None,
            "an agent without a pane id is not a sender"
        );
        assert_eq!(
            mesh_sender(env(&[("TERMMESH_LEADER_REQUEST_TOKEN", "tok")])),
            None,
            "no team, no sender"
        );
    }

    #[test]
    fn reply_flags_apply_to_mesh_targets_only() {
        let parse = |args: &[&str]| {
            let mut all = vec!["tm-agent", "send"];
            all.extend_from_slice(args);
            Cli::try_parse_from(all)
        };
        let offered = parse(&["--mesh", "a", "x"]).unwrap();
        assert_eq!(
            mesh_reply_options(&offered.command),
            MeshReplyOptions {
                offer: true,
                ttl_seconds: None
            }
        );
        let ttl = parse(&["--mesh", "--reply-ttl", "60", "a", "x"]).unwrap();
        assert_eq!(mesh_reply_options(&ttl.command).ttl_seconds, Some(60));
        let off = parse(&["--mesh", "--no-reply", "a", "x"]).unwrap();
        assert!(!mesh_reply_options(&off.command).offer);
        for bad in [
            &["--mesh", "--reply-ttl", "0", "a", "x"][..],
            &["--mesh", "--reply-ttl", "3601", "a", "x"],
            &["--mesh", "--no-reply", "--reply-ttl", "60", "a", "x"],
        ] {
            assert!(parse(bad).is_err(), "{bad:?}");
        }
        let local = parse(&["--no-reply", "reviewer", "x"]).unwrap();
        let response = mesh_send_command(&local.command, |_, _, _| unreachable!()).unwrap();
        assert_eq!(response["state"], "failed");
    }

    #[test]
    fn a_mesh_receipt_says_whether_the_recipient_may_answer() {
        let receipt = |extra: Value| {
            let mut result = json!({"request_id": "r", "agent_id": "a", "state": "submitted"});
            for (key, value) in extra.as_object().unwrap() {
                result[key] = value.clone();
            }
            mesh_send_result(Ok(json!({"ok": true, "result": result})), Some("r"))
        };
        assert_eq!(receipt(json!({}))["reply_offered"], false);
        assert_eq!(
            receipt(json!({"reply_offered": true}))["reply_offered"],
            true
        );
    }

    #[test]
    fn mesh_targets_support_qualified_names_and_lookup_ids() {
        let qualified = mesh_selector("direct:/tmp/peer.sock/reviewer", None)
            .unwrap()
            .unwrap();
        assert_eq!(qualified.host, Some("direct:/tmp/peer.sock"));
        assert_eq!(qualified.agent, "reviewer");
        for id in ["reviewer@team", "7A638F33-2CB7-4FC5-BD03-0B5F5D1335CB"] {
            assert_eq!(mesh_selector(id, None).unwrap().unwrap().agent, id);
        }
        assert!(mesh_selector("reviewer", None).unwrap().is_none());
        assert_eq!(
            mesh_selector("reviewer", Some(MeshLookup::Name))
                .unwrap()
                .unwrap()
                .agent,
            "reviewer"
        );
        assert!(mesh_selector("peer/", None).is_err());
        let args =
            Cli::try_parse_from(["tm-agent", "send", "--mesh", "reviewer", "hello"]).unwrap();
        assert!(matches!(args.command, Commands::Send { mesh: true, .. }));
        assert!(Cli::try_parse_from([
            "tm-agent", "send", "--mesh", "--task", "t", "reviewer", "hello"
        ])
        .is_err());
    }

    #[test]
    fn duplicate_names_return_candidates_and_exact_host_or_id_selects_one() {
        let row = |host: &str, id: &str| MeshRecipient {
            host: host.into(),
            host_key: Some(format!("key:{host}")),
            agent_id: id.into(),
            agent_name: "reviewer".into(),
            team_name: "team".into(),
            can_receive: false,
            unavailable_reason: Some("query_owning_host".into()),
        };
        let catalogs = [(false, vec![row("peer-a", "first"), row("peer-b", "second")])];
        let ambiguous = mesh_selector("reviewer", Some(MeshLookup::Name))
            .unwrap()
            .unwrap();
        let failure = resolve_mesh_recipient(&ambiguous, &catalogs).err().unwrap();
        assert_eq!(failure["state"], "failed");
        assert_eq!(failure["reason"], "recipient_ambiguous");
        assert_eq!(failure["candidates"][1]["host_key"], "key:peer-b");
        for (target, lookup) in [
            ("peer-b/reviewer", None),
            ("key:peer-b/reviewer", None),
            ("second", Some(MeshLookup::Id)),
        ] {
            let selector = mesh_selector(target, lookup).unwrap().unwrap();
            assert_eq!(
                resolve_mesh_recipient(&selector, &catalogs)
                    .unwrap()
                    .1
                    .agent_id,
                "second"
            );
        }
    }

    #[test]
    fn a_stale_id_never_falls_back_to_an_agent_name() {
        for (target, stale, mode) in [
            (
                "7A638F33-2CB7-4FC5-BD03-0B5F5D1335CB",
                "7A638F33-2CB7-4FC5-BD03-0B5F5D1335CB",
                None,
            ),
            (
                "removed-opaque-id",
                "removed-opaque-id",
                Some(MeshLookup::Id),
            ),
            (
                "local/removed-opaque-id",
                "removed-opaque-id",
                Some(MeshLookup::Id),
            ),
        ] {
            let catalogs = [(
                false,
                vec![MeshRecipient {
                    host: "local".into(),
                    host_key: None,
                    agent_id: "new-id".into(),
                    agent_name: stale.into(),
                    team_name: "team".into(),
                    can_receive: true,
                    unavailable_reason: None,
                }],
            )];
            let selector = mesh_selector(target, mode).unwrap().unwrap();
            let error = resolve_mesh_recipient(&selector, &catalogs).err().unwrap();
            assert_eq!(error["reason"], "recipient_not_found");
        }
    }

    #[test]
    fn a_caller_request_id_must_be_a_uuid_and_match_the_receipt() {
        let id = "44DCECC3-DB10-43B1-AEF4-3145D61C293D";
        assert_eq!(parse_mesh_request_id(id).unwrap(), id);
        assert!(parse_mesh_request_id("invalid").is_err());
        let response = mesh_send_result(
            Ok(json!({"ok":true,"result":{"state":"submitted","request_id":"other"}})),
            Some(id),
        );
        assert_eq!(response["state"], "failed");
        assert_eq!(response["reason"], "invalid_mesh_receipt");
        assert_eq!(response["request_id"], id);
    }

    #[test]
    fn output_preserves_receipt_level_request_id_and_failure_reason() {
        for state in ["submitted", "delivered"] {
            let response = mesh_send_result(
                Ok(json!({
                    "ok": true, "result": {"state": state, "delivered": false, "request_id": "r"},
                })),
                None,
            );
            assert_eq!(response["state"], state);
            assert_eq!(response["delivered"], state == "delivered");
            assert_eq!(response["request_id"], "r");
            assert!(!rpc_response_failed(&response));
        }
        for reason in ["mesh_send_unsupported", "recipient_not_found"] {
            let response = mesh_send_result(
                Ok(json!({
                    "ok": false, "error": {"message": reason, "data": {"request_id": "r"}},
                })),
                None,
            );
            assert_eq!(response["state"], "failed");
            assert_eq!(response["reason"], reason);
            assert_eq!(response["request_id"], "r");
            assert!(rpc_response_failed(&response));
        }
        assert_eq!(
            mesh_send_result(Ok(json!({"ok": true, "result": {"delivered": true}})), None)["state"],
            "failed"
        );
    }

    fn send_args(args: &[&str]) -> Commands {
        let argv = std::iter::once("tm-agent")
            .chain(std::iter::once("send"))
            .chain(args.iter().copied());
        Cli::try_parse_from(argv).unwrap().command
    }

    fn never_sent(_: &MeshSelector<'_>, _: &str, _: Option<&str>) -> Value {
        panic!("nothing may be sent")
    }

    #[test]
    fn send_mesh_name_looks_the_recipient_up_by_name() {
        let catalogs = [(
            false,
            vec![MeshRecipient {
                host: "peer-b".into(),
                host_key: Some("key:peer-b".into()),
                agent_id: "agent-id".into(),
                agent_name: "reviewer".into(),
                team_name: "team".into(),
                can_receive: true,
                unavailable_reason: None,
            }],
        )];
        for (target, host) in [("reviewer", None), ("peer-b/reviewer", Some("peer-b"))] {
            let mut seen = None;
            let response = mesh_send_command(
                &send_args(&["--mesh-name", target, "hello"]),
                |selector, text, request_id| {
                    let recipient = resolve_mesh_recipient(selector, &catalogs).unwrap().1;
                    seen = Some((
                        selector.host.map(str::to_owned),
                        selector.lookup,
                        recipient.agent_id.clone(),
                        text.to_owned(),
                        request_id.map(str::to_owned),
                    ));
                    json!({"ok": true, "state": "submitted", "request_id": "r"})
                },
            )
            .expect("a mesh send");
            assert_eq!(response["state"], "submitted");
            assert_eq!(
                seen,
                Some((
                    host.map(str::to_owned),
                    MeshLookup::Name,
                    "agent-id".to_owned(),
                    "hello".to_owned(),
                    None
                ))
            );
        }
        assert!(
            mesh_send_command(&send_args(&["reviewer", "hello"]), never_sent).is_none(),
            "without --mesh-name a bare name is a team agent"
        );
        for refused in [
            &["--mesh-name", "--mesh", "reviewer", "hello"][..],
            &["--mesh-name", "--task", "t", "reviewer", "hello"][..],
        ] {
            let argv = ["tm-agent", "send"].iter().chain(refused.iter());
            assert!(Cli::try_parse_from(argv).is_err(), "{refused:?}");
        }
    }

    #[test]
    fn a_request_id_on_a_team_send_is_refused_before_anything_is_sent() {
        let id = "44DCECC3-DB10-43B1-AEF4-3145D61C293D";
        let response = mesh_send_command(
            &send_args(&["--request-id", id, "worker", "hello"]),
            never_sent,
        )
        .expect("refused, not sent to the team");
        assert_eq!(response["ok"], false);
        assert_eq!(response["state"], "failed");
        assert_eq!(response["reason"], "--request-id requires a mesh target");
        assert_eq!(response["request_id"], id);
        assert!(rpc_response_failed(&response));

        let response = mesh_send_command(
            &send_args(&["--request-id", id, "peer/", "hello"]),
            never_sent,
        )
        .expect("an invalid target fails");
        assert_eq!(response["reason"], "expected HOST/AGENT");
        assert_eq!(response["request_id"], id);
    }

    #[test]
    fn a_failed_transport_keeps_the_caller_request_id() {
        let id = "44DCECC3-DB10-43B1-AEF4-3145D61C293D";
        let args = send_args(&["--mesh-name", "--request-id", id, "reviewer", "hello"]);
        type Failure = fn(Option<&str>) -> Value;
        let transport_failures: [(&str, Failure); 3] = [
            ("connection refused", |request_id| {
                mesh_send_result(Err("connection refused".to_string()), request_id)
            }),
            ("timeout", |request_id| {
                mesh_send_result(
                    Ok(json!({"ok": false, "error": {"message": "timeout"}})),
                    request_id,
                )
            }),
            // Failures found before the RPC carry no request ID of their own.
            ("app_socket_not_found", |_| {
                mesh_failed("app_socket_not_found", None)
            }),
        ];
        for (reason, fail) in transport_failures {
            let mut sent_id = None;
            let response = mesh_send_command(&args, |_, _, request_id| {
                sent_id = request_id.map(str::to_owned);
                fail(request_id)
            })
            .expect("a mesh send");
            assert_eq!(sent_id.as_deref(), Some(id), "the caller ID is sent");
            assert_eq!(response["ok"], false);
            assert_eq!(response["state"], "failed");
            assert_eq!(response["reason"], reason);
            assert_eq!(response["request_id"], id, "{reason}");
        }
    }
}

/// `tm-agent report`: the report goes first, and the agent's active task is
/// closed only after the owner accepted it.
fn run_report_command<F>(
    team: &str,
    agent: &str,
    report_content: &str,
    mut rpc: F,
) -> Result<Value, String>
where
    F: FnMut(&str, Value) -> Result<Value, String>,
{
    let report_params = json!({
        "team_name": team,
        "agent_name": agent,
        "content": report_content,
    });
    // team.report — retried once on a transport failure. The task is
    // closed only after the owner accepted the report.
    let report_result = submit_report_with_retry(|| rpc("team.report", report_params.clone()));
    if let Err(ref e) = report_result {
        eprintln!("  Warning: team.report failed: {e}");
    }
    // Auto-complete the active task using team.task.list (data command,
    // no MainActor) instead of team.status (UI command) to avoid timeout.
    if report_result.is_ok() {
        if let Ok(task_resp) = rpc(
            "team.task.list",
            json!({
                "team_name": &team, "assignee": &agent
            }),
        ) {
            if let Some(tasks) = task_resp["result"]["tasks"].as_array() {
                let summary = truncate_summary(report_content, 1500);
                // Prefer in_progress task (the one actively being worked on),
                // then fall back to any non-terminal task. This prevents
                // completing a queued/blocked task when multiple tasks exist.
                let target_task = tasks
                    .iter()
                    .find(|t| t["status"].as_str() == Some("in_progress"))
                    .or_else(|| {
                        tasks.iter().find(|t| {
                            let st = t["status"].as_str().unwrap_or("");
                            st != "completed" && st != "failed" && st != "abandoned"
                        })
                    });
                if let Some(t) = target_task {
                    if let Some(tid) = t["id"].as_str() {
                        let update = json!({
                            "team_name": &team, "task_id": tid,
                            "status": "completed", "result": summary,
                        });
                        // task.update — retry once on failure (task stays in_progress forever if lost)
                        let update_result = rpc("team.task.update", update.clone());
                        if let Err(ref e) = update_result {
                            eprintln!("  Warning: task.update failed: {e}, retrying...");
                            let _ = rpc("team.task.update", update);
                        }
                    }
                }
            }
        }
    }
    report_result
}

// ── Main ─────────────────────────────────────────────────────────────

/// The team this invocation's commands name when they do not take one
/// themselves. Also records whether it was derived, which a remote leader
/// route needs: only a derived team may become the route's team.
fn request_team_name(cli: &Cli) -> String {
    // `batch` builds its requests from this same team (`parse_batch_commands`),
    // so only `raw`, whose JSON the user wrote, names a team of its own.
    record_request_team(
        cli.team.as_deref(),
        matches!(cli.command, Commands::Raw { .. }),
    );
    resolve_team_name(cli.team.as_deref())
}

fn empty_instruction_error(command: &Commands) -> Option<&'static str> {
    match command {
        Commands::Delegate { text, .. } if text.trim().is_empty() => {
            Some("delegate needs an instruction: the text is empty, so no task was created")
        }
        Commands::FanOut { text, .. } if text.trim().is_empty() => {
            Some("fan-out needs an instruction: the text is empty, so no task was created")
        }
        _ => None,
    }
}

fn queued_behind_turn_notice(response: &Value, agent: &str) -> Option<String> {
    let result = &response["result"];
    let queued = result["queued_behind_turn"].as_bool().unwrap_or(false)
        || result["delivery_scope"].as_str() == Some("queued_local");
    queued.then(|| {
        let position = result["queue_position"]
            .as_u64()
            .map(|n| format!(" (queue position {n})"))
            .unwrap_or_default();
        format!(
            "send.queued agent={agent}: {agent} is running a turn; the text is queued{position} and is written when that turn ends"
        )
    })
}

fn main() {
    let cli = Cli::parse();
    if let Some(message) = empty_instruction_error(&cli.command) {
        eprintln!("Error: {message}");
        process::exit(2);
    }
    if let Commands::ClaudeQuestion { action } = &cli.command {
        let _ = claude_question::run(action);
        return;
    }
    if let Commands::ClaudeTeamNotice { forget } = &cli.command {
        team_notice::run(*forget);
        return;
    }

    // `ls` queries the host's own peer socket, not the team control
    // socket — handle it before detect_socket() (same rationale as Peer).
    if let Commands::Ls { json, tree } = &cli.command {
        process::exit(peer::ls_local_cmd(*json, *tree));
    }

    // Peer commands carry their own socket path — handle them before
    // the daemon-socket detection that would otherwise fail when there
    // is no running term-mesh daemon in the environment.
    if let Commands::Peer(ref peer_cmd) = cli.command {
        match &peer_cmd.command {
            PeerCommand::Status {
                host,
                remote_socket,
            } => {
                process::exit(peer::status_cmd(host, remote_socket.as_deref()));
            }
            PeerCommand::Ensure {
                host,
                remote_socket,
                key,
                cwd,
                executable,
                args,
                policy,
            } => {
                let policy = match policy {
                    PeerRestartPolicyArg::Never => peer::RestartPolicy::Never,
                    PeerRestartPolicyArg::OnDaemonRestart => peer::RestartPolicy::OnDaemonRestart,
                };
                process::exit(peer::ensure_cmd(
                    host,
                    remote_socket.as_deref(),
                    key,
                    cwd,
                    executable,
                    args,
                    policy,
                ));
            }
            PeerCommand::Terminate {
                host,
                surface_id,
                remote_socket,
            } => {
                process::exit(peer::terminate_cmd(
                    host,
                    remote_socket.as_deref(),
                    surface_id,
                ));
            }
            PeerCommand::List { socket, host } => {
                let result = if let Some(host) = host {
                    peer::list_host_cmd(host)
                } else {
                    peer::list_cmd(socket.as_deref().expect("clap requires socket or host"))
                };
                if let Err(e) = result {
                    eprintln!("peer list failed: {e:#}");
                    process::exit(1);
                }
                return;
            }
            PeerCommand::Attach {
                socket,
                host,
                name,
                surface_id,
                plain,
            } => {
                let result = if let Some(host) = host {
                    peer::attach_host_cmd(host, name.as_deref(), surface_id.as_deref(), *plain)
                } else {
                    peer::attach_cmd(
                        socket.as_deref().expect("clap requires socket or host"),
                        name.as_deref(),
                        surface_id.as_deref(),
                        *plain,
                    )
                };
                if let Err(e) = result {
                    eprintln!("peer attach failed: {e:#}");
                    process::exit(1);
                }
                return;
            }
            PeerCommand::SendKey {
                socket,
                host,
                name,
                surface_id,
                keys,
            } => {
                let result = if let Some(host) = host {
                    peer::send_key_host_cmd(host, name.as_deref(), surface_id.as_deref(), keys)
                } else {
                    peer::send_key_cmd(
                        socket.as_deref().expect("clap requires socket or host"),
                        name.as_deref(),
                        surface_id.as_deref(),
                        keys,
                    )
                };
                if let Err(e) = result {
                    eprintln!("peer send-key failed: {e:#}");
                    process::exit(1);
                }
                return;
            }
            PeerCommand::Snapshot {
                socket,
                host,
                name,
                surface_id,
            } => {
                let result = if let Some(host) = host {
                    peer::snapshot_host_cmd(host, name.as_deref(), surface_id.as_deref())
                } else {
                    peer::snapshot_cmd(
                        socket.as_deref().expect("clap requires socket or host"),
                        name.as_deref(),
                        surface_id.as_deref(),
                    )
                };
                if let Err(e) = result {
                    eprintln!("peer snapshot failed: {e:#}");
                    process::exit(1);
                }
                return;
            }
            PeerCommand::Bench {
                socket,
                mode,
                iterations,
                name,
                json,
            } => {
                if let Err(e) = peer::bench_cmd(socket, mode, *iterations, name.as_deref(), *json) {
                    eprintln!("peer bench failed: {e:#}");
                    process::exit(1);
                }
                return;
            }
        }
    }

    // Runbook commands operate on the current repository, not the app socket.
    // They must work before term-mesh is running so onboarding can bootstrap itself.
    if let Commands::Runbook(ref runbook_cmd) = cli.command {
        print_result(run_runbook_command(runbook_cmd));
        return;
    }

    if let Commands::Orchestrator(ref orchestrator_cmd) = cli.command {
        process::exit(orchestrator::run(orchestrator_cmd));
    }

    if matches!(
        cli.command,
        Commands::Project(_) | Commands::Pairing(_) | Commands::Sync(_) | Commands::Conflict(_)
    ) {
        let sock = detect_watch_socket().unwrap_or_else(|| {
            eprintln!("Error: DAEMON_UNAVAILABLE: no term-meshd socket found");
            process::exit(1);
        });
        print_result(run_project_sync_command(&sock, &cli.command));
        return;
    }

    // Disk reclamation talks to the same daemon but renders a table, so it
    // does not go through the generic project-sync passthrough above.
    if let Commands::Gc(group) = &cli.command {
        let sock = detect_watch_socket().unwrap_or_else(|| {
            eprintln!("Error: DAEMON_UNAVAILABLE: no term-meshd socket found");
            process::exit(1);
        });
        cmd_gc(&sock, &group.command);
        return;
    }

    // Doctor runs without a socket (it probes all sockets itself).
    if let Commands::Doctor { verbose, json } = &cli.command {
        cmd_doctor(*verbose, *json);
        return;
    }

    if let Commands::XmbBridge {
        timeout,
        leader_session,
    } = &cli.command
    {
        let sock = detect_daemon_socket()
            .or_else(detect_socket)
            .unwrap_or_else(|| {
                eprintln!("Error: no daemon socket found");
                process::exit(1);
            });
        run_xmb_bridge(&sock, *timeout, leader_session.as_deref());
        return;
    }

    if let Commands::XkBridge {
        timeout,
        leader_session,
    } = &cli.command
    {
        let sock = detect_daemon_socket()
            .or_else(detect_socket)
            .unwrap_or_else(|| {
                eprintln!("Error: no daemon socket found");
                process::exit(1);
            });
        run_xk_bridge(&sock, *timeout, leader_session.as_deref());
        return;
    }

    // Daemon commands talk directly to term-meshd, bypassing team/app socket
    // resolution — same reasoning as XmbBridge/XkBridge above.
    if let Commands::Daemon(ref daemon_cmd) = cli.command {
        let Some(daemon_command) = &daemon_cmd.command else {
            if daemon_cmd.interactive {
                cmd_daemon_interactive();
            }
            // Bare `daemon` still prints help and exits 2, the way a required
            // subcommand did before `-i` made the subcommand optional.
            eprintln!("{}", daemon_help_text());
            process::exit(2);
        };
        if daemon_cmd.interactive {
            eprintln!(
                "Error: -i/--interactive takes no subcommand.\n       \
                 Run `tm-agent daemon -i`, or `tm-agent daemon doctor -i`."
            );
            process::exit(2);
        }
        match daemon_command {
            DaemonCommand::ReplayCapacity { capacity, set } => {
                let sock = detect_daemon_socket()
                    .or_else(detect_socket)
                    .unwrap_or_else(|| {
                        eprintln!("Error: no daemon socket found");
                        process::exit(1);
                    });
                // The positional form and `--set` are mutually exclusive at
                // parse time, so either one alone is the requested capacity.
                let requested = capacity.as_deref().or(set.as_deref());
                cmd_daemon_replay_capacity(&sock, requested);
                return;
            }
            DaemonCommand::Replace { binary } => {
                let explicit = std::env::var_os("TERMMESH_DAEMON_SOCKET");
                let sock = replace_target_socket(explicit, || {
                    detect_daemon_socket().or_else(detect_socket)
                })
                .unwrap_or_else(|| {
                    eprintln!("Error: no daemon socket found");
                    process::exit(1);
                });
                cmd_daemon_replace(&sock, binary);
                return;
            }
            DaemonCommand::SurfaceMemory { json } => {
                let sock = detect_daemon_socket()
                    .or_else(detect_socket)
                    .unwrap_or_else(|| {
                        eprintln!("Error: no daemon socket found");
                        process::exit(1);
                    });
                cmd_daemon_surface_memory(&sock, *json);
                return;
            }
            DaemonCommand::Doctor { json, interactive } => {
                if *interactive {
                    cmd_daemon_interactive();
                }
                // Resolves its own sockets: finding the ones this CLI would
                // NOT have reached is half of what it checks.
                cmd_daemon_doctor(*json);
                return;
            }
            DaemonCommand::Reset {
                scope_arg,
                scope,
                apply,
            } => {
                let scope = scope_arg
                    .as_deref()
                    .or(scope.as_deref())
                    .unwrap_or("all")
                    .to_string();
                let scope = &scope;
                // With the daemon up, go through it: clearing the files alone
                // would be undone by its next save, which writes a full
                // in-memory snapshot. Without one, fall back to the files.
                let Some(sock) = detect_daemon_socket().or_else(detect_socket) else {
                    cmd_daemon_reset_offline(scope, *apply);
                };
                let result = match cmd_daemon_rpc(
                    &sock,
                    "peer.state.reset",
                    json!({ "scope": scope, "apply": apply }),
                ) {
                    Ok(result) => {
                        println!("{}", pretty(&result));
                        result
                    }
                    // A daemon older than this command answers this way. Say
                    // what to do instead of leaving a bare protocol error:
                    // clearing the files under a live daemon does nothing,
                    // because its next save writes the old snapshot back.
                    Err(msg) if msg.contains("unknown method") => {
                        eprintln!(
                            "Error: the running term-meshd does not know `peer.state.reset`.\n\
                             It predates this command, so upgrade and restart it — or stop it\n\
                             and run this again to clear the files directly."
                        );
                        process::exit(3);
                    }
                    Err(msg) => {
                        eprintln!("Error: {msg}");
                        process::exit(1);
                    }
                };
                if !apply {
                    let projects = result["projects"]["removed"]
                        .as_array()
                        .map(|r| r.len())
                        .unwrap_or(0);
                    let workspaces = result["workspaces_removed"]
                        .as_array()
                        .map(|r| r.len())
                        .unwrap_or(0);
                    if projects > 0 || workspaces > 0 {
                        println!(
                            "(dry-run — pass --apply to clear {projects} manifest(s) \
                             and {workspaces} workspace(s))"
                        );
                    }
                }
                return;
            }
            DaemonCommand::ProjectPresentations(cmd) => {
                let sock = detect_daemon_socket()
                    .or_else(detect_socket)
                    .unwrap_or_else(|| {
                        eprintln!("Error: no daemon socket found");
                        process::exit(1);
                    });
                match &cmd.command {
                    ProjectPresentationsCommand::List => {
                        cmd_daemon_rpc_print(&sock, "peer.project_presentations.list", json!({}));
                    }
                    ProjectPresentationsCommand::Prune {
                        project_id_args,
                        project_ids,
                        apply,
                        force,
                    } => {
                        // Positional ids and `--project-id` name the same set;
                        // both forms may appear in one invocation.
                        let mut ids = project_id_args.clone();
                        ids.extend(project_ids.iter().cloned());
                        let result = cmd_daemon_rpc_print(
                            &sock,
                            "peer.project_presentations.prune",
                            json!({ "project_ids": ids, "apply": apply, "force": force }),
                        );
                        if *force && result["forced"].as_bool() != Some(true) {
                            eprintln!("Error: the daemon does not support forced project pruning; update term-meshd");
                            process::exit(1);
                        }
                        if *force
                            && result["skipped"].as_array().is_some_and(|skipped| {
                                skipped.iter().any(|item| item["reason"] != "not_found")
                            })
                        {
                            eprintln!("Error: some projects could not be removed; inspect skipped and retry");
                            process::exit(1);
                        }
                        let removed = result["removed"].as_array().map(|r| r.len()).unwrap_or(0);
                        let workspaces = result["workspaces_removed"]
                            .as_array()
                            .map(|r| r.len())
                            .unwrap_or(0);
                        if !apply && removed > 0 {
                            if workspaces > 0 {
                                println!(
                                    "(dry-run — pass --apply to remove {removed} record(s) \
                                     and {workspaces} workspace(s) only they used)"
                                );
                            } else {
                                println!("(dry-run — pass --apply to remove {removed} record(s))");
                            }
                        }
                    }
                }
                return;
            }
        }
    }

    // `remote <on|off|status>` mutates the daemon's mobile exposure registry
    // (`remote.*` RPCs), so it resolves the daemon socket the same way `watch`
    // does: the app-injected TERMMESH_DAEMON_UNIX_PATH first, a daemon-typed
    // TERMMESH_SOCKET (daemon-spawned panes) next.
    // `file` always talks to this Mac's app: the app does the copy over SSH.
    if let Commands::File(ref file_cmd) = cli.command {
        run_file_command(&file_cmd.command);
        return;
    }

    if let Commands::Remote(ref remote_cmd) = cli.command {
        let sock = detect_watch_socket().unwrap_or_else(|| {
            eprintln!(
                "Error: no term-meshd socket found (set TERMMESH_DAEMON_SOCKET, \
                 TERMMESH_DAEMON_UNIX_PATH, or TERMMESH_SOCKET to the daemon socket)"
            );
            process::exit(1);
        });
        run_remote_command(&sock, cli.team.as_deref(), &remote_cmd.command);
        return;
    }

    // `watch <on|off|status>` controls the term-meshd (daemon) drift-watch
    // scheduler via the `watch.*` RPCs, so resolve the daemon socket directly
    // (falling back to the app socket). Bare `watch` (no subcommand) is the event
    // stream, handled in the main match below.
    if let Commands::Watch {
        action: Some(ref action),
        ..
    } = cli.command
    {
        let sock = detect_watch_socket().unwrap_or_else(|| {
            eprintln!(
                "Error: no term-meshd socket found (set TERMMESH_DAEMON_SOCKET, \
                 TERMMESH_DAEMON_UNIX_PATH, or TERMMESH_SOCKET to the daemon socket)"
            );
            process::exit(1);
        });
        run_watch_command(&sock, action);
        return;
    }

    // `leader turn route` writes a local append-only record; its only socket read
    // is best-effort evidence. It returns before socket resolution on purpose: the measurement is worthless
    // if a leader skips the call whenever the daemon happens to be down, and the
    // gap it measures would then read as "the leader chose not to classify".
    if let Commands::Leader(LeaderCommands::Turn(LeaderTurnCommands::Route {
        turn_id,
        route,
        task_shape,
        available_workers,
        risk_reason,
        wave_id,
        checkout_mode,
        ready_mutating_slices,
        ownership_disjoint,
        leader_lane_disjoint,
        concurrent_write_overlap,
        serial_integration,
        resource_health,
        no_dispatch_reason,
    })) = &cli.command
    {
        // An omitted --turn-id is filled from the hook's state stack. Falling
        // back to "unstated" rather than erroring keeps the call cheap enough
        // that a leader still makes it when no hook is wired — a route record
        // that joins nothing is worth more than a turn with no record at all.
        let resolved_turn_id = turn_id
            .clone()
            .or_else(turn_id_from_hook_state)
            .unwrap_or_else(|| "unstated".to_string());
        print_result(run_leader_turn_route_with_evidence(
            &resolve_team_name_with_source(cli.team.as_deref()),
            &resolved_turn_id,
            route,
            task_shape.as_deref(),
            *available_workers,
            risk_reason,
            wave_id.as_deref(),
            checkout_mode.as_deref(),
            *ready_mutating_slices,
            *ownership_disjoint,
            *leader_lane_disjoint,
            *concurrent_write_overlap,
            *serial_integration,
            resource_health.as_deref(),
            no_dispatch_reason.as_deref(),
        ));
        return;
    }

    // `leader turn health` is a read-only local report built from
    // `leader_participation_health`; it returns before socket resolution for
    // the same reason `leader turn route` does above — a peer's execution
    // host may have no daemon running at all.
    if let Commands::Leader(LeaderCommands::Turn(LeaderTurnCommands::Health { project, json })) =
        &cli.command
    {
        let result = turn_log_path().map(|log_path| leader_turn_health_report(&log_path, project));
        match &result {
            Ok(report) if !*json => println!("{}", format_leader_turn_health_line(report)),
            _ => print_result(result),
        }
        return;
    }

    if let Commands::Recipients { project, app } = &cli.command {
        if remote_leader_route().is_some() {
            print_result(Err(
                "recipient lookup requires a local host connection".into()
            ));
            return;
        }
        let team = project
            .is_none()
            .then(|| resolve_team_name(cli.team.as_deref()));
        let params = match (project, &team) {
            (Some(project_id), _) => json!({ "project_id": project_id }),
            (None, team) => json!({ "team_name": team }),
        };
        let lookup = |sock: Option<PathBuf>| {
            sock.ok_or_else(|| "recipient host socket not found".to_string())
                .and_then(|sock| rpc_call(&sock, "team.recipients", params.clone()))
        };
        let result = if *app {
            lookup(detect_socket())
        } else {
            recipients_falling_back_to_app(lookup(detect_daemon_socket()), team.as_deref(), || {
                lookup(detect_socket())
            })
        };
        print_result(result);
        return;
    }

    if let Commands::MeshReply {
        request_id,
        text,
        message_file,
    } = &cli.command
    {
        let response = match mesh_reply_text(text, message_file.as_deref()) {
            Ok(text) => send_mesh_reply(
                request_id,
                &text,
                &mesh_reply_agent_ids(|name| env::var(name).ok()),
            ),
            Err(reason) => mesh_failed(reason, Some(request_id)),
        };
        print_result(Ok(response));
        return;
    }

    let reply = mesh_reply_options(&cli.command);
    if let Some(response) = mesh_send_command(&cli.command, |selector, text, request_id| {
        send_mesh_message(
            selector,
            &resolve_team_name(cli.team.as_deref()),
            text,
            request_id,
            reply,
        )
    }) {
        print_result(Ok(response));
        return;
    }

    let sock = match detect_socket() {
        Some(s) => s,
        None => {
            eprintln!("Error: no socket found");
            process::exit(1);
        }
    };

    let team = request_team_name(&cli);
    let agent = env::var("TERMMESH_AGENT_NAME").unwrap_or_else(|_| "anonymous".into());

    if let Some(error) =
        remote_leader_lifecycle_rejection(remote_leader_route().is_some(), &cli.command)
    {
        eprintln!("Error: {error}");
        process::exit(1);
    }

    if reports_claude_inbox(&cli.command) {
        report_claude_inbox(&sock);
    }

    let result = match cli.command {
        Commands::ClaudeQuestion { .. } => unreachable!("handled before socket resolution"),
        Commands::ClaudeTeamNotice { .. } => unreachable!("handled before socket resolution"),
        // ── Agent-side commands ──────────────────────────────────
        Commands::Report { content } => run_report_command(
            &team,
            &agent,
            content.as_deref().unwrap_or("done"),
            |method, params| rpc_call(&sock, method, params),
        ),
        Commands::Ping {
            summary,
            auto,
            interval,
        }
        | Commands::Heartbeat {
            summary,
            auto,
            interval,
        } => {
            if auto {
                run_heartbeat_auto(&sock, &team, &agent, interval, summary.as_deref())
            } else {
                rpc_call(
                    &sock,
                    "team.agent.heartbeat",
                    json!({
                        "team_name": team,
                        "agent_name": agent,
                        "summary": summary.as_deref().unwrap_or("alive"),
                    }),
                )
            }
        }
        Commands::Msg(sub) => match sub {
            MsgCommands::Send { content, to } => {
                let mut params = json!({
                    "team_name": team,
                    "from": agent,
                    "content": content,
                    "type": "note",
                });
                if let Some(target) = to {
                    params["to"] = json!(target);
                }
                rpc_call(&sock, "team.message.post", params)
            }
            MsgCommands::List {
                from_agent,
                to,
                limit,
            } => {
                let mut params = json!({ "team_name": team });
                if let Some(f) = from_agent {
                    params["from"] = json!(f);
                }
                if let Some(t) = to {
                    params["to"] = json!(t);
                }
                if let Some(l) = limit {
                    params["limit"] = json!(l);
                }
                rpc_call(&sock, "team.message.list", params)
            }
            MsgCommands::Clear => {
                rpc_call(&sock, "team.message.clear", json!({ "team_name": team }))
            }
        },
        Commands::Leader(sub) => match sub {
            LeaderCommands::Request(action) => match action {
                LeaderRequestCommands::List { include_completed } => rpc_call(
                    &sock,
                    "team.leader.request.list",
                    json!({
                        "team_name": team,
                        "include_completed": include_completed,
                        "leader_request_token": env::var("TERMMESH_LEADER_REQUEST_TOKEN").unwrap_or_default(),
                    }),
                ),
                LeaderRequestCommands::Take { request_id } => rpc_call(
                    &sock,
                    "team.leader.request.take",
                    json!({
                        "team_name": team,
                        "request_id": request_id,
                        "leader_request_token": env::var("TERMMESH_LEADER_REQUEST_TOKEN").unwrap_or_default(),
                    }),
                )
                .and_then(verify_leader_request_response),
                LeaderRequestCommands::Complete { request_id } => rpc_call(
                    &sock,
                    "team.leader.request.complete",
                    json!({
                        "team_name": team,
                        "request_id": request_id,
                        "leader_request_token": env::var("TERMMESH_LEADER_REQUEST_TOKEN").unwrap_or_default(),
                    }),
                ),
                LeaderRequestCommands::Configure { level } => rpc_call(
                    &sock,
                    "team.delegation.configure",
                    json!({
                        "team_name": team,
                        "level": level,
                        "leader_request_token": env::var("TERMMESH_LEADER_REQUEST_TOKEN").unwrap_or_default(),
                    }),
                ),
            },
            LeaderCommands::Turn(_) => {
                unreachable!("leader turn commands return before detect_socket()")
            }
        },
        Commands::Context(sub) => match sub {
            ContextCommands::Set { key, value } => {
                let agent = agent.clone();
                rpc_call(
                    &sock,
                    "team.context.set",
                    json!({
                        "team_name": team, "key": key, "value": value, "set_by": agent,
                    }),
                )
            }
            ContextCommands::Get { key } => rpc_call(
                &sock,
                "team.context.get",
                json!({ "team_name": team, "key": key }),
            ),
            ContextCommands::List => {
                rpc_call(&sock, "team.context.list", json!({ "team_name": team }))
            }
        },
        Commands::Template(sub) => match sub {
            TemplateCommands::List => {
                let templates = list_all_templates();
                if templates.is_empty() {
                    println!("No templates found.");
                } else {
                    println!("{:<20} {}", "NAME", "SOURCE");
                    println!("{}", "-".repeat(50));
                    for (name, source) in &templates {
                        println!("{:<20} {}", name, source);
                    }
                }
                return;
            }
            TemplateCommands::Show { name } => match load_template(&name) {
                Ok(t) => {
                    println!("name:     {}", t.name);
                    println!("title:    {}", t.title);
                    if let Some(d) = &t.description {
                        println!("desc:\n  {}", d.replace('\n', "\n  "));
                    }
                    if let Some(p) = t.priority {
                        println!("priority: {p}");
                    }
                    if let Some(a) = &t.assign {
                        println!("assign:   {a}");
                    }
                    return;
                }
                Err(e) => {
                    eprintln!("Error: {e}");
                    process::exit(1);
                }
            },
        },
        Commands::Task(sub) => {
            match sub {
                TaskCommands::Start { task_id } => rpc_call(
                    &sock,
                    "team.task.update",
                    json!({
                        "team_name": team, "task_id": task_id, "status": "in_progress",
                    }),
                ),
                TaskCommands::Done { task_id, result } => {
                    let result_text = result.as_deref().unwrap_or("done");
                    let owner = worker_task_owner_from_env();
                    // The app refuses a worker's done for a task it no longer owns,
                    // but <task>.md is written before that answer, so check first.
                    if let Some((name, instance)) = &owner {
                        if let Err(error) = reply_agent_instance_id(
                            &sock,
                            &team,
                            name,
                            instance.as_deref(),
                            Some(&task_id),
                        ) {
                            let code = match error {
                                ReplyInstanceError::NotOwner(_) => "task_identity_mismatch",
                                ReplyInstanceError::Lookup(_) => "task_lookup_failed",
                            };
                            eprintln!(
                                "{}",
                                json!({"ok": false, "error": {"code": code, "message": error.to_string()}})
                            );
                            process::exit(1);
                        }
                    }
                    // Write full result to file, send truncated summary via socket
                    let result_path =
                        write_result_file(&team, &format!("{task_id}.md"), result_text).ok();
                    let summary = truncate_summary(result_text, 1500);
                    let mut params = json!({
                        "team_name": team, "task_id": task_id,
                        "result": summary,
                    });
                    if let Some(ref path) = result_path {
                        params["result_path"] = json!(path.to_string_lossy());
                    }
                    add_worker_task_owner(&mut params, owner.as_ref());
                    rpc_call(&sock, "team.task.done", params)
                }
                TaskCommands::Block { task_id, reason } => rpc_call(
                    &sock,
                    "team.task.block",
                    json!({
                        "team_name": team, "task_id": task_id,
                        "blocked_reason": reason.as_deref().unwrap_or("blocked"),
                    }),
                ),
                TaskCommands::Create {
                    title,
                    assign,
                    desc,
                    priority,
                    accept,
                    deps,
                    template,
                    var,
                    worktree,
                    from_ref: _,
                } => {
                    // Resolve template (if provided), CLI args take precedence over template values
                    let (tmpl_title, tmpl_desc, tmpl_assign, tmpl_priority) =
                        if let Some(ref tname) = template {
                            match load_template(tname) {
                                Ok(t) => {
                                    let t = t.substitute(&var);
                                    (Some(t.title), t.description, t.assign, t.priority)
                                }
                                Err(e) => {
                                    eprintln!("Error loading template '{tname}': {e}");
                                    std::process::exit(1);
                                }
                            }
                        } else {
                            (None, None, None, None)
                        };

                    let final_title = title.or(tmpl_title).unwrap_or_else(|| {
                        eprintln!(
                            "Error: title required (provide as positional arg or via --template)"
                        );
                        std::process::exit(1);
                    });
                    let final_desc = desc.or(tmpl_desc);
                    let final_assign = assign.or(tmpl_assign);
                    let final_priority = priority.or(tmpl_priority);

                    let mut params = json!({ "team_name": team, "title": final_title });
                    params["worktree_policy"] = json!(worktree_policy_name(worktree));
                    if let Some(a) = final_assign {
                        params["assignee"] = json!(a);
                    }
                    if let Some(d) = final_desc {
                        params["description"] = json!(d);
                    }
                    if let Some(p) = final_priority {
                        params["priority"] = json!(p);
                    }
                    if !accept.is_empty() {
                        params["acceptance_criteria"] = json!(accept);
                    }
                    if !deps.is_empty() {
                        params["depends_on"] = json!(deps);
                    }
                    rpc_call(&sock, "team.task.create", params)
                }
                TaskCommands::Get { id } => rpc_call(
                    &sock,
                    "team.task.get",
                    json!({
                        "team_name": team, "task_id": id,
                    }),
                ).map(|value| { append_rcollect(&team, "task_get", &value); value }),
                TaskCommands::List {
                    json: as_json,
                    assignee,
                    status,
                    active,
                } => {
                    let mut params = json!({ "team_name": team });
                    if let Some(a) = assignee.as_ref() {
                        params["assignee"] = json!(a);
                    }
                    if let Some(s) = status.as_ref() {
                        params["status"] = json!(s);
                    }
                    let result = rpc_call(&sock, "team.task.list", params);
                    match result {
                        Ok(mut v) => {
                            if active {
                                if let Some(arr) = v["result"]["tasks"].as_array_mut() {
                                    arr.retain(|t| {
                                        let st = t["status"].as_str().unwrap_or("");
                                        let stale = t["is_stale"].as_bool().unwrap_or(false);
                                        !stale && (st == "assigned" || st == "in_progress")
                                    });
                                }
                            }
                            if as_json || !stdout_is_tty() {
                                println!("{}", pretty(&v));
                            } else {
                                println!("{}", format_task_list_pretty(&v));
                            }
                            return;
                        }
                        Err(e) => {
                            eprintln!("Error: {e}");
                            process::exit(1);
                        }
                    }
                }
                TaskCommands::Metrics { request_id } => {
                    // Reads the leader-request store, so it carries the same
                    // capability the leader-request commands do.
                    let mut params = json!({
                        "team_name": team,
                        "leader_request_token":
                            env::var("TERMMESH_LEADER_REQUEST_TOKEN").unwrap_or_default(),
                    });
                    if let Some(request_id) = request_id {
                        params["request_id"] = json!(request_id);
                    }
                    rpc_call(&sock, "team.task.metrics", params)
                }
                TaskCommands::Current { json: as_json } => {
                    let task_resp = rpc_call(
                        &sock,
                        "team.task.list",
                        json!({ "team_name": team, "assignee": &agent }),
                    );
                    match task_resp {
                        Ok(v) => {
                            let tasks =
                                v["result"]["tasks"].as_array().cloned().unwrap_or_default();
                            let mut candidates: Vec<&Value> = tasks
                                .iter()
                                .filter(|t| {
                                    matches!(
                                        t["status"].as_str().unwrap_or(""),
                                        "in_progress" | "assigned"
                                    )
                                })
                                .collect();
                            candidates.sort_by(|a, b| {
                                let sa = a["is_stale"].as_bool().unwrap_or(false);
                                let sb = b["is_stale"].as_bool().unwrap_or(false);
                                let ia = a["status"].as_str() == Some("in_progress");
                                let ib = b["status"].as_str() == Some("in_progress");
                                let ca = a["created_at"].as_str().unwrap_or("");
                                let cb = b["created_at"].as_str().unwrap_or("");
                                sa.cmp(&sb)
                                    .then_with(|| ib.cmp(&ia))
                                    .then_with(|| cb.cmp(ca))
                            });
                            match candidates.first() {
                                Some(t) => {
                                    if as_json {
                                        println!("{}", pretty(t));
                                    } else {
                                        println!("{}", format_task_oneline(t));
                                    }
                                    return;
                                }
                                None => {
                                    eprintln!("no active task");
                                    process::exit(1);
                                }
                            }
                        }
                        Err(e) => {
                            eprintln!("Error: {e}");
                            process::exit(1);
                        }
                    }
                }
                TaskCommands::Update { id, status, result } => {
                    let mut params = json!({
                        "team_name": team, "task_id": id, "status": status,
                    });
                    if let Some(r) = result {
                        params["result"] = json!(r);
                    }
                    rpc_call(&sock, "team.task.update", params)
                }
                TaskCommands::Review { id, summary } => rpc_call(
                    &sock,
                    "team.task.review",
                    json!({
                        "team_name": team, "task_id": id,
                        "summary": summary.as_deref().unwrap_or(""),
                    }),
                ),
                TaskCommands::Reassign {
                    id,
                    agent: ref target,
                } => rpc_call(
                    &sock,
                    "team.task.reassign",
                    json!({
                        "team_name": team, "task_id": id, "assignee": target,
                    }),
                ),
                TaskCommands::Unblock { id, correction } => rpc_call(
                    &sock,
                    "team.task.unblock",
                    task_unblock_params(&team, &id, correction.as_deref()),
                ),
                TaskCommands::FixAttempt { task_id } => {
                    match rpc_call(
                        &sock,
                        "team.task.fix_attempt",
                        json!({
                            "team_name": team, "task_id": task_id,
                        }),
                    ) {
                        Ok(ref v) => {
                            let result = &v["result"];
                            let count = result["fix_count"].as_u64().unwrap_or(0);
                            let budget = result["fix_budget"].as_u64().unwrap_or(0);
                            let blocked = result["blocked"].as_bool().unwrap_or(false);
                            if blocked {
                                eprintln!(
                                    "⚠️  Fix budget exhausted ({}/{}). Task auto-blocked.",
                                    count, budget
                                );
                            } else {
                                eprintln!("Fix attempt {}/{} recorded.", count, budget);
                            }
                            Ok(v.clone())
                        }
                        Err(e) => {
                            // If server doesn't support fix_attempt yet, warn but don't fail
                            eprintln!("Warning: fix_attempt RPC not available ({}). Continuing without budget tracking.", e);
                            Ok(
                                json!({"ok": true, "result": {"fix_count": 0, "fix_budget": 0, "blocked": false}}),
                            )
                        }
                    }
                }
                TaskCommands::Split { id, title, assign } => {
                    let mut params = json!({
                        "team_name": team, "task_id": id, "title": title,
                    });
                    if let Some(a) = assign {
                        params["assignee"] = json!(a);
                    }
                    rpc_call(&sock, "team.task.split", params)
                }
                TaskCommands::FinishWorktree {
                    task_id,
                    to,
                    cleanup,
                    push,
                } => run_task_finish_worktree(&sock, &team, &task_id, &to, cleanup, push),
                TaskCommands::Clear => {
                    rpc_call(&sock, "team.task.clear", json!({ "team_name": team }))
                }
            }
        }
        // ── Legacy hyphenated aliases ────────────────────────────────
        Commands::TaskGet { id } => rpc_call(
            &sock,
            "team.task.get",
            json!({
                "team_name": team, "task_id": id,
            }),
        ).map(|value| { append_rcollect(&team, "task_get", &value); value }),
        Commands::TaskStart { task_id } => rpc_call(
            &sock,
            "team.task.update",
            json!({
                "team_name": team, "task_id": task_id, "status": "in_progress",
            }),
        ),
        Commands::TaskDone { task_id, result } => {
            let mut params = json!({
                "team_name": team, "task_id": task_id,
                "result": result.as_deref().unwrap_or("done"),
            });
            add_worker_task_owner(&mut params, worker_task_owner_from_env().as_ref());
            rpc_call(&sock, "team.task.done", params)
        }
        Commands::TaskBlock { task_id, reason } => rpc_call(
            &sock,
            "team.task.block",
            json!({
                "team_name": team, "task_id": task_id,
                "blocked_reason": reason.as_deref().unwrap_or("blocked"),
            }),
        ),
        Commands::TaskList | Commands::Tasks => {
            rpc_call(&sock, "team.task.list", json!({ "team_name": team }))
        }
        Commands::TaskCreate2 {
            title,
            assign,
            desc,
            priority,
            accept,
            deps,
            worktree,
            from_ref: _,
        } => {
            let mut params = json!({ "team_name": team, "title": title });
            params["worktree_policy"] = json!(worktree_policy_name(worktree));
            if let Some(a) = assign {
                params["assignee"] = json!(a);
            }
            if let Some(d) = desc {
                params["description"] = json!(d);
            }
            if let Some(p) = priority {
                params["priority"] = json!(p);
            }
            if !accept.is_empty() {
                params["acceptance_criteria"] = json!(accept);
            }
            if !deps.is_empty() {
                params["depends_on"] = json!(deps);
            }
            rpc_call(&sock, "team.task.create", params)
        }
        Commands::TaskUpdate2 { id, status, result } => {
            let mut params = json!({
                "team_name": team, "task_id": id, "status": status,
            });
            if let Some(r) = result {
                params["result"] = json!(r);
            }
            rpc_call(&sock, "team.task.update", params)
        }
        Commands::TaskReview2 { id, summary } => rpc_call(
            &sock,
            "team.task.review",
            json!({
                "team_name": team, "task_id": id,
                "summary": summary.as_deref().unwrap_or(""),
            }),
        ),
        Commands::TaskReassign2 {
            id,
            agent: ref target,
        } => rpc_call(
            &sock,
            "team.task.reassign",
            json!({
                "team_name": team, "task_id": id, "assignee": target,
            }),
        ),
        Commands::TaskUnblock2 { id, correction } => rpc_call(
            &sock,
            "team.task.unblock",
            task_unblock_params(&team, &id, correction.as_deref()),
        ),
        Commands::TaskClear2 => rpc_call(&sock, "team.task.clear", json!({ "team_name": team })),
        Commands::Peer(_) => unreachable!("peer commands exit before detect_socket()"),
        Commands::Ls { .. } => unreachable!("ls exits before detect_socket()"),
        Commands::Runbook(_) => unreachable!("runbook commands exit before detect_socket()"),
        Commands::Doctor { .. } => unreachable!("doctor command exits before detect_socket()"),
        Commands::Daemon(_) => unreachable!("daemon command exits before detect_socket()"),
        Commands::Remote(_) => unreachable!("remote command exits before detect_socket()"),
        Commands::File(_) => unreachable!("file command exits before detect_socket()"),
        Commands::Recipients { .. } => unreachable!("recipient lookup exits before team dispatch"),
        Commands::MeshReply { .. } => unreachable!("mesh reply exits before team dispatch"),
        Commands::Status => {
            // Inject version info into the team.status response JSON
            let mut status = rpc_call(&sock, "team.status", json!({ "team_name": team }))
                .unwrap_or_else(|e| {
                    // If the error string is itself a JSON object (e.g. no_app structured error),
                    // use it directly as the "error" field to preserve code + message.
                    let err =
                        serde_json::from_str::<Value>(&e).unwrap_or_else(|_| json!({"message": e}));
                    json!({"ok": false, "error": err})
                });
            if team::app_team_not_found(&status) {
                if let Some(headless) = team_headless_daemon_socket()
                    .and_then(|daemon_sock| {
                        rpc_call_timeout(&daemon_sock, "headless.list", json!({}), 5).ok()
                    })
                    .and_then(|list| team::headless_team_status(&team, &list))
                {
                    status = headless;
                }
            }

            // Compact version check: "app_sha:cli_sha" + match flag
            let version_info = if let Ok(info) = rpc_call(&sock, "system.info", json!({})) {
                let app_sha = info["result"]["git_sha"].as_str().unwrap_or("?");
                let matched = if app_sha == "?" || app_sha.is_empty() {
                    Value::Null // app version unknown — can't determine match
                } else {
                    Value::Bool(app_sha == GIT_SHA)
                };
                json!({ "app": app_sha, "cli": GIT_SHA, "ok": matched })
            } else {
                json!({ "cli": GIT_SHA, "ok": null })
            };

            // Merge version into result (or top-level for error responses)
            if let Some(result) = status.get_mut("result") {
                result["version"] = version_info;
            } else {
                status["version"] = version_info;
            }
            Ok(status)
        }
        Commands::Inbox { json: as_json } => {
            let result = rpc_call(
                &sock,
                "team.inbox",
                json!({ "team_name": team, "agent_name": agent }),
            );
            match result {
                Ok(v) => {
                    if as_json || !stdout_is_tty() {
                        println!("{}", pretty(&v));
                    } else {
                        println!("{}", format_inbox_pretty(&v));
                    }
                    return;
                }
                Err(e) => {
                    eprintln!("Error: {e}");
                    process::exit(1);
                }
            }
        }
        Commands::Batch { commands } => {
            let payloads = match parse_batch_commands(&commands, &team) {
                Ok(p) => p,
                Err(e) => {
                    eprintln!("Error: {e}");
                    process::exit(1);
                }
            };
            let results = if remote_leader_route().is_some() {
                rpc_batch_per_call(&payloads, |method, params| rpc_call(&sock, method, params))
            } else {
                rpc_batch(&sock, &payloads)
            };
            match results {
                Ok(results) => {
                    for r in &results {
                        println!("{}", serde_json::to_string(r).unwrap_or_default());
                    }
                    return;
                }
                Err(e) => {
                    eprintln!("Error: {e}");
                    process::exit(1);
                }
            }
        }
        Commands::Raw { payload } => {
            if let Err(e) = serde_json::from_str::<Value>(&payload) {
                eprintln!("Invalid JSON: {e}");
                process::exit(1);
            }
            if remote_leader_route().is_some() {
                match run_raw_routed(&sock, &payload) {
                    Ok(value) => {
                        println!("{}", serde_json::to_string(&value).unwrap_or_default());
                        if rpc_response_failed(&value) {
                            process::exit(1);
                        }
                        return;
                    }
                    Err(e) => {
                        eprintln!("Error: {e}");
                        process::exit(1);
                    }
                }
            }
            let stream = UnixStream::connect(&sock).map_err(|e| format!("connect: {e}"));
            match stream {
                Ok(stream) => {
                    stream.set_read_timeout(Some(Duration::from_secs(2))).ok();
                    let mut writer = stream
                        .try_clone()
                        .map_err(|e| format!("clone: {e}"))
                        .unwrap_or_else(|e| {
                            eprintln!("Error: {e}");
                            process::exit(1);
                        });
                    if let Err(e) = writer
                        .write_all(payload.as_bytes())
                        .and_then(|_| writer.write_all(b"\n"))
                        .and_then(|_| writer.flush())
                    {
                        eprintln!("Error: write: {e}");
                        process::exit(1);
                    }
                    let mut reader = BufReader::new(&stream);
                    let mut line = String::new();
                    reader.read_line(&mut line).ok();
                    print!("{line}");
                    if serde_json::from_str::<Value>(&line)
                        .is_ok_and(|response| rpc_response_failed(&response))
                    {
                        process::exit(1);
                    }
                    return;
                }
                Err(e) => {
                    eprintln!("Error: {e}");
                    process::exit(1);
                }
            }
        }

        // ── Simple RPC wrappers ─────────────────────────────────
        Commands::Destroy => {
            eprintln!("Destroying team '{team}'...");
            cleanup_old_results(&team);
            // Also destroy headless team if it exists
            let headless = team_headless_daemon_socket().map(|daemon_sock| {
                rpc_call_timeout(
                    &daemon_sock,
                    "headless.destroy_team",
                    json!({ "team_name": team }),
                    5,
                )
            });
            let app = rpc_call(&sock, "team.destroy", json!({ "team_name": team }));
            team::destroy_outcome(&team, headless, app)
        }
        Commands::List => {
            if remote_leader_route().is_some() {
                // `team.list` is deliberately forbidden by the scoped leader
                // protocol because it would reveal every team on the owning
                // machine. Give the leader useful list semantics by reading
                // its one granted team and wrapping that row as a one-item
                // roster instead of falling through to the peer host's local
                // app (which is what caused the split-brain incident).
                rpc_call(&sock, "team.status", json!({ "team_name": team }))
                    .map(scoped_team_list_from_status)
            } else {
                rpc_call(&sock, "team.list", json!({}))
            }
        }
        Commands::Read {
            agent: ref agent_name,
            agent_instance_id,
            lines,
        } => {
            // Check if agent is headless — route to daemon socket
            if let Some(daemon_sock) = team_headless_daemon_socket() {
                if let Some(agent_id) = is_headless_agent(&daemon_sock, &team, agent_name) {
                    print_result(rpc_call(
                        &daemon_sock,
                        "headless.read",
                        json!({
                            "agent_id": agent_id,
                            "lines": lines,
                        }),
                    ));
                    return;
                }
            }
            rpc_call(
                &sock,
                "team.read",
                json!({
                    "team_name": team, "agent_name": agent_name, "lines": lines,
                    "agent_instance_id": agent_instance_id,
                }),
            ).map(|value| { append_rcollect(&team, "read", &value); value })
        }
        Commands::Collect {
            lines,
            headers,
            summary,
        } => {
            if headers || summary {
                rpc_call(&sock, "team.result.collect", json!({ "team_name": team }))
                    .map(|resp| { append_rcollect(&team, "collect", &resp); compact_result_collect_response(resp, summary) })
            } else {
                rpc_call(
                    &sock,
                    "team.collect",
                    json!({
                        "team_name": team, "lines": lines,
                    }),
                ).map(|value| { append_rcollect(&team, "collect", &value); value })
            }
        }
        Commands::Reports { headers, summary } => {
            rpc_call(&sock, "team.result.collect", json!({ "team_name": team })).map(|resp| {
                append_rcollect(&team, "reports", &resp);
                if headers || summary {
                    compact_result_collect_response(resp, summary)
                } else {
                    resp
                }
            })
        }
        Commands::ResultStatus => {
            rpc_call(&sock, "team.result.status", json!({ "team_name": team }))
        }
        Commands::ResultCollect { headers, summary } => {
            rpc_call(&sock, "team.result.collect", json!({ "team_name": team })).map(|resp| {
                if headers || summary {
                    compact_result_collect_response(resp, summary)
                } else {
                    resp
                }
            })
        }
        // ── Orchestration commands ──────────────────────────────
        Commands::Create {
            count,
            claude_leader,
            model,
            leader_model,
            effort,
            leader_effort,
            kiro,
            codex,
            gemini,
            adopt,
            preset,
            roles,
            headless,
            resume_session,
            spec,
            no_auto_watch,
            auto_recycle,
            auto_recycle_per_agent,
        } => {
            // Resolve --spec (literal text or @path) once for both paths.
            let watcher_spec = match resolve_watcher_spec(spec.as_deref()) {
                Ok(s) => s,
                Err(e) => {
                    eprintln!("Error: {e}");
                    process::exit(1);
                }
            };
            if headless {
                run_create_headless(
                    &sock,
                    &team,
                    count.unwrap_or(2),
                    &model,
                    effort.as_deref(),
                    leader_effort.as_deref(),
                    roles.as_deref(),
                    watcher_spec.as_deref(),
                    no_auto_watch,
                    auto_recycle,
                );
            } else {
                run_create(
                    &sock,
                    &team,
                    count.unwrap_or(2),
                    claude_leader,
                    &model,
                    leader_model.as_deref(),
                    effort.as_deref(),
                    leader_effort.as_deref(),
                    &kiro,
                    &codex,
                    &gemini,
                    adopt,
                    preset.as_deref(),
                    roles.as_deref(),
                    resume_session,
                    watcher_spec.as_deref(),
                    no_auto_watch,
                    auto_recycle,
                    auto_recycle_per_agent.as_deref(),
                );
            }
            return;
        }
        Commands::Add {
            agent_type,
            name,
            model,
            cli,
            effort,
            no_auto_watch,
            auto_recycle,
            host,
            dir,
            warmup,
            warmup_timeout,
        } => {
            let agent_name = name.unwrap_or_else(|| agent_type.clone());
            let model = model.unwrap_or_else(|| default_model_for_cli(&cli).to_string());

            // Try headless path first
            if let Some(daemon_sock) = team_headless_daemon_socket() {
                // Check if the team exists as a headless team
                if let Ok(resp) = rpc_call(&daemon_sock, "headless.list_teams", json!({})) {
                    let is_headless = resp["result"]
                        .as_array()
                        .map(|teams| teams.iter().any(|t| t["name"].as_str() == Some(&team)))
                        .unwrap_or(false);
                    if is_headless {
                        run_add_headless(
                            &sock,
                            &daemon_sock,
                            &team,
                            &agent_name,
                            &agent_type,
                            &model,
                            &cli,
                            effort.as_deref(),
                            no_auto_watch,
                            auto_recycle,
                        );
                        if warmup {
                            run_warmup(&sock, &team, Some(&agent_name), warmup_timeout);
                        }
                        return;
                    }
                }
            }

            // GUI team: route to team.add_agent RPC
            let gui_team = resolve_workspace_team_name().unwrap_or_else(|_| team.clone());
            run_add_gui(
                &sock,
                &gui_team,
                &agent_type,
                &agent_name,
                &model,
                &cli,
                effort.as_deref(),
                no_auto_watch,
                auto_recycle,
                host.as_deref(),
                dir.as_deref(),
            );
            if warmup {
                run_warmup(&sock, &gui_team, Some(&agent_name), warmup_timeout);
            }
            return;
        }
        Commands::Attach {
            agent_type,
            name,
            model,
            cli,
        } => {
            let agent_name = name.unwrap_or_else(|| agent_type.clone());
            if let Err(e) = validate_agent_name(&agent_name) {
                eprintln!("Error: {}", e);
                process::exit(1);
            }
            run_attach(&sock, &agent_type, &agent_name, &model, &cli);
            return;
        }
        Commands::Detach {
            agent_name,
            panel,
            agent_instance_id,
        } => {
            if let Err(e) = validate_agent_name(&agent_name) {
                eprintln!("Error: {}", e);
                process::exit(1);
            }
            run_detach(
                &sock,
                &agent_name,
                panel.as_deref(),
                agent_instance_id.as_deref(),
            );
            return;
        }
        Commands::Remove {
            agent_name,
            force,
            panel,
            agent_instance_id,
        } => {
            if let Err(e) = validate_agent_name(&agent_name) {
                eprintln!("Error: {}", e);
                process::exit(1);
            }
            let gui_team = resolve_workspace_team_name().unwrap_or_else(|_| team.clone());
            run_remove_gui(
                &sock,
                &gui_team,
                &agent_name,
                force,
                panel.as_deref(),
                agent_instance_id.as_deref(),
            );
            return;
        }
        Commands::Preset(sub) => match sub {
            PresetCommands::List => {
                match rpc_call(&sock, "team.preset.list", json!({})) {
                    Ok(resp) => {
                        if let Some(presets) = resp["result"]["presets"].as_array() {
                            println!(
                                "{:<18} {:<10} {:<24} {:<8} {}",
                                "ID", "Kind", "Name", "Agents", "Description"
                            );
                            println!("{}", "-".repeat(92));
                            for p in presets {
                                let id = p["id"].as_str().unwrap_or("");
                                let kind = p["type"].as_str().unwrap_or("smart");
                                let name = p["name"].as_str().unwrap_or("");
                                let desc = p["description"].as_str().unwrap_or("");
                                let agent_count =
                                    p["agents"].as_array().map(|a| a.len()).unwrap_or(0);
                                println!(
                                    "{:<18} {:<10} {:<24} {:<8} {}",
                                    id, kind, name, agent_count, desc
                                );
                            }
                        } else {
                            println!("{}", pretty(&resp));
                        }
                    }
                    Err(e) => {
                        eprintln!("Error: {e}");
                        process::exit(1);
                    }
                }
                return;
            }
        },
        Commands::Stop { agent, all } => {
            if all || agent.is_none() {
                // Interrupt all agents in the team
                print_result(rpc_call(
                    &sock,
                    "team.interrupt_all",
                    json!({
                        "team_name": team,
                    }),
                ));
            } else if let Some(ref target) = agent {
                // Interrupt a specific agent
                print_result(rpc_call(
                    &sock,
                    "team.interrupt",
                    json!({
                        "team_name": team, "agent_name": target,
                    }),
                ));
            }
            return;
        }
        Commands::Restart {
            agent: ref target,
            hard,
        } => {
            if hard {
                eprintln!(
                    "hard restart: closing pane and respawning. scrollback will be lost; panelId changes."
                );
            } else {
                eprintln!(
                    "soft restart: types the launch command after Ctrl-C. Stuck CLIs are NOT recovered. Use --hard for true panel respawn."
                );
            }
            let result = rpc_call(
                &sock,
                "team.restart",
                json!({
                    "team_name": team,
                    "agent_name": target,
                    "mode": if hard { "hard" } else { "soft" },
                }),
            );
            if let Ok(ref r) = result {
                if r["ok"].as_bool().unwrap_or(false) {
                    eprintln!("restart issued for {target}");
                }
            }
            print_result(result);
            return;
        }
        Commands::Recycle {
            agent: ref target,
            force,
        } => {
            run_recycle(&sock, &team, target, force);
            return;
        }
        Commands::Send {
            agent: ref target,
            text,
            no_report,
            expect_reply,
            reply_timeout,
            task,
            panel,
            agent_instance_id,
            join_turn,
            mesh: _,
            mesh_name: _,
            request_id: _,
            no_reply: _,
            reply_ttl: _,
        } => {
            if expect_reply && reply_timeout == 0 {
                print_result(Err("--reply-timeout must be at least 1 second".to_string()));
                return;
            }
            let (followup_text, followup_instance_id) = match task.as_deref() {
                Some(task_id) => match resolve_task_followup(
                    &sock,
                    &team,
                    target,
                    task_id,
                    panel.as_deref(),
                    agent_instance_id.as_deref(),
                    &text,
                ) {
                    Ok((followup_text, instance_id)) => (Some(followup_text), instance_id),
                    Err(error) => {
                        print_result(Err(error));
                        return;
                    }
                },
                None => (None, None),
            };
            let reply_instance_id = if expect_reply {
                match exact_command_agent_instance_id(
                    &sock,
                    &team,
                    target,
                    panel.as_deref(),
                    agent_instance_id.as_deref(),
                ) {
                    Ok(instance_id) => Some(instance_id),
                    Err(error) => {
                        print_result(Err(error));
                        return;
                    }
                }
            } else {
                None
            };
            let reply_deadline =
                expect_reply.then(|| Instant::now() + Duration::from_secs(reply_timeout));
            let reply_correlation = if expect_reply {
                match new_correlation_token() {
                    Ok(token) => Some(token),
                    Err(error) => {
                        print_result(Err(error));
                        return;
                    }
                }
            } else {
                None
            };
            let text = if let Some(correlation_id) = reply_correlation.as_deref() {
                match append_correlated_reply_instruction(
                    &text,
                    correlation_id,
                    reply_instance_id
                        .as_deref()
                        .expect("expect-reply resolves an instance"),
                ) {
                    Ok(text) => text,
                    Err(error) => {
                        print_result(Err(error));
                        return;
                    }
                }
            } else if let Some(followup_text) = followup_text {
                followup_text
            } else {
                append_report_suffix(&text, no_report)
            };
            if let (Some(correlation_id), Some(instance_id)) =
                (reply_correlation.as_deref(), reply_instance_id.as_deref())
            {
                if let Err(error) = register_correlation_mailbox(
                    &sock,
                    &team,
                    correlation_id,
                    target,
                    instance_id,
                    reply_timeout,
                    reply_deadline
                        .expect("expect-reply establishes a deadline")
                        .saturating_duration_since(Instant::now()),
                ) {
                    print_result(Err(error));
                    return;
                }
                if reply_deadline
                    .expect("expect-reply establishes a deadline")
                    .saturating_duration_since(Instant::now())
                    .is_zero()
                {
                    cancel_correlation_mailbox(&sock, &team, correlation_id);
                    print_result(Err(format!(
                        "timed out before sending correlated request to {target}"
                    )));
                    return;
                }
            }
            // Check if agent is headless — route to daemon socket. An
            // explicit --panel/--agent-instance-id names a GUI pane, so it
            // must reach the GUI resolution path below rather than being
            // silently dropped by the headless route.
            let headless_probe = headless_probe_for_send(
                panel.is_some() || agent_instance_id.is_some(),
                task.is_some(),
                followup_instance_id.as_deref(),
            );
            if headless_probe != HeadlessProbe::Skip {
                if let Some(daemon_sock) = team_headless_daemon_socket() {
                    if let Some(agent_id) = is_headless_agent(&daemon_sock, &team, target) {
                        if headless_probe == HeadlessProbe::RejectIfHeadless {
                            print_result(Err(format!(
                                "--task cannot be verified against headless agent {target}: headless.send addresses by name and the task records no instance"
                            )));
                            return;
                        }
                        let delivery = successful_rpc_envelope(rpc_call(
                            &daemon_sock,
                            "headless.send",
                            headless_send_params(&agent_id, &text, join_turn),
                        ))
                        .map(headless_send_delivery_response);
                        if let Err(error) = delivery {
                            if let Some(correlation_id) = reply_correlation.as_deref() {
                                cancel_correlation_mailbox(&sock, &team, correlation_id);
                            }
                            print_result(Err(error));
                            return;
                        }
                        if let Some(correlation_id) = reply_correlation.as_deref() {
                            let reply = wait_for_correlated_reply(
                                &sock,
                                &team,
                                target,
                                reply_instance_id
                                    .as_deref()
                                    .expect("expect-reply resolves an instance"),
                                correlation_id,
                                reply_deadline
                                    .expect("expect-reply establishes a deadline")
                                    .saturating_duration_since(Instant::now()),
                            );
                            if reply.is_err() {
                                cancel_correlation_mailbox(&sock, &team, correlation_id);
                            }
                            let delivery = delivery.as_ref().unwrap();
                            print_result(
                                reply
                                    .map(|response| attach_delivery_metadata(response, delivery))
                                    .or_else(|error| Ok(reply_failure_response(delivery, &error))),
                            );
                        } else {
                            print_result(delivery);
                        }
                        return;
                    }
                }
            }
            if let Err(error) = join_turn_needs_headless(join_turn, target) {
                if let Some(correlation_id) = reply_correlation.as_deref() {
                    cancel_correlation_mailbox(&sock, &team, correlation_id);
                }
                print_result(Err(error));
                return;
            }
            let selected_instance_id = if let Some(instance_id) = reply_instance_id.clone() {
                Some(instance_id)
            } else if followup_instance_id.is_some() {
                followup_instance_id
            } else {
                match command_agent_instance_id(
                    &sock,
                    &team,
                    target,
                    panel.as_deref(),
                    agent_instance_id.as_deref(),
                ) {
                    Ok(id) => id,
                    Err(e) => {
                        eprintln!("Error: {e}");
                        process::exit(1);
                    }
                }
            };
            let send_result = successful_rpc_envelope(rpc_call(
                &sock,
                "team.send",
                json!({
                    "team_name": team, "agent_name": target,
                    "text": format!("{text}\n"),
                    "panel_id": panel,
                    "agent_instance_id": selected_instance_id,
                    "send_sequence_aware": true,
                }),
            ));
            if let Err(error) = &send_result {
                if let Some(correlation_id) = reply_correlation.as_deref() {
                    cancel_correlation_mailbox(&sock, &team, correlation_id);
                }
                print_result(Err(error.clone()));
                return;
            }
            // Send Return key via team.send_key (reliable sendNamedKey path).
            // The Return MUST carry the SAME panel_id as the paste so both land on
            // the same pane (otherwise text lands on pane X, Return on name-match Y).
            let delivery_result = if let Ok(ref r) = send_result {
                let text_delivered = r["result"]["text_delivered"].as_bool().unwrap_or(false);
                if !text_delivered {
                    eprintln!("text.delivered.false reason=team.send_ack agent={target}");
                }
                if let Some(notice) = queued_behind_turn_notice(r, target) {
                    eprintln!("{notice}");
                }
                let return_submitted = text_delivered
                    && send_return_key_with_retry(
                        &sock,
                        &team,
                        target,
                        true,
                        "team.send",
                        panel.as_deref(),
                        selected_instance_id.as_deref(),
                        r["result"]["send_sequence_id"].as_str(),
                        send_response_return_required(r),
                    );
                send_result.map(|response| send_delivery_response(response, return_submitted))
            } else {
                send_result
            };
            let delivery_failed = match delivery_result.as_ref() {
                Ok(response) => rpc_response_failed(response),
                Err(_) => true,
            };
            if delivery_failed {
                if let Some(correlation_id) = reply_correlation.as_deref() {
                    cancel_correlation_mailbox(&sock, &team, correlation_id);
                }
                print_result(delivery_result);
                return;
            }
            if let Some(correlation_id) = reply_correlation.as_deref() {
                let reply = wait_for_correlated_reply(
                    &sock,
                    &team,
                    target,
                    reply_instance_id
                        .as_deref()
                        .expect("expect-reply resolves an instance"),
                    correlation_id,
                    reply_deadline
                        .expect("expect-reply establishes a deadline")
                        .saturating_duration_since(Instant::now()),
                );
                if reply.is_err() {
                    cancel_correlation_mailbox(&sock, &team, correlation_id);
                }
                print_result(
                    reply
                        .map(|response| {
                            attach_delivery_metadata(response, delivery_result.as_ref().unwrap())
                        })
                        .or_else(|error| {
                            Ok(reply_failure_response(
                                delivery_result.as_ref().unwrap(),
                                &error,
                            ))
                        }),
                );
            } else {
                print_result(delivery_result);
            }
            return;
        }
        Commands::Broadcast { text, no_report } => {
            let text = if no_report {
                text
            } else {
                format!("{text}{BROADCAST_SUFFIX}")
            };
            print_result(rpc_call(
                &sock,
                "team.broadcast",
                json!({
                    "team_name": team, "text": format!("{text}\n"),
                }),
            ));
            return;
        }
        Commands::Delegate {
            agent: ref target,
            text,
            request_id,
            title,
            priority,
            accept,
            deps,
            desc,
            no_report: _,
            context,
            auto_fix_budget,
            autonomous,
            panel,
            agent_instance_id,
            worktree,
            from_ref,
            route,
            wave_id,
        } => {
            if agent_instance_id.is_some() && (target.contains(',') || autonomous) {
                eprintln!(
                    "Error: --agent-instance-id targets one pane and cannot be combined with comma fan-out or --autonomous"
                );
                process::exit(2);
            }
            // Auto-detect comma-separated agents and route to parallel fan-out.
            // Fan-out resolves its OWN per-thread panel_ids from team.status, so the
            // single CLI --panel is intentionally NOT forwarded here.
            if target.contains(',') {
                run_fan_out(
                    &sock,
                    &team,
                    &text,
                    title,
                    priority,
                    &Some(target.to_string()),
                    context.as_deref(),
                    auto_fix_budget,
                    worktree,
                    from_ref.as_deref(),
                );
            } else if autonomous {
                // Autonomous mode spawns a headless subprocess; --panel does not apply.
                run_delegate_autonomous(
                    &sock,
                    &team,
                    target,
                    &text,
                    title,
                    priority,
                    context.as_deref(),
                    auto_fix_budget,
                );
            } else {
                run_delegate(
                    &sock,
                    &team,
                    target,
                    &text,
                    DelegateOptions {
                        title,
                        priority,
                        accept: &accept,
                        deps: &deps,
                        desc,
                        context: context.as_deref(),
                        fix_budget: auto_fix_budget,
                        panel_id: panel.as_deref(),
                        agent_instance_id: agent_instance_id.as_deref(),
                        worktree_policy: worktree,
                        from_ref: from_ref.as_deref(),
                        request_id: request_id.as_deref(),
                        route: route.as_deref(),
                        wave_id: wave_id.as_deref(),
                    },
                );
            }
            return;
        }
        Commands::FanOut {
            text,
            title,
            priority,
            no_report: _,
            agents,
            context,
            auto_fix_budget,
            worktree,
            from_ref,
        } => {
            run_fan_out(
                &sock,
                &team,
                &text,
                title,
                priority,
                &agents,
                context.as_deref(),
                auto_fix_budget,
                worktree,
                from_ref.as_deref(),
            );
            return;
        }
        Commands::Wait {
            timeout,
            interval,
            mode,
            task,
            tasks,
            agents,
        } => {
            let filter = parse_cli_flag(&agents);
            let task_ids = match parse_wait_task_arguments(tasks.as_deref(), task.as_deref()) {
                Ok(ids) => ids,
                Err(message) => {
                    eprintln!("wait: {message}");
                    process::exit(2);
                }
            };
            run_wait(
                &sock,
                &team,
                timeout,
                interval,
                &mode,
                task.as_deref(),
                &filter,
                task_ids.as_ref(),
            );
            return;
        }
        Commands::Watch {
            // `Some(action)` is handled by the early daemon-socket dispatch above;
            // reaching here means the bare event-stream form (action == None).
            action: _,
            on_event,
            timeout,
            leader_session,
        } => {
            run_watch(
                &sock,
                timeout,
                on_event.as_deref(),
                leader_session.as_deref(),
            );
            return;
        }
        Commands::XmbBridge {
            timeout,
            leader_session,
        } => {
            let bridge_sock = detect_daemon_socket().unwrap_or_else(|| sock.clone());
            run_xmb_bridge(&bridge_sock, timeout, leader_session.as_deref());
            return;
        }
        Commands::XkBridge {
            timeout,
            leader_session,
        } => {
            let bridge_sock = detect_daemon_socket().unwrap_or_else(|| sock.clone());
            run_xk_bridge(&bridge_sock, timeout, leader_session.as_deref());
            return;
        }
        Commands::Claim => {
            run_claim(&sock, &team, &agent);
            return;
        }
        Commands::Suggest { task } => {
            let description = task.join(" ");
            run_suggest(&sock, &team, &description);
            return;
        }
        Commands::Warmup {
            agent: ref target,
            timeout,
        } => {
            run_warmup(&sock, &team, target.as_deref(), timeout);
            return;
        }
        Commands::Research {
            topic,
            agents,
            budget,
            timeout,
            depth,
            web,
            focus,
            no_discuss,
        } => {
            run_autonomous(
                &sock,
                &team,
                "research",
                &topic,
                agents,
                budget,
                timeout,
                &depth,
                web,
                focus.as_deref(),
                no_discuss,
                None,
                None,
                None,
            );
            return;
        }
        Commands::Solve {
            problem,
            agents,
            budget,
            timeout,
            verify,
            target,
            no_discuss,
        } => {
            run_autonomous(
                &sock,
                &team,
                "solve",
                &problem,
                agents,
                budget,
                timeout,
                "deep",
                false,
                None,
                no_discuss,
                verify.as_deref(),
                target.as_deref(),
                None,
            );
            return;
        }
        Commands::Consensus {
            question,
            agents,
            budget,
            timeout,
            perspectives,
            no_discuss,
        } => {
            run_autonomous(
                &sock,
                &team,
                "consensus",
                &question,
                agents,
                budget,
                timeout,
                "deep",
                false,
                None,
                no_discuss,
                None,
                None,
                perspectives.as_deref(),
            );
            return;
        }
        Commands::Swarm {
            goal,
            agents,
            budget,
            timeout,
            seed,
            no_discuss,
        } => {
            run_autonomous(
                &sock,
                &team,
                "swarm",
                &goal,
                agents,
                budget,
                timeout,
                "deep",
                false,
                None,
                no_discuss,
                None,
                None,
                seed.as_deref(),
            );
            return;
        }
        Commands::Brief {
            agent: ref target,
            lines,
        } => {
            run_brief(&sock, &team, target, lines);
            return;
        }
        Commands::Reply {
            text,
            from,
            reply_to,
            task_id: explicit_task_id,
            agent_instance_id: explicit_agent_instance_id,
        } => {
            let has_sender_override = from.is_some();
            let adopted_sender = match adopted_reply_sender(&sock, &team, has_sender_override) {
                Ok(sender) => sender,
                Err(error) => {
                    print_result(Err(error));
                    return;
                }
            };
            let sender = from.or(adopted_sender).unwrap_or_else(|| agent.clone());
            let mut content = text.join(" ");
            // stdin fallback: agents frequently submit the body via a heredoc
            // (`tm-agent reply <<'EOF' ... EOF`) or pipe. The body is a positional
            // arg, so without this the piped text is silently dropped and STATUS
            // parses as n/a (the verdict never reaches the leader). Read stdin only
            // when no positional body was given AND stdin is not a TTY (a pipe or
            // heredoc is attached), so interactive use is unaffected.
            if content.trim().is_empty() && !std::io::stdin().is_terminal() {
                use std::io::Read as _;
                let mut piped = String::new();
                if std::io::stdin().read_to_string(&mut piped).is_ok() && !piped.trim().is_empty() {
                    content = piped;
                }
            }
            if let Some(correlation_id) = reply_to.as_deref() {
                if let Err(error) = validate_correlated_reply_overrides(
                    has_sender_override,
                    explicit_task_id.is_some(),
                    explicit_agent_instance_id.is_some(),
                ) {
                    print_result(Err(error));
                    return;
                }
                let identity_sender = match env::var("TERMMESH_AGENT_NAME") {
                    Ok(name) if !name.is_empty() => name,
                    _ => {
                        print_result(Err(
                            "--reply-to requires TERMMESH_AGENT_NAME identity".to_string()
                        ));
                        return;
                    }
                };
                let env_instance = env::var("TERMMESH_AGENT_INSTANCE_ID")
                    .ok()
                    .filter(|id| !id.is_empty());
                let identity_instance = match reply_agent_instance_id(
                    &sock,
                    &team,
                    &identity_sender,
                    env_instance.as_deref(),
                    None,
                ) {
                    Ok(Some(instance_id)) => instance_id,
                    Ok(None) => {
                        print_result(Err(
                            "--reply-to requires a durable agent instance identity".to_string()
                        ));
                        return;
                    }
                    Err(error) => {
                        print_result(Err(format!(
                            "could not verify correlated reply identity: {error}"
                        )));
                        return;
                    }
                };
                let params = match correlated_reply_params(
                    &team,
                    &identity_sender,
                    correlation_id,
                    &identity_instance,
                    &content,
                ) {
                    Ok(params) => params,
                    Err(error) => {
                        print_result(Err(error));
                        return;
                    }
                };
                print_result(rpc_call(&sock, "team.message.post", params));
                return;
            }
            // STATUS enforce (C1) — map protocol STATUS to task state before any I/O
            let (reply_headers, body_summary) = reply_header_and_summary(&content, 1500);
            let protocol_status = reply_headers["status"].as_str().unwrap_or("n/a");
            let task_status = match protocol_status_to_task_state(protocol_status) {
                Some(s) => s,
                None => {
                    eprintln!("STATUS field is required: DONE|BLOCKED|NEEDS_REVIEW (got: {protocol_status})");
                    eprintln!("Reply header must start with: STATUS: <DONE|BLOCKED|NEEDS_REVIEW>");
                    std::process::exit(2);
                }
            };
            // Write the canonical task result when possible, plus the legacy
            // per-agent alias for compatibility with older readers.
            // The watcher role is stateless and per-tick: `/watch` never assigns it
            // a task (watch_controller writes board.jsonl + leader inbox only), and
            // the GUI watch path polls the `<watcher>-reply.md` alias file, not a
            // task result. Skip auto-select for it so a verdict reply never closes
            // an unrelated task lingering on a recycled watcher pane. An explicit
            // --task-id still wins for the rare case the leader assigned one.
            let is_stateless_watcher = sender == "watcher" || sender.starts_with("watcher");
            let is_taskless = explicit_task_id.is_none() && declares_no_task(&content);
            // Instance resolution is best-effort. The pane environment supplies
            // a durable instance directly when available; older panes resolve
            // their panel/workspace through the roster. It used to run fatally:
            // a duplicated agent name or a `team.status` timeout exited before
            // anything was written
            // — no result file, no report, no task.update, and a leader waiting
            // on a reply that no longer existed. Every instruction the daemon
            // injects (the task capsule's report rule, REPORT_SUFFIX,
            // BROADCAST_SUFFIX, agent_init_prompt) offers or requires the
            // bare form, so the bare form has to survive both.
            let default_reply_instance_id = explicit_agent_instance_id
                .clone()
                .or_else(|| current_reply_instance_id(&sock, &team, &sender));
            let (selected, candidates) = if explicit_task_id.is_some()
                || is_stateless_watcher
                || is_taskless
            {
                (None, Vec::new())
            } else {
                select_reply_task(&sock, &team, &sender, default_reply_instance_id.as_deref())
            };
            // Ambiguity withholds the task transition, never the record of the
            // reply. Closing the wrong agent's task is destructive and stays
            // refused; losing the verdict is not a safer outcome, it is the
            // worse one, so the files and the report are written either way.
            let mut withheld_task: Option<(&'static str, String)> = None;
            let mut reply_task_id = if let Some(tid) = explicit_task_id {
                Some(tid)
            } else if is_stateless_watcher || is_taskless {
                None
            } else {
                let (task_id, withheld) = reply_task_decision(selected, &candidates);
                withheld_task = withheld.map(|message| ("ambiguous_active_task", message));
                task_id
            };
            // A task row is authoritative attribution — it names the instance
            // that was given the work — so one live task resolves a duplicated
            // role without asking `team.status` who the siblings are. When it
            // cannot be resolved, a name-scoped alias is the fallback: a reply
            // filed under a slightly less precise name still reaches the leader.
            let mut reply_instance_id = default_reply_instance_id;
            if let Some(tid) = reply_task_id.clone() {
                match reply_agent_instance_id(
                    &sock,
                    &team,
                    &sender,
                    explicit_agent_instance_id.as_deref(),
                    Some(&tid),
                ) {
                    Ok(instance) => {
                        reply_instance_id = instance;
                        // The same agent can hold a task twice — sent away and
                        // back. A reply quoting the earlier attempt is a turn
                        // that started before the task came back.
                        if let Some(reported) = reported_attempt(&content) {
                            match successful_rpc_envelope(rpc_call(
                                &sock,
                                "team.task.get",
                                json!({ "team_name": &team, "task_id": &tid }),
                            )) {
                                Ok(task) => {
                                    if let Some(message) =
                                        stale_attempt(&task["result"], &tid, reported)
                                    {
                                        withheld_task = Some(("task_attempt_stale", message));
                                        reply_task_id = None;
                                    }
                                }
                                // The update carries `expected_attempt`, so the
                                // app still refuses a stale one.
                                Err(message) => eprintln!(
                                    "  Warning: could not check attempt {reported} of task {tid} ({message})"
                                ),
                            }
                        }
                    }
                    // The task names someone else, as after a reassignment: a
                    // late reply from the old assignee must neither close the
                    // new owner's task nor overwrite its `<task>.md`. Only the
                    // sender's own alias and the leader's inbox get the reply.
                    Err(ReplyInstanceError::NotOwner(message)) => {
                        withheld_task = Some(("task_not_owned", message));
                        reply_task_id = None;
                    }
                    // An explicit selector the lookup could not confirm is a
                    // claim nothing backs, so the transition is withheld rather
                    // than applied under an unverified instance.
                    Err(error) if explicit_agent_instance_id.is_some() => {
                        withheld_task = Some(("ambiguous_active_task", error.to_string()));
                        reply_task_id = None;
                    }
                    // The lookup failed, not the ownership check. A bare reply's
                    // task is already scoped to this sender by assignee, and
                    // the update below carries `expected_assignee`, so a stale
                    // task is still refused there. A name-scoped alias plus a
                    // closed task beats a lost reply.
                    Err(message) => {
                        eprintln!(
                            "  Warning: could not resolve the instance for {sender} ({message}); \
                             writing a name-scoped reply alias"
                        );
                    }
                }
            }
            let alias_name = reply_alias_filename(&sender, reply_instance_id.as_deref());
            let mut durable_copy_paths = vec![result_file_path(&team, &alias_name)];
            if let Some(tid) = reply_task_id.as_deref() {
                durable_copy_paths.push(result_file_path(&team, &format!("{tid}.md")));
            }
            let (normalized_content, rejected_full_report) =
                normalize_self_referential_full_report(&content, &durable_copy_paths);
            if let Some(path) = rejected_full_report {
                eprintln!(
                    "Warning: FULL_REPORT points to this reply's durable copy ({path}); normalized to n/a. Write detail to a separate unique file first."
                );
            }
            content = normalized_content;
            let alias_write = write_result_file(&team, &alias_name, &content);
            let task_write = reply_task_id
                .as_deref()
                .map(|tid| write_result_file(&team, &format!("{tid}.md"), &content));
            let (alias_result_path, task_result_path, write_errors) =
                match require_durable_reply(alias_write, task_write) {
                    Ok(paths) => paths,
                    Err(error) => {
                        eprintln!("{error}");
                        process::exit(1);
                    }
                };
            for error in write_errors {
                eprintln!("  Warning: one durable reply copy failed: {error}");
            }
            let result_path = task_result_path.as_ref().or(alias_result_path.as_ref());
            let summary = truncate_summary(&content, 1500);
            let mut msg_params = json!({
                "team_name": team, "from": sender, "content": summary,
                "to": "leader", "type": "report",
            });
            if let Some(path) = result_path {
                msg_params["result_path"] = json!(path.to_string_lossy());
            }
            // Auto-submit report for wait detection (with result_path)
            let mut report_params = json!({
                "team_name": team, "agent_name": sender, "content": summary,
                "task_id": reply_task_id,
                "agent_instance_id": reply_instance_id,
            });
            if let Some(path) = result_path {
                report_params["result_path"] = json!(path.to_string_lossy());
            }
            // team.report goes first and gates everything after it. A report
            // the owner refused, or never received, must not close the task:
            // the leader would see it finished with no report behind it.
            if let Err(e) =
                submit_report_with_retry(|| rpc_call(&sock, "team.report", report_params.clone()))
            {
                let err = json!({
                    "ok": false,
                    "error": {
                        "code": "report_not_recorded",
                        "message": format!("{e}; the reply is on disk here, no task was closed"),
                        "sender": sender,
                    }
                });
                eprintln!("  Warning: team.report failed: {e}");
                eprintln!("{}", pretty(&err));
                process::exit(1);
            }
            // team.message.post — retry once on failure, but never exit: the
            // report above already reached the leader, so a transient inbox-post
            // failure must not skip task completion and hang the leader's wait.
            // It runs only after the report: an unrefused post would otherwise
            // leave a refused reply's text in the leader's inbox.
            run_best_effort_rpc_with_retry("team.message.post", || {
                rpc_call(&sock, "team.message.post", msg_params.clone())
            });
            // Auto-complete the active task for this agent.
            // Use team.task.list (data command, no MainActor) instead of team.status
            // (UI command, MainActor) to avoid timeout when main thread is busy —
            // a timeout here silently skips task completion, causing the leader's
            // `wait` to hang indefinitely.
            if let Some(tid) = reply_task_id.as_deref() {
                let mut update = json!({
                    "team_name": &team, "task_id": tid,
                    "status": task_status, "result": &summary,
                    "agent_instance_id": reply_instance_id,
                    "expected_assignee": &sender,
                });
                if let Some(attempt) = reported_attempt(&content) {
                    update["expected_attempt"] = json!(attempt);
                }
                // P2: use body-only text for detail fields, not the full header+body summary
                let detail: &str = if body_summary.trim().is_empty() {
                    match task_status {
                        "blocked" => "Blocked",
                        "review_ready" => "Ready for review",
                        _ => "",
                    }
                } else {
                    body_summary.as_str()
                };
                if task_status == "blocked" {
                    update["blocked_reason"] = json!(detail);
                } else if task_status == "review_ready" {
                    update["review_summary"] = json!(detail);
                }
                if let Some(path) = result_path {
                    update["result_path"] = json!(path.to_string_lossy());
                }
                // task.update — retry once on failure (task stays in_progress
                // forever if lost). An ok:false answer is a refusal, not a
                // transport error, so it is reported instead of retried.
                let update_result =
                    successful_rpc_envelope(rpc_call(&sock, "team.task.update", update.clone()));
                let update_result = match update_result {
                    Err(e) if !e.starts_with("RPC returned ok:false") => {
                        eprintln!("  Warning: task.update failed: {e}, retrying...");
                        successful_rpc_envelope(rpc_call(&sock, "team.task.update", update))
                    }
                    other => other,
                };
                if let Err(e) = update_result {
                    let err = json!({
                        "ok": false,
                        "error": {
                            "code": "task_not_closed",
                            "message": format!("{e}; recorded the reply without closing task {tid}"),
                            "sender": sender,
                        }
                    });
                    eprintln!("{}", pretty(&err));
                    process::exit(2);
                }
                eprintln!("closed task {tid} for {sender}");
            } else if is_stateless_watcher {
                // The stateless watcher delivered its verdict via the alias reply
                // file (the GUI watch path polls it); there is no task to close, so
                // this is success — not the exit-2 path non-watcher roles take when
                // a task they were expected to own is missing.
                eprintln!("watcher reply recorded (no task to close)");
            } else if is_taskless {
                eprintln!("reply recorded (no task to close)");
            } else if let Some((code, message)) = withheld_task {
                // The reply is on disk and in the leader's inbox by now; only the
                // transition was withheld, and `message` names why. Still exit 2
                // so a leader-side parser and the agent both see that no task
                // was closed.
                let err = json!({
                    "ok": false,
                    "error": {
                        "code": code,
                        "message": format!("{message}; recorded the reply without closing a task"),
                        "sender": sender,
                    }
                });
                eprintln!("{}", pretty(&err));
                eprintln!("  Warning: reply for {sender} is {message}");
                process::exit(2);
            } else {
                // Emit a structured JSON error so leader-side parsers can
                // recognize the condition (and exit 2 to distinguish from
                // RPC/transport failures which already exit 1).
                let err = json!({
                    "ok": false,
                    "error": {
                        "code": "no_active_task",
                        "message": format!("no active task found for {sender}; wrote reply alias only"),
                        "sender": sender,
                    }
                });
                eprintln!("{}", pretty(&err));
                eprintln!("  Warning: no active task found for {sender}; wrote reply alias only");
                process::exit(2);
            }
            return;
        }
        Commands::Project(_)
        | Commands::Pairing(_)
        | Commands::Sync(_)
        | Commands::Conflict(_)
        | Commands::Gc(_) => unreachable!("project sync commands return before app socket routing"),
        Commands::Orchestrator(_) => {
            unreachable!("orchestrator commands return before app socket routing")
        }
    };

    print_result(result);
}
