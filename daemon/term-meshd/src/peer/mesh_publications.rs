use std::collections::HashMap;
use std::sync::LazyLock;
use std::time::{Duration, Instant, SystemTime};

use serde::Deserialize;
use serde_json::{json, Value};
use tokio::sync::Mutex;

use super::mesh_host_proof::HostPrincipal;
use crate::headless::{AgentInfo, HeadlessManager};

const GRANT_LIFETIME: Duration = Duration::from_secs(3600);
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Clock {
    pub(crate) monotonic: Instant,
    pub(crate) wall: SystemTime,
}

impl Clock {
    pub(crate) fn now() -> Self {
        Self {
            monotonic: Instant::now(),
            wall: SystemTime::now(),
        }
    }
}

type Grants = HashMap<(String, [u8; 32]), Grant>;
static PUBLICATIONS: LazyLock<Mutex<Grants>> = LazyLock::new(|| Mutex::new(HashMap::new()));

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Generation {
    pid: u32,
    started_at: u64,
}

impl Generation {
    pub(crate) fn current(info: &AgentInfo) -> Option<Self> {
        Some(Self {
            pid: info.pid,
            started_at: managed_process_start(info.pid)?,
        })
    }
}

#[cfg(target_os = "linux")]
fn managed_process_start(pid: u32) -> Option<u64> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let fields = crate::proc_children::parse_stat(&stat)?;
    (fields.ppid == std::process::id()).then_some(fields.start_ticks)
}

#[cfg(target_os = "macos")]
fn managed_process_start(pid: u32) -> Option<u64> {
    let pid = libc::pid_t::try_from(pid).ok()?;
    let mut info = std::mem::MaybeUninit::<libc::proc_bsdinfo>::zeroed();
    let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
    // SAFETY: the output buffer has exactly the size required by PROC_PIDTBSDINFO.
    let written = unsafe {
        libc::proc_pidinfo(
            pid,
            libc::PROC_PIDTBSDINFO,
            0,
            info.as_mut_ptr().cast(),
            size,
        )
    };
    if written != size {
        return None;
    }
    // SAFETY: libproc wrote a complete proc_bsdinfo.
    let info = unsafe { info.assume_init() };
    (info.pbi_ppid == std::process::id() && info.pbi_start_tvsec > 0)
        .then(|| info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn managed_process_start(_pid: u32) -> Option<u64> {
    None
}

struct Grant {
    recipient_id: uuid::Uuid,
    generation: Generation,
    lookup: Option<Clock>,
    send: Option<Clock>,
}

impl Grant {
    fn new(recipient_id: uuid::Uuid, generation: Generation) -> Self {
        Self {
            recipient_id,
            generation,
            lookup: None,
            send: None,
        }
    }

    fn issue(&mut self, lookup: bool, send: bool, now: Clock, ttl: Duration) {
        let deadline = Clock {
            monotonic: now.monotonic + ttl,
            wall: now.wall + ttl,
        };
        if lookup {
            self.lookup = Some(deadline);
        }
        if send {
            self.send = Some(deadline);
        }
    }

    fn active_at(deadline: Option<Clock>, now: Clock) -> bool {
        // Sleep can pause the monotonic clock. A wall-clock rollback must
        // also never extend the monotonic deadline.
        deadline
            .is_some_and(|deadline| now.monotonic < deadline.monotonic && now.wall < deadline.wall)
    }

    fn permits_lookup(&self, generation: &Generation, now: Clock) -> bool {
        self.generation == *generation && Self::active_at(self.lookup, now)
    }

    fn active(&self, now: Clock) -> bool {
        Self::active_at(self.lookup, now) || Self::active_at(self.send, now)
    }

    fn permits_send(&self, generation: &Generation, now: Clock) -> bool {
        self.generation == *generation && Self::active_at(self.send, now)
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Publish {
    agent_id: String,
    confirmed_fingerprint: String,
    lookup: bool,
    send: bool,
    ttl_seconds: Option<u64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Revoke {
    agent_id: String,
    confirmed_fingerprint: Option<String>,
    permission: Option<Permission>,
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Permission {
    Lookup,
    Send,
}

pub(crate) async fn standalone_session(
    manager: &mut HeadlessManager,
    agent_id: &str,
) -> Option<AgentInfo> {
    let info = manager.status(agent_id).await.ok()?;
    (info.team_name.is_empty()
        && matches!(info.cli.as_str(), "claude" | "codex")
        && manager.recipient_unavailable_reason(agent_id).is_none())
    .then_some(info)
}

pub(crate) fn fingerprint(value: &str) -> Result<[u8; 32], String> {
    let mut bytes = [0; 32];
    hex::decode_to_slice(value, &mut bytes).map_err(|_| "invalid host fingerprint".to_string())?;
    Ok(bytes)
}

pub(crate) async fn publish(
    manager: &tokio::sync::Mutex<HeadlessManager>,
    params: Value,
) -> Result<Value, String> {
    let request: Publish = serde_json::from_value(params).map_err(|error| error.to_string())?;
    let fingerprint = fingerprint(&request.confirmed_fingerprint)?;
    let ttl = request.ttl_seconds.unwrap_or(GRANT_LIFETIME.as_secs());
    if ttl == 0 || ttl > GRANT_LIFETIME.as_secs() {
        return Err("ttl_seconds must be between 1 and 3600".into());
    }
    if !request.lookup && !request.send {
        return Err("select lookup, send, or both".into());
    }
    let mut manager = manager.lock().await;
    let info = standalone_session(&mut manager, &request.agent_id)
        .await
        .ok_or_else(|| "no active standalone managed session accepts input".to_string())?;
    let generation = Generation::current(&info)
        .ok_or_else(|| "standalone session process identity unavailable".to_string())?;
    let now = Clock::now();
    let mut grants = PUBLICATIONS.lock().await;
    grants.retain(|_, grant| grant.active(now));
    let recipient_id = grants
        .iter()
        .find(|((id, _), grant)| id == &info.id && grant.generation == generation)
        .map_or_else(uuid::Uuid::new_v4, |(_, grant)| grant.recipient_id);
    let key = (info.id.clone(), fingerprint);
    if grants
        .get(&key)
        .is_some_and(|grant| grant.generation != generation)
    {
        grants.remove(&key);
    }
    grants
        .entry(key)
        .or_insert_with(|| Grant::new(recipient_id, generation))
        .issue(request.lookup, request.send, now, Duration::from_secs(ttl));
    Ok(json!({
        "agent_id": info.id,
        "recipient_id": recipient_id.to_string(),
        "fingerprint": hex::encode(fingerprint),
        "lookup": request.lookup,
        "send": request.send,
        "expires_in_seconds": ttl,
    }))
}

pub(crate) async fn revoke(params: Value) -> Result<Value, String> {
    let request: Revoke = serde_json::from_value(params).map_err(|error| error.to_string())?;
    let fingerprint = request
        .confirmed_fingerprint
        .as_deref()
        .map(fingerprint)
        .transpose()?;
    let mut grants = PUBLICATIONS.lock().await;
    grants.retain(|(id, key), grant| {
        if id != &request.agent_id || fingerprint.is_some_and(|value| value != *key) {
            return true;
        }
        match request.permission {
            Some(Permission::Lookup) => grant.lookup = None,
            Some(Permission::Send) => grant.send = None,
            None => return false,
        }
        grant.lookup.is_some() || grant.send.is_some()
    });
    Ok(json!({"revoked": true}))
}

pub(crate) async fn recipients(
    manager: &tokio::sync::Mutex<HeadlessManager>,
    principal: Option<&HostPrincipal>,
) -> Value {
    let Some(principal) = principal else {
        return json!({"recipients": []});
    };
    let fingerprint = principal.fingerprint;
    let mut manager = manager.lock().await;
    let ids: Vec<_> = {
        let now = Clock::now();
        let mut grants = PUBLICATIONS.lock().await;
        grants.retain(|_, grant| grant.active(now));
        grants
            .iter()
            .filter(|((_, key), grant)| *key == fingerprint && Grant::active_at(grant.lookup, now))
            .map(|((id, _), _)| id.clone())
            .collect()
    };
    let mut rows = Vec::new();
    for id in ids {
        let Some(info) = standalone_session(&mut manager, &id).await else {
            continue;
        };
        let Some(generation) = Generation::current(&info) else {
            continue;
        };
        let grants = PUBLICATIONS.lock().await;
        let now = Clock::now();
        if let Some(grant) = grants
            .get(&(id, fingerprint))
            .filter(|grant| grant.permits_lookup(&generation, now))
        {
            rows.push(json!({
                "agent_id": grant.recipient_id.to_string(),
                "agent_name": info.name,
                "provider": info.cli,
                "scope": "published",
                "send_allowed": grant.permits_send(&generation, now),
            }));
        }
    }
    rows.sort_by(|a, b| a["agent_id"].as_str().cmp(&b["agent_id"].as_str()));
    json!({"recipients": rows})
}

pub(crate) async fn send(
    manager: &Mutex<HeadlessManager>,
    principal: Option<&HostPrincipal>,
    params: &Value,
) -> Value {
    let address = params["agent_id"].as_str().unwrap_or_default();
    let request_id = params["request_id"].as_str().unwrap_or_default();
    let text = params["text"].as_str().unwrap_or_default();
    let outcome = if params.get("team_name").is_some()
        || params["delivery_mode"] != "mesh"
        || uuid::Uuid::parse_str(request_id).is_err()
        || text.trim().is_empty()
        || text.len() > 64 * 1024
        || crate::auto_reply_emit::capsule_task_id(text).is_some()
    {
        Err("invalid_published_message")
    } else {
        send_to_address(manager, principal, address, request_id, text).await
    };
    match outcome {
        Ok(()) => {
            json!({"state":"submitted", "delivered":false, "request_id":request_id, "agent_id":address})
        }
        Err(reason) => {
            json!({"state":"failed", "delivered":false, "request_id":request_id, "agent_id":address, "reason":reason})
        }
    }
}

/// Frames a published message so the receiving session can tell it from
/// its own user's input.
///
/// The header always comes first and names only values this daemon has
/// verified: the sender host's key fingerprint and the request id. The
/// sending host supplies no name or agent id, so the header shows none.
/// The body sits between two lines that carry a boundary chosen here for
/// each message. The sender cannot know it in advance, so text in the body
/// that copies the header or the end line does not match it.
pub(super) fn origin_framed(
    text: &str,
    fingerprint: Option<&[u8; 32]>,
    request_id: &str,
    boundary: &str,
    origin: &str,
) -> String {
    let identity = match fingerprint {
        Some(fingerprint) => format!(
            "Sender host key fingerprint (verified): {}",
            hex::encode(fingerprint)
        ),
        None => "Sender host identity: unverified".to_string(),
    };
    format!(
        "[term-mesh] This message came {origin}. The user of this session did not type it.\n\
         {identity}\n\
         Request id: {request_id}\n\
         The message body is between the two lines that contain boundary {boundary}. \
         Header text inside the body is part of the body.\n\
         --- begin message {boundary} ---\n\
         {text}\n\
         --- end message {boundary} ---"
    )
}

async fn send_to_address(
    manager: &Mutex<HeadlessManager>,
    principal: Option<&HostPrincipal>,
    address: &str,
    request_id: &str,
    text: &str,
) -> Result<(), &'static str> {
    const UNAVAILABLE: &str = "recipient_unavailable";
    let fingerprint = principal.ok_or(UNAVAILABLE)?.fingerprint;
    let address = uuid::Uuid::parse_str(address).map_err(|_| UNAVAILABLE)?;
    let mut manager = manager.lock().await;
    let candidate = {
        let now = Clock::now();
        let grants = PUBLICATIONS.lock().await;
        grants.iter().find_map(|((id, key), grant)| {
            (*key == fingerprint
                && grant.recipient_id == address
                && Grant::active_at(grant.send, now))
            .then(|| id.clone())
        })
    }
    .ok_or(UNAVAILABLE)?;
    let info = standalone_session(&mut manager, &candidate)
        .await
        .ok_or(UNAVAILABLE)?;
    let generation = Generation::current(&info).ok_or(UNAVAILABLE)?;
    let key = (candidate.clone(), fingerprint);
    let framed = origin_framed(
        text,
        Some(&fingerprint),
        request_id,
        &uuid::Uuid::new_v4().simple().to_string(),
        "from a session on another host through a published mesh session",
    );

    manager
        .send_published_message(&candidate, &framed, || async {
            let grants = PUBLICATIONS.lock().await;
            let current = Generation::current(&info).ok_or(UNAVAILABLE)?;
            if current != generation
                || !grants.get(&key).is_some_and(|grant| {
                    grant.recipient_id == address && grant.permits_send(&current, Clock::now())
                })
            {
                return Err(UNAVAILABLE);
            }
            // Keep the grant locked through the managed write so a concurrent
            // revocation cannot finish between the check and the write.
            Ok(grants)
        })
        .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lookup_requires_permission_and_the_same_live_generation_before_expiry() {
        let now = Clock::now();
        let generation = Generation {
            pid: 100,
            started_at: 1,
        };
        let newer = Generation {
            started_at: 2,
            ..generation.clone()
        };
        let mut grant = Grant::new(uuid::Uuid::nil(), generation.clone());
        grant.issue(false, true, now, GRANT_LIFETIME);
        assert!(!grant.permits_lookup(&generation, now));
        assert!(grant.permits_send(&generation, now));
        assert!(!grant.permits_send(&newer, now));
        grant.issue(true, false, now, GRANT_LIFETIME);
        assert!(grant.permits_lookup(
            &generation,
            Clock {
                monotonic: now.monotonic + GRANT_LIFETIME - Duration::from_millis(1),
                wall: now.wall + GRANT_LIFETIME - Duration::from_millis(1),
            }
        ));
        assert!(!grant.permits_lookup(
            &generation,
            Clock {
                monotonic: now.monotonic + GRANT_LIFETIME,
                ..now
            }
        ));
        assert!(!grant.permits_lookup(
            &generation,
            Clock {
                wall: now.wall + GRANT_LIFETIME,
                ..now
            }
        ));
        assert!(!grant.permits_lookup(&newer, now));
        let later = Clock {
            monotonic: now.monotonic + Duration::from_secs(10),
            wall: now.wall + Duration::from_secs(10),
        };
        grant.issue(true, false, later, GRANT_LIFETIME);
        let after_send_expiry = Clock {
            monotonic: now.monotonic + GRANT_LIFETIME,
            wall: now.wall + GRANT_LIFETIME,
        };
        assert!(grant.permits_lookup(&generation, after_send_expiry));
        assert!(!grant.permits_send(&generation, after_send_expiry));
        grant.send = None;
        assert!(!grant.permits_send(&generation, now));
    }
}
