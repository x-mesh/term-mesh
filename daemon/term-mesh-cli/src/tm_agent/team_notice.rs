//! `tm-agent claude-team-notice`: the UserPromptSubmit hook that tells a
//! Claude session in a term-mesh pane when its workspace became a team, or
//! stopped being one.
//!
//! The review board's team switch creates a `ws-<hex>` team in the app, but a
//! claude already running in a member pane learns nothing from that. Without
//! a notice it reaches for its own cross-session tools and the work bypasses
//! the team. The hook runs on every prompt, so it speaks only when the team
//! state differs from what this session was last told, and stays silent on
//! any failure: a hook that garbles a prompt costs more than one that says
//! nothing.

use super::*;

const PAYLOAD_LIMIT: u64 = 4 * 1024 * 1024;
const TITLE_LIMIT: usize = 60;
const RPC_TIMEOUT_SECS: u64 = 2;
const OFF_STATE: &str = "off";

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct NoticeMember {
    pub name: String,
    pub role: String,
    pub panel_id: String,
    pub title: Option<String>,
    /// The pane's current directory, with the home directory shown as `~`.
    pub directory: Option<String>,
}

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct NoticeTeam {
    pub team: String,
    pub members: Vec<NoticeMember>,
    /// This pane's panel id in the app, when it could be resolved.
    pub self_panel: Option<String>,
}

/// What the session was last told, as one line. Titles are left out on
/// purpose: Claude rewrites its pane title on every turn, and a notice per
/// title change would be noise.
pub(crate) fn fingerprint(team: Option<&NoticeTeam>) -> String {
    let Some(team) = team else {
        return OFF_STATE.to_string();
    };
    let mut members = team
        .members
        .iter()
        .map(|member| format!("{}={}@{}", member.name, member.role, member.panel_id))
        .collect::<Vec<_>>();
    members.sort();
    format!(
        "{}|self={}|{}",
        team.team,
        team.self_panel.as_deref().unwrap_or("-"),
        members.join(",")
    )
}

/// The text to add to this prompt's context, if any. `previous` is the
/// fingerprint this session last recorded; `None` means it was told nothing.
pub(crate) fn notice_text(previous: Option<&str>, team: Option<&NoticeTeam>) -> Option<String> {
    let current = fingerprint(team);
    if previous == Some(current.as_str()) {
        return None;
    }
    let Some(team) = team else {
        // A session that never heard of a team needs no "it is gone".
        return match previous {
            Some(previous) if previous != OFF_STATE => Some(
                "[term-mesh] This workspace is no longer a term-mesh team. Do not send work \
                 to other panes with tm-agent for it; the user switched the team off."
                    .to_string(),
            ),
            _ => None,
        };
    };

    let own = team
        .self_panel
        .as_deref()
        .and_then(|panel| team.members.iter().find(|member| member.panel_id == panel));
    let mut lines = vec![match own {
        Some(member) if member.role == "leader" => format!(
            "[term-mesh] This workspace is the term-mesh team `{}`, and this pane is its leader.",
            team.team
        ),
        Some(member) => format!(
            "[term-mesh] This workspace is the term-mesh team `{}`, and this pane is its member `{}`.",
            team.team, member.name
        ),
        None => format!(
            "[term-mesh] This workspace is the term-mesh team `{}`. This pane is not one of its members.",
            team.team
        ),
    }];
    lines.push("Members:".to_string());
    for member in &team.members {
        let here = own.is_some_and(|own| own.panel_id == member.panel_id);
        let mut place = Vec::new();
        if here {
            place.push("this pane".to_string());
        } else if let Some(title) = &member.title {
            place.push(format!("pane \"{title}\""));
        }
        if let Some(directory) = &member.directory {
            place.push(format!("in {directory}"));
        }
        let place = if place.is_empty() {
            String::new()
        } else {
            format!(" ({})", place.join(", "))
        };
        lines.push(format!("- {} [{}]{}", member.name, member.role, place));
    }
    match own {
        Some(member) if member.role != "leader" => lines.push(
            "When the leader sends you a task, answer it with `tm-agent reply \"<result>\"`."
                .to_string(),
        ),
        _ => {
            lines.push(
                "To hand work to another pane in this workspace, use tm-agent, not Claude \
                 Code's own cross-session messages: `tm-agent delegate <member> \"<task>\"`, \
                 then `tm-agent wait --timeout 600 --mode any` for the reply."
                    .to_string(),
            );
        }
    }
    lines.push(
        "`tm-agent status` shows the team again; the term-mesh:team skill has the details."
            .to_string(),
    );
    Some(lines.join("\n"))
}

fn short_title(title: &str) -> Option<String> {
    let title = title.trim();
    if title.is_empty() {
        return None;
    }
    let mut short: String = title.chars().take(TITLE_LIMIT).collect();
    if title.chars().count() > TITLE_LIMIT {
        short.push('…');
    }
    Some(short)
}

/// `directory` with a leading `home` shown as `~`.
fn display_directory(directory: &str, home: Option<&str>) -> Option<String> {
    let directory = directory.trim();
    if directory.is_empty() {
        return None;
    }
    match home.filter(|home| !home.is_empty() && *home != "/") {
        Some(home) if directory == home => Some("~".to_string()),
        Some(home) => match directory.strip_prefix(home) {
            Some(rest) if rest.starts_with('/') => Some(format!("~{rest}")),
            _ => Some(directory.to_string()),
        },
        None => Some(directory.to_string()),
    }
}

/// Members from `team.recipients`, placed on panes by `team.status` and
/// titled from `surface.list`. A member's recipient `agent_id` is its agent
/// instance, not its pane; only the leader's is its panel id.
pub(crate) fn members_from(
    recipients: &Value,
    status: &Value,
    surfaces: &Value,
    home: Option<&str>,
) -> Vec<NoticeMember> {
    let panels = status["result"]["agents"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|agent| {
            Some((
                agent["agent_instance_id"].as_str()?,
                agent["panel_id"].as_str()?,
            ))
        })
        .collect::<Vec<_>>();
    let titles = surfaces["result"]["surfaces"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|surface| {
            Some((
                surface["id"].as_str()?,
                surface["title"].as_str().unwrap_or_default(),
                surface["directory"].as_str(),
            ))
        })
        .collect::<Vec<_>>();
    recipients["result"]["recipients"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|recipient| {
            let name = recipient["agent_name"].as_str()?.to_string();
            let agent_id = recipient["agent_id"].as_str().unwrap_or_default();
            let panel_id = panels
                .iter()
                .find(|(instance, _)| {
                    !agent_id.is_empty() && instance.eq_ignore_ascii_case(agent_id)
                })
                .map_or(agent_id, |(_, panel)| *panel)
                .to_string();
            let surface = titles
                .iter()
                .find(|(id, _, _)| !panel_id.is_empty() && id.eq_ignore_ascii_case(&panel_id));
            let title = surface.and_then(|(_, title, _)| short_title(title));
            let directory = surface
                .and_then(|(_, _, directory)| *directory)
                .and_then(|directory| display_directory(directory, home));
            Some(NoticeMember {
                name,
                role: recipient["role"].as_str().unwrap_or("member").to_string(),
                panel_id,
                title,
                directory,
            })
        })
        .collect()
}

fn session_id(payload: &str) -> Option<String> {
    let value: Value = serde_json::from_str(payload).ok()?;
    let id = value["session_id"]
        .as_str()
        .or_else(|| value["sessionId"].as_str())?;
    (!id.is_empty()
        && id.len() <= 128
        && id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.')))
    .then(|| id.to_string())
}

fn state_path(session: &str) -> PathBuf {
    env::temp_dir()
        .join("term-mesh-team-notice")
        .join(format!("{session}.state"))
}

/// This pane's panel id in the app. A shell this Mac's daemon owns carries the
/// daemon's surface id, which the app maps through `system.identify`.
fn self_panel(sock: &PathBuf) -> Option<String> {
    let panel = env::var("TERMMESH_PANEL_ID")
        .ok()
        .filter(|p| !p.is_empty())?;
    if !is_daemon_surface_handle(&panel) {
        return Some(panel);
    }
    let workspace = env::var("TERMMESH_WORKSPACE_ID").ok()?;
    let identified = successful_rpc_envelope(rpc_call_timeout(
        sock,
        "system.identify",
        json!({ "caller": { "workspace_id": workspace, "surface_id": panel } }),
        RPC_TIMEOUT_SECS,
    ))
    .ok()?;
    identified_caller_surface(&identified)
}

/// `Ok(None)` when the workspace has no team; `Err` when that could not be
/// told, in which case nothing is said or recorded.
fn current_team(sock: &PathBuf) -> Result<Option<NoticeTeam>, ()> {
    let team = resolve_workspace_team_name().map_err(|_| ())?;
    let recipients = rpc_call_timeout(
        sock,
        "team.recipients",
        json!({ "team_name": team }),
        RPC_TIMEOUT_SECS,
    )
    .map_err(|_| ())?;
    if recipient_team_missing(&recipients, &team) {
        return Ok(None);
    }
    if recipients["result"]["recipients"].as_array().is_none() {
        return Err(());
    }
    let status = rpc_call_timeout(
        sock,
        "team.status",
        json!({ "team_name": team }),
        RPC_TIMEOUT_SECS,
    )
    .unwrap_or(Value::Null);
    let surfaces = env::var("TERMMESH_WORKSPACE_ID")
        .ok()
        .and_then(|workspace| {
            rpc_call_timeout(
                sock,
                "surface.list",
                json!({ "workspace_id": workspace }),
                RPC_TIMEOUT_SECS,
            )
            .ok()
        })
        .unwrap_or(Value::Null);
    Ok(Some(NoticeTeam {
        team,
        members: members_from(
            &recipients,
            &status,
            &surfaces,
            env::var("HOME").ok().as_deref(),
        ),
        self_panel: self_panel(sock),
    }))
}

pub(crate) fn run() {
    // A pane a team launched, or a /team-up pane, already carries its team's
    // instructions.
    if env::var("TERMMESH_TEAM").is_ok_and(|team| !team.is_empty())
        || env::var("TERMMESH_WORKSPACE_ID").map_or(true, |ws| ws.is_empty())
    {
        return;
    }
    let mut payload = String::new();
    if std::io::stdin()
        .take(PAYLOAD_LIMIT)
        .read_to_string(&mut payload)
        .is_err()
    {
        return;
    }
    let Some(session) = session_id(&payload) else {
        return;
    };
    let Some(sock) = detect_socket() else {
        return;
    };
    let Ok(team) = current_team(&sock) else {
        return;
    };
    let path = state_path(&session);
    let previous = fs::read_to_string(&path).ok();
    let previous = previous.as_deref().map(str::trim);
    let current = fingerprint(team.as_ref());
    if previous == Some(current.as_str()) {
        return;
    }
    let text = notice_text(previous, team.as_ref());
    // Record before speaking: a notice that fails to print is cheaper than
    // one repeated on every prompt because the record never landed.
    if let Some(parent) = path.parent() {
        if fs::create_dir_all(parent).is_err() {
            return;
        }
    }
    if fs::write(&path, &current).is_err() {
        return;
    }
    if let Some(text) = text {
        println!("{text}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn member(name: &str, role: &str, panel: &str, title: Option<&str>) -> NoticeMember {
        NoticeMember {
            name: name.into(),
            role: role.into(),
            panel_id: panel.into(),
            title: title.map(str::to_owned),
            directory: None,
        }
    }

    fn team(self_panel: Option<&str>) -> NoticeTeam {
        NoticeTeam {
            team: "ws-c62da4a7".into(),
            members: vec![
                member("leader", "leader", "AF35", Some("aws-test")),
                member(
                    "local-2",
                    "member",
                    "5672",
                    Some("mem-mesh 기록 및 세션 구성 상태"),
                ),
            ],
            self_panel: self_panel.map(str::to_owned),
        }
    }

    #[test]
    fn leader_is_told_to_delegate_with_member_titles() {
        let mut current = team(Some("AF35"));
        current.members[1].directory = Some("~/work/project/agentic/kube".into());
        let text = notice_text(None, Some(&current)).unwrap();
        assert!(text.contains("this pane is its leader"), "{text}");
        assert!(
            text.contains(
                "(pane \"mem-mesh 기록 및 세션 구성 상태\", in ~/work/project/agentic/kube)"
            ),
            "{text}"
        );
        assert!(text.contains("- leader [leader] (this pane)"), "{text}");
        assert!(text.contains("tm-agent delegate <member>"), "{text}");
        assert!(text.contains("tm-agent wait"), "{text}");
    }

    #[test]
    fn member_is_told_to_reply() {
        let text = notice_text(None, Some(&team(Some("5672")))).unwrap();
        assert!(text.contains("its member `local-2`"), "{text}");
        assert!(text.contains("tm-agent reply"), "{text}");
        assert!(!text.contains("tm-agent delegate"), "{text}");
    }

    #[test]
    fn pane_outside_the_team_is_told_so() {
        let text = notice_text(None, Some(&team(None))).unwrap();
        assert!(text.contains("not one of its members"), "{text}");
        assert!(!text.contains("(this pane)"), "{text}");
    }

    #[test]
    fn same_state_says_nothing() {
        let current = team(Some("AF35"));
        let seen = fingerprint(Some(&current));
        assert_eq!(notice_text(Some(&seen), Some(&current)), None);
    }

    #[test]
    fn title_change_alone_says_nothing() {
        let seen = fingerprint(Some(&team(Some("AF35"))));
        let mut retitled = team(Some("AF35"));
        retitled.members[1].title = Some("✳ another title".into());
        assert_eq!(notice_text(Some(&seen), Some(&retitled)), None);
    }

    #[test]
    fn membership_change_speaks_again() {
        let seen = fingerprint(Some(&team(Some("AF35"))));
        let mut grown = team(Some("AF35"));
        grown
            .members
            .push(member("local-3", "member", "F998", None));
        let text = notice_text(Some(&seen), Some(&grown)).unwrap();
        assert!(text.contains("- local-3 [member]"), "{text}");
    }

    #[test]
    fn switching_off_is_announced_once() {
        let seen = fingerprint(Some(&team(Some("AF35"))));
        let text = notice_text(Some(&seen), None).unwrap();
        assert!(text.contains("no longer a term-mesh team"), "{text}");
        assert_eq!(notice_text(Some(OFF_STATE), None), None);
    }

    #[test]
    fn no_team_and_never_told_says_nothing() {
        assert_eq!(notice_text(None, None), None);
    }

    #[test]
    fn members_take_titles_from_the_surface_list() {
        let recipients = json!({ "result": { "recipients": [
            { "agent_name": "leader", "agent_id": "AF35A1B7-5D88", "role": "leader" },
            { "agent_name": "local-2", "agent_id": "BBA7CEAF", "role": "member" },
            { "agent_name": "remote-1", "agent_id": "", "role": "member" }
        ] } });
        let status = json!({ "result": { "agents": [
            { "agent_instance_id": "bba7ceaf", "panel_id": "56725fa3-6e62" }
        ] } });
        let surfaces = json!({ "result": { "surfaces": [
            { "id": "AF35A1B7-5D88", "title": "aws-test", "directory": "/Users/me/work/aws-test" },
            { "id": "56725FA3-6E62", "title": "x".repeat(70) }
        ] } });
        let members = members_from(&recipients, &status, &surfaces, Some("/Users/me"));
        assert_eq!(members[0].directory.as_deref(), Some("~/work/aws-test"));
        assert_eq!(members[1].directory, None);
        assert_eq!(members[1].panel_id, "56725fa3-6e62");
        assert_eq!(members[0].title.as_deref(), Some("aws-test"));
        assert_eq!(
            members[1].title.as_deref().map(|t| t.chars().count()),
            Some(61)
        );
        assert_eq!(members[2].title, None);
    }

    #[test]
    fn home_is_shown_as_tilde_only_at_a_path_boundary() {
        assert_eq!(
            display_directory("/Users/me", Some("/Users/me")).as_deref(),
            Some("~")
        );
        assert_eq!(
            display_directory("/Users/me/x", Some("/Users/me")).as_deref(),
            Some("~/x")
        );
        assert_eq!(
            display_directory("/Users/meg/x", Some("/Users/me")).as_deref(),
            Some("/Users/meg/x")
        );
        assert_eq!(display_directory(" ", Some("/Users/me")), None);
    }

    #[test]
    fn session_ids_are_validated_before_naming_a_file() {
        assert_eq!(
            session_id(r#"{"session_id":"55243c47-f54f"}"#).as_deref(),
            Some("55243c47-f54f")
        );
        assert_eq!(session_id(r#"{"session_id":"../../etc"}"#), None);
        assert_eq!(session_id("not json"), None);
    }
}
