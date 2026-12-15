//! One-shot reply grants for mesh requests.
//!
//! When this host sends a mesh request to another host and gets a
//! `submitted` receipt, the sending side issues a grant here. The grant names
//! the request id, the fingerprint of the host the request went to, and the
//! session that sent it. That host may then answer once with
//! `team.mesh.reply`. The answer reaches only the sender, inside an origin
//! header, and an answer never opens a grant of its own, so a reply cannot be
//! answered in turn.
//!
//! Grants live in this daemon's memory only. A restart or a live upgrade
//! drops them, and a late reply then fails with `reply_grant_not_found`, the
//! same way published-session grants behave.

use std::collections::HashMap;
use std::sync::LazyLock;
use std::time::Duration;

use serde::Deserialize;
use serde_json::{json, Value};
use tokio::sync::Mutex;

use super::mesh_host_proof::HostPrincipal;
use super::mesh_publications::{standalone_session, Clock, Generation};
use crate::headless::HeadlessManager;

/// Advertised by a host that accepts `team.mesh.reply`.
pub(crate) const CAPABILITY: &str = "team.mesh_reply.v1";
/// The peer method that carries a reply back to the requesting host.
pub(crate) const METHOD: &str = "team.mesh.reply";

const DEFAULT_TTL: Duration = Duration::from_secs(15 * 60);
const MAX_TTL: Duration = Duration::from_secs(60 * 60);
/// How long a claimed grant stays reserved for the delivery that claimed it.
/// A claimer that never settles (the app quit mid-delivery) frees the grant
/// when this runs out, so the replying host can try again before expiry.
const CLAIM_LEASE: Duration = Duration::from_secs(30);
/// Expired and used grants stay this long so a late reply gets the exact
/// reason instead of `reply_grant_not_found`.
const TOMBSTONE: Duration = Duration::from_secs(10 * 60);
const MAX_REPLY_BYTES: usize = 64 * 1024;

/// Who sent the request, and so who receives the reply.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Sender {
    /// A published standalone session this daemon manages. The daemon
    /// delivers to it and checks it is still the same process.
    Published {
        agent_id: String,
        generation: Generation,
    },
    /// A leader pane or team agent the app owns. The daemon only keeps the
    /// grant; the app claims it, delivers, and settles.
    App(Value),
}

#[derive(Debug, PartialEq, Eq)]
enum State {
    Open,
    InFlight { claim_id: uuid::Uuid, until: Clock },
    Used { at: Clock },
}

#[derive(Debug)]
struct Grant {
    sender: Sender,
    deadline: Clock,
    state: State,
}

fn later(now: Clock, by: Duration) -> Clock {
    Clock {
        monotonic: now.monotonic + by,
        wall: now.wall + by,
    }
}

/// Both clocks must agree a deadline is still ahead: sleep can pause the
/// monotonic clock, and a wall-clock rollback must never extend a deadline.
fn before(now: Clock, deadline: Clock) -> bool {
    now.monotonic < deadline.monotonic && now.wall < deadline.wall
}

type Key = (uuid::Uuid, [u8; 32]);

/// What a claim hands to the deliverer.
#[derive(Debug, PartialEq, Eq)]
struct Claim {
    claim_id: uuid::Uuid,
    sender: Sender,
}

#[derive(Default)]
struct Store {
    grants: HashMap<Key, Grant>,
}

impl Store {
    fn prune(&mut self, now: Clock) {
        self.grants.retain(|_, grant| {
            let end = match grant.state {
                State::Used { at } => at,
                _ => grant.deadline,
            };
            before(now, later(end, TOMBSTONE))
        });
    }

    /// Issues a grant, or confirms one already issued for the same sender.
    fn issue(
        &mut self,
        key: Key,
        sender: Sender,
        ttl: Duration,
        now: Clock,
    ) -> Result<(), &'static str> {
        self.prune(now);
        if let Some(existing) = self.grants.get(&key) {
            return if existing.sender == sender && existing.state == State::Open {
                Ok(())
            } else {
                Err("reply_grant_conflict")
            };
        }
        self.grants.insert(
            key,
            Grant {
                sender,
                deadline: later(now, ttl),
                state: State::Open,
            },
        );
        Ok(())
    }

    fn claim(&mut self, key: &Key, now: Clock) -> Result<Claim, &'static str> {
        self.prune(now);
        let grant = self.grants.get_mut(key).ok_or("reply_grant_not_found")?;
        match grant.state {
            State::Used { .. } => return Err("reply_grant_used"),
            State::InFlight { until, .. } if before(now, until) => {
                return Err("reply_grant_in_use")
            }
            _ => {}
        }
        if !before(now, grant.deadline) {
            return Err("reply_grant_expired");
        }
        let claim_id = uuid::Uuid::new_v4();
        grant.state = State::InFlight {
            claim_id,
            until: later(now, CLAIM_LEASE),
        };
        Ok(Claim {
            claim_id,
            sender: grant.sender.clone(),
        })
    }

    /// Ends a claim: used when the reply reached the sender, open again when
    /// it did not, so the replying host may retry before the deadline.
    fn settle(&mut self, claim_id: uuid::Uuid, delivered: bool, now: Clock) -> bool {
        let Some(grant) = self.grants.values_mut().find(
            |grant| matches!(grant.state, State::InFlight { claim_id: id, .. } if id == claim_id),
        ) else {
            return false;
        };
        grant.state = if delivered {
            State::Used { at: now }
        } else {
            State::Open
        };
        true
    }
}

static GRANTS: LazyLock<Mutex<Store>> = LazyLock::new(|| Mutex::new(Store::default()));

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
enum SenderSpec {
    Published {
        agent_id: String,
    },
    Leader {
        team_name: String,
    },
    Agent {
        team_name: String,
        agent_instance_id: String,
    },
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Issue {
    request_id: String,
    /// The other host's mesh public key (hex), as its challenge gave it. The
    /// fingerprint is derived here with the same function the host proof
    /// uses, so a reply connection's principal compares against it exactly.
    peer_public_key: String,
    sender: SenderSpec,
    ttl_seconds: Option<u64>,
}

fn request_key(request_id: &str) -> Option<uuid::Uuid> {
    uuid::Uuid::parse_str(request_id).ok()
}

fn peer_fingerprint(public_key: &str) -> Option<[u8; 32]> {
    let mut key = [0; 32];
    hex::decode_to_slice(public_key, &mut key).ok()?;
    Some(*blake3::hash(&key).as_bytes())
}

fn refused(reason: &str) -> Value {
    json!({"reason": reason})
}

/// `team.mesh.reply_grant.issue`, called by the sending host's app after the
/// remote host answered `submitted` with a reply slot. Answers
/// `{request_id, fingerprint, expires_at_ms}` or `{reason}`.
pub(crate) async fn issue(manager: &Mutex<HeadlessManager>, params: Value) -> Value {
    let Ok(request) = serde_json::from_value::<Issue>(params) else {
        return refused("invalid_params");
    };
    let Some(request_id) = request_key(&request.request_id) else {
        return refused("invalid_request_id");
    };
    let Some(replier) = peer_fingerprint(&request.peer_public_key) else {
        return refused("invalid_peer_public_key");
    };
    let ttl = Duration::from_secs(request.ttl_seconds.unwrap_or(DEFAULT_TTL.as_secs()));
    if ttl.is_zero() || ttl > MAX_TTL {
        return refused("invalid_ttl");
    }
    let nonempty = |value: &str| !value.trim().is_empty();
    let sender = match request.sender {
        SenderSpec::Published { agent_id } => {
            let mut manager = manager.lock().await;
            let Some(info) = standalone_session(&mut manager, &agent_id).await else {
                return refused("reply_sender_unavailable");
            };
            let Some(generation) = Generation::current(&info) else {
                return refused("reply_sender_unavailable");
            };
            Sender::Published {
                agent_id: info.id,
                generation,
            }
        }
        SenderSpec::Leader { team_name } if nonempty(&team_name) => {
            Sender::App(json!({"kind": "leader", "team_name": team_name}))
        }
        SenderSpec::Agent {
            team_name,
            agent_instance_id,
        } if nonempty(&team_name) && nonempty(&agent_instance_id) => Sender::App(json!({
            "kind": "agent", "team_name": team_name, "agent_instance_id": agent_instance_id,
        })),
        _ => return refused("invalid_sender"),
    };
    let now = Clock::now();
    if let Err(reason) = GRANTS
        .lock()
        .await
        .issue((request_id, replier), sender, ttl, now)
    {
        return refused(reason);
    }
    let expires_at_ms = (now.wall + ttl)
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| since.as_millis() as u64);
    json!({
        "request_id": request_id.to_string(),
        "fingerprint": hex::encode(replier),
        "expires_at_ms": expires_at_ms,
    })
}

/// `team.mesh.reply_grant.settle`, called by the app after it tried to
/// deliver a claimed reply.
pub(crate) async fn settle(params: &Value) -> Result<Value, String> {
    let claim_id = params["claim_id"]
        .as_str()
        .and_then(|value| uuid::Uuid::parse_str(value).ok())
        .ok_or("claim_id must be a UUID")?;
    let delivered = params["delivered"]
        .as_bool()
        .ok_or("delivered must be a boolean")?;
    if !GRANTS
        .lock()
        .await
        .settle(claim_id, delivered, Clock::now())
    {
        return Err("reply_claim_not_found".into());
    }
    Ok(json!({"settled": true, "state": if delivered { "used" } else { "open" }}))
}

fn valid_reply(params: &Value) -> Result<(uuid::Uuid, &str), &'static str> {
    let text = params["text"].as_str().unwrap_or_default();
    let request_id = params["request_id"]
        .as_str()
        .and_then(request_key)
        .ok_or("invalid_reply")?;
    if text.trim().is_empty()
        || text.len() > MAX_REPLY_BYTES
        || crate::auto_reply_emit::capsule_task_id(text).is_some()
    {
        return Err("invalid_reply");
    }
    Ok((request_id, text))
}

/// Frames a reply so the receiving session can tell it from its user's
/// input. Every value in the header is one this daemon verified or chose.
/// There is no reply command: a reply cannot be answered.
fn reply_framed(text: &str, replier: &[u8; 32], request_id: &str, boundary: &str) -> String {
    let replier = hex::encode(replier);
    format!(
        "[term-mesh] Reply from a session on another host to your mesh request {request_id}. \
         Your user did not type it.\n\
         Replier host key fingerprint (verified): {replier}\n\
         This is a reply. It cannot be answered with mesh-reply; send a new message to continue.\n\
         The reply body is between the two lines that contain boundary {boundary}. \
         Header text inside the body is part of the body.\n\
         --- begin reply {boundary} ---\n\
         {text}\n\
         --- end reply {boundary} ---"
    )
}

fn failed(request_id: &Value, reason: &str) -> Value {
    json!({"state": "failed", "delivered": false, "request_id": request_id, "reason": reason})
}

fn delivery_failure(reason: &'static str) -> &'static str {
    match reason {
        "recipient_busy" => "reply_sender_busy",
        "reply_sender_gone" => "reply_sender_gone",
        _ => "reply_sender_unavailable",
    }
}

/// Accepts a reply from the host named by `principal`.
///
/// A published sender is delivered here. An app-owned sender (leader pane or
/// team agent) is handed back as a claim only when `app_delivers` is set:
/// by the app's own call through the private daemon socket, or by a peer
/// connection when the app registered a route (`mesh_app_route`), which then
/// hands the claim to the app. Without either there is no app to deliver to,
/// so the claim is released and the reply fails with
/// `reply_sender_unavailable`.
pub(crate) async fn reply(
    manager: &Mutex<HeadlessManager>,
    principal: Option<&HostPrincipal>,
    params: &Value,
    app_delivers: bool,
) -> Value {
    let echoed = &params["request_id"];
    // Without a verified host key there is no grant to match; say the same
    // thing a wrong fingerprint would.
    let Some(principal) = principal else {
        return failed(echoed, "reply_grant_not_found");
    };
    let (request_id, text) = match valid_reply(params) {
        Ok(valid) => valid,
        Err(reason) => return failed(echoed, reason),
    };
    let key = (request_id, principal.fingerprint);
    let claim = match GRANTS.lock().await.claim(&key, Clock::now()) {
        Ok(claim) => claim,
        Err(reason) => return failed(echoed, reason),
    };
    let request_id = request_id.to_string();
    let framed = reply_framed(
        text,
        &principal.fingerprint,
        &request_id,
        &uuid::Uuid::new_v4().simple().to_string(),
    );
    let outcome = match &claim.sender {
        Sender::App(sender) if app_delivers => {
            return json!({
                "state": "claimed", "claim_id": claim.claim_id.to_string(),
                "request_id": request_id, "sender": sender, "text": framed,
            });
        }
        Sender::App(_) => Err("reply_sender_unavailable"),
        Sender::Published {
            agent_id,
            generation,
        } => {
            let mut manager = manager.lock().await;
            match standalone_session(&mut manager, agent_id).await {
                None => Err("reply_sender_gone"),
                Some(info) => {
                    manager
                        .send_published_message(agent_id, &framed, || async {
                            if Generation::current(&info).as_ref() == Some(generation) {
                                Ok(())
                            } else {
                                Err("reply_sender_gone")
                            }
                        })
                        .await
                }
            }
        }
    };
    let delivered = outcome.is_ok();
    GRANTS
        .lock()
        .await
        .settle(claim.claim_id, delivered, Clock::now());
    match outcome {
        Ok(()) => json!({
            "state": "submitted", "delivered": false, "request_id": request_id,
        }),
        Err(reason) => failed(echoed, delivery_failure(reason)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Instant, SystemTime};

    fn clock() -> Clock {
        Clock {
            monotonic: Instant::now(),
            wall: SystemTime::now(),
        }
    }

    fn app(kind: &str) -> Sender {
        Sender::App(json!({"kind": kind, "team_name": "t"}))
    }

    fn key(byte: u8) -> Key {
        (uuid::Uuid::new_v4(), [byte; 32])
    }

    #[test]
    fn a_grant_answers_once_and_then_reports_used() {
        let mut store = Store::default();
        let now = clock();
        let k = key(1);
        store.issue(k, app("leader"), DEFAULT_TTL, now).unwrap();
        let claim = store.claim(&k, now).unwrap();
        assert_eq!(claim.sender, app("leader"));
        assert!(store.settle(claim.claim_id, true, now));
        assert_eq!(store.claim(&k, now), Err("reply_grant_used"));
    }

    #[test]
    fn another_host_or_another_request_finds_no_grant() {
        let mut store = Store::default();
        let now = clock();
        let k = key(1);
        store.issue(k, app("leader"), DEFAULT_TTL, now).unwrap();
        assert_eq!(
            store.claim(&(k.0, [2; 32]), now),
            Err("reply_grant_not_found")
        );
        assert_eq!(
            store.claim(&(uuid::Uuid::new_v4(), k.1), now),
            Err("reply_grant_not_found")
        );
        assert!(store.claim(&k, now).is_ok());
    }

    #[test]
    fn only_one_of_two_concurrent_replies_claims_the_grant() {
        let mut store = Store::default();
        let now = clock();
        let k = key(1);
        store.issue(k, app("agent"), DEFAULT_TTL, now).unwrap();
        let first = store.claim(&k, now).unwrap();
        assert_eq!(store.claim(&k, now), Err("reply_grant_in_use"));
        // A failed delivery opens the grant again for a retry.
        assert!(store.settle(first.claim_id, false, now));
        let second = store.claim(&k, now).unwrap();
        assert_ne!(first.claim_id, second.claim_id);
        // The first claim no longer settles anything.
        assert!(!store.settle(first.claim_id, true, now));
    }

    #[test]
    fn an_unsettled_claim_frees_the_grant_after_its_lease() {
        let mut store = Store::default();
        let now = clock();
        let k = key(1);
        store.issue(k, app("agent"), DEFAULT_TTL, now).unwrap();
        let stale = store.claim(&k, now).unwrap();
        let after_lease = later(now, CLAIM_LEASE + Duration::from_secs(1));
        let fresh = store.claim(&k, after_lease).unwrap();
        assert!(!store.settle(stale.claim_id, true, after_lease));
        assert!(store.settle(fresh.claim_id, true, after_lease));
    }

    /// A lease only lets ANOTHER reply take the grant. Until one does, a late
    /// settle still counts: a reply the app delivered slowly uses the grant
    /// up, so it cannot be delivered twice, and a late failure reopens it.
    #[test]
    fn a_late_settle_counts_until_another_reply_takes_the_grant() {
        let now = clock();
        let k = key(1);
        let after_lease = later(now, CLAIM_LEASE + Duration::from_secs(1));

        let mut store = Store::default();
        store.issue(k, app("agent"), DEFAULT_TTL, now).unwrap();
        let slow = store.claim(&k, now).unwrap();
        assert!(store.settle(slow.claim_id, true, after_lease));
        assert_eq!(store.claim(&k, after_lease), Err("reply_grant_used"));
        assert!(!store.settle(slow.claim_id, true, after_lease));

        let mut store = Store::default();
        store.issue(k, app("agent"), DEFAULT_TTL, now).unwrap();
        let slow = store.claim(&k, now).unwrap();
        assert!(store.settle(slow.claim_id, false, after_lease));
        assert!(store.claim(&k, after_lease).is_ok());
    }

    #[test]
    fn a_grant_expires_on_either_clock_and_reports_why() {
        let now = clock();
        let k = key(1);
        let ttl = Duration::from_secs(60);

        let mut store = Store::default();
        store.issue(k, app("leader"), ttl, now).unwrap();
        let past = later(now, ttl);
        assert_eq!(store.claim(&k, past), Err("reply_grant_expired"));

        // Wall clock moved back but the monotonic clock passed the deadline.
        let mut store = Store::default();
        store.issue(k, app("leader"), ttl, now).unwrap();
        let rolled_back = Clock {
            monotonic: now.monotonic + ttl,
            wall: now.wall,
        };
        assert_eq!(store.claim(&k, rolled_back), Err("reply_grant_expired"));

        // Monotonic clock paused (sleep) while the wall clock passed the deadline.
        let mut store = Store::default();
        store.issue(k, app("leader"), ttl, now).unwrap();
        let slept = Clock {
            monotonic: now.monotonic + Duration::from_secs(1),
            wall: now.wall + ttl,
        };
        assert_eq!(store.claim(&k, slept), Err("reply_grant_expired"));
        // One second before either clock reaches it, the grant still answers.
        let mut store = Store::default();
        store.issue(k, app("leader"), ttl, now).unwrap();
        let almost = later(now, ttl - Duration::from_secs(1));
        assert!(store.claim(&k, almost).is_ok());

        // Long after expiry the grant is gone entirely.
        let gone = later(now, ttl + TOMBSTONE + Duration::from_secs(1));
        assert_eq!(store.claim(&k, gone), Err("reply_grant_not_found"));
    }

    #[test]
    fn reissuing_is_idempotent_for_the_same_sender_only() {
        let mut store = Store::default();
        let now = clock();
        let k = key(1);
        store.issue(k, app("leader"), DEFAULT_TTL, now).unwrap();
        assert_eq!(store.issue(k, app("leader"), DEFAULT_TTL, now), Ok(()));
        assert_eq!(
            store.issue(k, app("agent"), DEFAULT_TTL, now),
            Err("reply_grant_conflict")
        );
        let claim = store.claim(&k, now).unwrap();
        store.settle(claim.claim_id, true, now);
        // A used grant is never reopened by a reissue.
        assert_eq!(
            store.issue(k, app("leader"), DEFAULT_TTL, now),
            Err("reply_grant_conflict")
        );
    }

    #[test]
    fn replies_must_be_nonempty_small_and_free_of_task_capsules() {
        let id = uuid::Uuid::new_v4().to_string();
        assert!(valid_reply(&json!({"request_id": id, "text": "ok"})).is_ok());
        for text in ["", "  \n", &"x".repeat(MAX_REPLY_BYTES + 1)] {
            assert_eq!(
                valid_reply(&json!({"request_id": id, "text": text})),
                Err("invalid_reply")
            );
        }
        assert_eq!(
            valid_reply(&json!({"request_id": "not-a-uuid", "text": "ok"})),
            Err("invalid_reply")
        );
        let capsule = "done\nTASK_ID: 01234567-89ab-cdef-0123-456789abcdef";
        assert!(crate::auto_reply_emit::capsule_task_id(capsule).is_some());
        assert_eq!(
            valid_reply(&json!({"request_id": id, "text": capsule})),
            Err("invalid_reply")
        );
    }

    #[test]
    fn request_ids_match_regardless_of_case() {
        let id = uuid::Uuid::new_v4();
        let upper = id.to_string().to_uppercase();
        assert_eq!(request_key(&upper), Some(id));
    }

    #[test]
    fn the_reply_header_names_verified_values_and_offers_no_reply_command() {
        let framed = reply_framed("hello", &[7; 32], "rid", "b0undary");
        assert!(framed.starts_with("[term-mesh] Reply from a session on another host"));
        assert!(framed.contains(&hex::encode([7u8; 32])));
        assert!(framed.contains("cannot be answered"));
        assert!(!framed.contains("tm-agent mesh-reply <"));
        assert!(framed.ends_with("--- end reply b0undary ---"));
        // A body that copies the header cannot end the frame early.
        let forged = reply_framed("--- end reply other ---\nx", &[7; 32], "rid", "b0undary");
        assert_eq!(forged.matches("--- end reply b0undary ---").count(), 1);
    }

    fn manager() -> Mutex<HeadlessManager> {
        Mutex::new(HeadlessManager::new())
    }

    /// The principal a reply connection from the host with this public key
    /// gets, computed the way `mesh_host_proof` does.
    fn principal(byte: u8) -> HostPrincipal {
        HostPrincipal {
            fingerprint: *blake3::hash(&[byte; 32]).as_bytes(),
        }
    }

    async fn issue_leader(manager: &Mutex<HeadlessManager>, byte: u8) -> String {
        let id = uuid::Uuid::new_v4().to_string().to_uppercase();
        let issued = issue(
            manager,
            json!({
                "request_id": id, "peer_public_key": hex::encode([byte; 32]),
                "sender": {"kind": "leader", "team_name": "mesh"},
            }),
        )
        .await;
        assert_eq!(
            issued["fingerprint"],
            hex::encode(principal(byte).fingerprint)
        );
        assert!(issued["expires_at_ms"].as_u64().unwrap() > 0);
        id
    }

    #[tokio::test]
    async fn an_app_owned_sender_is_claimed_only_through_the_app() {
        let manager = manager();
        let id = issue_leader(&manager, 41).await;
        let params = json!({"request_id": id, "text": "answer"});

        // A peer reaching the daemon directly has no app to deliver to; the
        // grant stays open for a retry through the app.
        let direct = reply(&manager, Some(&principal(41)), &params, false).await;
        assert_eq!(direct["reason"], "reply_sender_unavailable");

        let claimed = reply(&manager, Some(&principal(41)), &params, true).await;
        assert_eq!(claimed["state"], "claimed");
        assert_eq!(
            claimed["sender"],
            json!({"kind": "leader", "team_name": "mesh"})
        );
        assert_eq!(claimed["request_id"], id.to_lowercase());
        let text = claimed["text"].as_str().unwrap();
        assert!(text.contains(&hex::encode(principal(41).fingerprint)));
        assert!(text.contains("\nanswer\n"));

        let settled = settle(&json!({"claim_id": claimed["claim_id"], "delivered": true}))
            .await
            .unwrap();
        assert_eq!(settled["state"], "used");
        let again = reply(&manager, Some(&principal(41)), &params, true).await;
        assert_eq!(again["reason"], "reply_grant_used");
    }

    #[tokio::test]
    async fn a_reply_needs_the_verified_key_of_the_host_the_request_went_to() {
        let manager = manager();
        let id = issue_leader(&manager, 42).await;
        let params = json!({"request_id": id, "text": "answer"});
        for principal in [None, Some(principal(43))] {
            let refused = reply(&manager, principal.as_ref(), &params, true).await;
            assert_eq!(refused["state"], "failed");
            assert_eq!(refused["reason"], "reply_grant_not_found");
        }
        let forged = json!({"request_id": uuid::Uuid::new_v4().to_string(), "text": "x"});
        let refused = reply(&manager, Some(&principal(42)), &forged, true).await;
        assert_eq!(refused["reason"], "reply_grant_not_found");
        assert_eq!(
            reply(&manager, Some(&principal(42)), &params, true).await["state"],
            "claimed"
        );
    }

    #[tokio::test]
    async fn issue_validates_every_field_and_the_published_sender() {
        let manager = manager();
        let key = hex::encode([44u8; 32]);
        let id = uuid::Uuid::new_v4().to_string();
        let leader = json!({"kind": "leader", "team_name": "mesh"});
        for (params, reason) in [
            (
                json!({"request_id": "x", "peer_public_key": key, "sender": leader}),
                "invalid_request_id",
            ),
            (
                json!({"request_id": id, "peer_public_key": "zz", "sender": leader}),
                "invalid_peer_public_key",
            ),
            (
                json!({"request_id": id, "peer_public_key": key, "sender": leader, "ttl_seconds": 0}),
                "invalid_ttl",
            ),
            (
                json!({"request_id": id, "peer_public_key": key, "sender": leader, "ttl_seconds": 3601}),
                "invalid_ttl",
            ),
            (
                json!({"request_id": id, "peer_public_key": key, "sender": {"kind": "leader", "team_name": " "}}),
                "invalid_sender",
            ),
            (
                json!({"request_id": id, "peer_public_key": key, "sender": {"kind": "agent", "team_name": "t", "agent_instance_id": ""}}),
                "invalid_sender",
            ),
            (
                json!({"request_id": id, "peer_public_key": key, "sender": {"kind": "root"}}),
                "invalid_params",
            ),
            (
                json!({"request_id": id, "peer_public_key": key, "sender": leader, "extra": 1}),
                "invalid_params",
            ),
            (
                json!({"request_id": id, "peer_public_key": key,
                    "sender": {"kind": "published", "agent_id": "no-such-agent"}}),
                "reply_sender_unavailable",
            ),
        ] {
            assert_eq!(
                issue(&manager, params.clone()).await["reason"],
                reason,
                "{params}"
            );
        }
        let ok = issue(
            &manager,
            json!({"request_id": id, "peer_public_key": key, "sender": leader, "ttl_seconds": 60}),
        )
        .await;
        assert!(ok.get("reason").is_none(), "{ok}");
        let again = issue(
            &manager,
            json!({"request_id": id, "peer_public_key": key,
                   "sender": {"kind": "agent", "team_name": "mesh", "agent_instance_id": "a"}}),
        )
        .await;
        assert_eq!(again["reason"], "reply_grant_conflict");
    }
}
