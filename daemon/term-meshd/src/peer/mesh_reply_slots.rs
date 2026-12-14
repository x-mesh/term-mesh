//! Reply slots on the host that received a mesh request.
//!
//! When the sending host offers one answer and the app here can route back
//! to it, the app records a slot before it delivers the request. The slot
//! names the sending host's verified fingerprint and the registered host key
//! this app opens a route with. Another host cannot replace it before its
//! deadline. `tm-agent mesh-reply` reads it to know where
//! the answer goes; the sending host alone decides whether the answer is
//! still allowed, so a slot stays until its deadline and is never spent here.
//!
//! Slots live in this daemon's memory only, like the grants they pair with.

use std::collections::HashMap;
use std::sync::LazyLock;
use std::time::Duration;

use serde::Deserialize;
use serde_json::{json, Value};
use tokio::sync::Mutex;

use super::mesh_publications::Clock;

const MAX_TTL: Duration = Duration::from_secs(60 * 60);
const MAX_SLOTS: usize = 4096;

#[derive(Debug)]
struct Slot {
    /// The request id as the sender spelled it; lookups ignore case.
    request_id: String,
    peer_fingerprint: [u8; 32],
    route_host_key: String,
    deadline: Clock,
}

type Key = (uuid::Uuid, String);

#[derive(Default)]
struct Store {
    slots: HashMap<Key, Slot>,
}

/// Both clocks must agree the deadline is ahead, as for grants.
fn active(now: Clock, deadline: Clock) -> bool {
    now.monotonic < deadline.monotonic && now.wall < deadline.wall
}

impl Store {
    /// The first sending host to record a key keeps it until the deadline.
    /// A request id is not secret, so a record from another host must not
    /// move the answer's route; the same host recording again only renews.
    fn record(&mut self, key: Key, slot: Slot, now: Clock) -> Result<(), &'static str> {
        self.slots.retain(|_, slot| active(now, slot.deadline));
        match self.slots.get(&key) {
            Some(existing) if existing.peer_fingerprint != slot.peer_fingerprint => {
                return Err("reply_slot_conflict")
            }
            None if self.slots.len() >= MAX_SLOTS => return Err("reply_slot_full"),
            _ => {}
        }
        self.slots.insert(key, slot);
        Ok(())
    }

    fn get(&self, key: &Key, now: Clock) -> Result<&Slot, &'static str> {
        let slot = self.slots.get(key).ok_or("reply_slot_not_found")?;
        if active(now, slot.deadline) {
            Ok(slot)
        } else {
            Err("reply_slot_expired")
        }
    }
}

static SLOTS: LazyLock<Mutex<Store>> = LazyLock::new(|| Mutex::new(Store::default()));

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    request_id: String,
    agent_id: String,
    peer_fingerprint: String,
    route_host_key: String,
    ttl_seconds: u64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Get {
    request_id: String,
    agent_id: String,
}

fn refused(reason: &str) -> Value {
    json!({ "reason": reason })
}

fn key(request_id: &str, agent_id: &str) -> Option<Key> {
    let request = uuid::Uuid::parse_str(request_id).ok()?;
    (!agent_id.trim().is_empty()).then(|| (request, agent_id.to_owned()))
}

fn expires_at_ms(deadline: Clock) -> u64 {
    deadline
        .wall
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| since.as_millis() as u64)
}

fn record_at(store: &mut Store, params: Value, now: Clock) -> Value {
    let Ok(request) = serde_json::from_value::<Record>(params) else {
        return refused("invalid_params");
    };
    let Some(key) = key(&request.request_id, &request.agent_id) else {
        return refused("invalid_params");
    };
    let Ok(peer_fingerprint) = super::mesh_publications::fingerprint(&request.peer_fingerprint)
    else {
        return refused("invalid_peer_fingerprint");
    };
    let ttl = Duration::from_secs(request.ttl_seconds);
    if ttl.is_zero() || ttl > MAX_TTL || request.route_host_key.trim().is_empty() {
        return refused("invalid_params");
    }
    let deadline = Clock {
        monotonic: now.monotonic + ttl,
        wall: now.wall + ttl,
    };
    let slot = Slot {
        request_id: request.request_id,
        peer_fingerprint,
        route_host_key: request.route_host_key,
        deadline,
    };
    match store.record(key, slot, now) {
        Ok(()) => json!({ "expires_at_ms": expires_at_ms(deadline) }),
        Err(reason) => refused(reason),
    }
}

fn get_at(store: &Store, params: Value, now: Clock) -> Value {
    let Some(key) = serde_json::from_value::<Get>(params)
        .ok()
        .and_then(|request| key(&request.request_id, &request.agent_id))
    else {
        return refused("invalid_params");
    };
    match store.get(&key, now) {
        Ok(slot) => json!({
            "request_id": slot.request_id,
            "peer_fingerprint": hex::encode(slot.peer_fingerprint),
            "route_host_key": slot.route_host_key,
            "expires_at_ms": expires_at_ms(slot.deadline),
        }),
        Err(reason) => refused(reason),
    }
}

/// `team.mesh.reply_slot.record`, called by the app before it delivers a
/// request that offered an answer. Answers `{expires_at_ms}` or `{reason}`.
pub(crate) async fn record(params: Value) -> Value {
    record_at(&mut *SLOTS.lock().await, params, Clock::now())
}

/// `team.mesh.reply_slot.get`, read by `mesh-reply`. Answers
/// `{request_id, peer_fingerprint, route_host_key, expires_at_ms}` or
/// `{reason}`.
pub(crate) async fn get(params: Value) -> Value {
    get_at(&*SLOTS.lock().await, params, Clock::now())
}

#[cfg(test)]
mod tests {
    use super::*;

    const REQUEST: &str = "44DCECC3-DB10-43B1-AEF4-3145D61C293D";

    fn fp() -> String {
        "ab".repeat(32)
    }

    fn record_params(ttl: u64) -> Value {
        json!({"request_id": REQUEST, "agent_id": "instance-a", "peer_fingerprint": fp(),
               "route_host_key": "key:a", "ttl_seconds": ttl})
    }

    fn after(now: Clock, secs: u64) -> Clock {
        Clock {
            monotonic: now.monotonic + Duration::from_secs(secs),
            wall: now.wall + Duration::from_secs(secs),
        }
    }

    #[test]
    fn a_slot_answers_with_the_original_request_spelling_until_its_deadline() {
        let mut store = Store::default();
        let now = Clock::now();
        assert!(record_at(&mut store, record_params(60), now)["expires_at_ms"].is_u64());
        let lower = json!({"request_id": REQUEST.to_lowercase(), "agent_id": "instance-a"});
        let slot = get_at(&store, lower.clone(), after(now, 59));
        assert_eq!(slot["request_id"], REQUEST);
        assert_eq!(slot["peer_fingerprint"], fp());
        assert_eq!(slot["route_host_key"], "key:a");
        assert_eq!(
            get_at(&store, lower, after(now, 60))["reason"],
            "reply_slot_expired"
        );
        let other = json!({"request_id": REQUEST, "agent_id": "instance-b"});
        assert_eq!(get_at(&store, other, now)["reason"], "reply_slot_not_found");
    }

    #[test]
    fn another_host_cannot_take_over_a_slot_but_the_same_host_can_renew_it() {
        let mut store = Store::default();
        let now = Clock::now();
        assert!(record_at(&mut store, record_params(60), now)
            .get("reason")
            .is_none());
        let mut intruder = record_params(600);
        intruder["peer_fingerprint"] = json!("cd".repeat(32));
        intruder["route_host_key"] = json!("key:intruder");
        assert_eq!(
            record_at(&mut store, intruder.clone(), now)["reason"],
            "reply_slot_conflict"
        );
        let get = json!({"request_id": REQUEST, "agent_id": "instance-a"});
        assert_eq!(get_at(&store, get.clone(), now)["route_host_key"], "key:a");
        assert_eq!(get_at(&store, get.clone(), now)["peer_fingerprint"], fp());

        let mut renewed = record_params(120);
        renewed["request_id"] = json!(REQUEST.to_lowercase());
        assert!(record_at(&mut store, renewed, after(now, 30))
            .get("reason")
            .is_none());
        assert_eq!(
            get_at(&store, get.clone(), after(now, 149))["route_host_key"],
            "key:a"
        );

        // Once the first slot is over, the key is free again.
        assert!(record_at(&mut store, intruder, after(now, 150))
            .get("reason")
            .is_none());
        assert_eq!(
            get_at(&store, get, after(now, 150))["route_host_key"],
            "key:intruder"
        );
    }

    /// The same sending host may renew its slot through another registered
    /// route (its address changed); the answer then takes the newest route,
    /// and the deadline moves with it.
    #[test]
    fn the_same_host_renewing_through_another_route_moves_the_answer_route() {
        let mut store = Store::default();
        let now = Clock::now();
        assert!(record_at(&mut store, record_params(60), now)
            .get("reason")
            .is_none());
        let mut moved = record_params(120);
        moved["route_host_key"] = json!("key:a-new-address");
        assert!(record_at(&mut store, moved, after(now, 30))
            .get("reason")
            .is_none());
        let get = json!({"request_id": REQUEST, "agent_id": "instance-a"});
        let slot = get_at(&store, get.clone(), after(now, 100));
        assert_eq!(slot["route_host_key"], "key:a-new-address");
        assert_eq!(slot["peer_fingerprint"], fp());
        assert_eq!(
            get_at(&store, get, after(now, 150))["reason"],
            "reply_slot_expired"
        );
    }

    #[test]
    fn record_refuses_bad_fields() {
        let mut store = Store::default();
        let now = Clock::now();
        for (field, value) in [
            ("ttl_seconds", json!(0)),
            ("ttl_seconds", json!(3601)),
            ("request_id", json!("not-a-uuid")),
            ("agent_id", json!(" ")),
            ("route_host_key", json!("")),
            ("peer_fingerprint", json!("short")),
            ("extra", json!(1)),
        ] {
            let mut params = record_params(60);
            params[field] = value;
            assert!(
                record_at(&mut store, params, now)["reason"].is_string(),
                "{field}"
            );
        }
        assert!(store.slots.is_empty());
    }

    #[test]
    fn expired_slots_make_room_and_a_full_store_refuses() {
        let mut store = Store::default();
        let now = Clock::now();
        for index in 0..MAX_SLOTS {
            let mut params = record_params(1);
            params["agent_id"] = json!(format!("agent-{index}"));
            assert!(record_at(&mut store, params, now).get("reason").is_none());
        }
        assert_eq!(
            record_at(&mut store, record_params(60), now)["reason"],
            "reply_slot_full"
        );
        assert!(record_at(&mut store, record_params(60), after(now, 1))
            .get("reason")
            .is_none());
        assert_eq!(store.slots.len(), 1);
    }
}
