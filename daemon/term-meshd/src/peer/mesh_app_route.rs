//! The GUI app on this Mac as a team mesh recipient.
//!
//! A Mac app advertises this daemon's peer socket as its session owner, so a
//! mesh `team.send` from another host lands here even when its team lives in
//! the app. The app registers its control socket and a per-launch token with
//! `team.mesh.app_route.set`; a mesh send from a host-proved connection for a
//! team this daemon does not know is then forwarded there with
//! `team.mesh.send_team_for`. The app checks the token, so only this daemon
//! can hand it a verified host fingerprint, and it records the reply slot,
//! frames the message and answers the receipt exactly as for a direct peer.

use crate::app_socket::RpcFailure;
use serde_json::{json, Value};
use std::sync::LazyLock;
use tokio::sync::Mutex;

pub(crate) const FORWARD_METHOD: &str = "team.mesh.send_team_for";
const MAX_SOCKET_PATH: usize = 103;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Route {
    pub(crate) socket_path: String,
    pub(crate) token: String,
}

static ROUTE: LazyLock<Mutex<Option<Route>>> = LazyLock::new(|| Mutex::new(None));

fn refused(reason: &str) -> Value {
    json!({ "reason": reason })
}

fn parse_route(params: &Value) -> Result<Route, &'static str> {
    let socket_path = params["socket_path"].as_str().unwrap_or_default();
    if !socket_path.starts_with('/') || socket_path.len() > MAX_SOCKET_PATH {
        return Err("invalid_socket_path");
    }
    let token = params["token"].as_str().unwrap_or_default();
    if !(32..=128).contains(&token.len())
        || !token
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
    {
        return Err("invalid_token");
    }
    Ok(Route {
        socket_path: socket_path.to_owned(),
        token: token.to_owned(),
    })
}

/// `team.mesh.app_route.set`, called by the app on this Mac each time it
/// (re)connects to the daemon. The newest registration wins.
pub(crate) async fn set(params: &Value) -> Value {
    match parse_route(params) {
        Ok(route) => {
            tracing::info!(socket = %route.socket_path, "mesh app route registered");
            *ROUTE.lock().await = Some(route);
            json!({ "registered": true })
        }
        Err(reason) => {
            tracing::warn!(reason, "mesh app route refused");
            refused(reason)
        }
    }
}

pub(crate) async fn route() -> Option<Route> {
    ROUTE.lock().await.clone()
}

/// What the app receives: the mesh fields of the peer's `team.send`, the
/// fingerprint this connection proved, and the token. Nothing else the peer
/// sent is passed on.
pub(crate) fn forward_params(params: &Value, fingerprint: &[u8; 32], token: &str) -> Value {
    let mut forwarded = json!({
        "delivery_mode": "mesh",
        "verified_fingerprint": hex::encode(fingerprint),
        "route_token": token,
    });
    for key in ["team_name", "agent_id", "text", "request_id", "reply_offer"] {
        if let Some(value) = params.get(key).filter(|value| !value.is_null()) {
            forwarded[key] = value.clone();
        }
    }
    forwarded
}

/// The app's answer as this host's: its receipt on success, its own failure
/// otherwise. An app that is not running leaves the old answer, the team is
/// not here; a broken exchange may already have delivered, so it says so.
pub(crate) fn response(answer: Result<Value, RpcFailure>) -> Result<Value, (String, String)> {
    match answer {
        Ok(receipt) => Ok(receipt),
        Err(RpcFailure::Rpc { code, message }) => Err((code, message)),
        Err(RpcFailure::Unavailable(_)) => {
            Err(("mesh_send_failed".to_owned(), "team_not_found".to_owned()))
        }
        Err(RpcFailure::Transport(_)) => Err((
            "mesh_send_failed".to_owned(),
            "mesh_transport_unavailable".to_owned(),
        )),
    }
}

/// Serializes tests that touch the one process-wide route.
#[cfg(test)]
pub(crate) static TEST_ROUTE_LOCK: Mutex<()> = Mutex::const_new(());

#[cfg(test)]
pub(crate) async fn clear_for_tests() {
    *ROUTE.lock().await = None;
}

#[cfg(test)]
mod tests {
    use super::*;

    fn token() -> String {
        "t".repeat(40)
    }

    #[test]
    fn a_route_needs_an_absolute_socket_and_a_long_plain_token() {
        let ok = parse_route(&json!({"socket_path": "/tmp/tm.sock", "token": token()}));
        assert_eq!(ok.unwrap().socket_path, "/tmp/tm.sock");
        for (params, reason) in [
            (
                json!({"socket_path": "tm.sock", "token": token()}),
                "invalid_socket_path",
            ),
            (
                json!({"socket_path": format!("/{}", "a".repeat(103)), "token": token()}),
                "invalid_socket_path",
            ),
            (json!({"token": token()}), "invalid_socket_path"),
            (
                json!({"socket_path": "/tmp/tm.sock", "token": "short"}),
                "invalid_token",
            ),
            (
                json!({"socket_path": "/tmp/tm.sock", "token": format!("{} x", token())}),
                "invalid_token",
            ),
            (json!({"socket_path": "/tmp/tm.sock"}), "invalid_token"),
        ] {
            assert_eq!(parse_route(&params), Err(reason), "{params}");
        }
    }

    #[test]
    fn the_app_gets_only_the_mesh_fields_and_the_proved_fingerprint() {
        let peer = json!({
            "delivery_mode": "mesh", "team_name": "t", "agent_id": "a", "text": "hi",
            "request_id": "44DCECC3-DB10-43B1-AEF4-3145D61C293D",
            "reply_offer": {"ttl_seconds": 60},
            "verified_fingerprint": "forged", "route_token": "forged", "scope": "published",
            "sender": {"kind": "leader"},
        });
        let forwarded = forward_params(&peer, &[7; 32], &token());
        assert_eq!(forwarded["verified_fingerprint"], hex::encode([7u8; 32]));
        assert_eq!(forwarded["route_token"], token());
        assert_eq!(forwarded["reply_offer"], json!({"ttl_seconds": 60}));
        assert_eq!(forwarded["request_id"], peer["request_id"]);
        assert!(forwarded.get("scope").is_none());
        assert!(forwarded.get("sender").is_none());
        let keys: Vec<&String> = forwarded.as_object().unwrap().keys().collect();
        assert_eq!(keys.len(), 8, "{keys:?}");
    }

    #[test]
    fn the_answer_keeps_the_apps_receipt_and_its_failures() {
        let receipt = json!({"state": "submitted", "reply_slot": {"ttl_seconds": 60}});
        assert_eq!(response(Ok(receipt.clone())), Ok(receipt));
        assert_eq!(
            response(Err(RpcFailure::Rpc {
                code: "mesh_send_failed".into(),
                message: "recipient_not_found".into()
            })),
            Err(("mesh_send_failed".into(), "recipient_not_found".into()))
        );
        assert_eq!(
            response(Err(RpcFailure::Unavailable("no app".into()))),
            Err(("mesh_send_failed".into(), "team_not_found".into()))
        );
        assert_eq!(
            response(Err(RpcFailure::Transport("eof".into()))),
            Err((
                "mesh_send_failed".into(),
                "mesh_transport_unavailable".into()
            ))
        );
    }

    #[tokio::test]
    async fn the_newest_registration_wins_and_a_bad_one_changes_nothing() {
        let _route = TEST_ROUTE_LOCK.lock().await;
        clear_for_tests().await;
        assert_eq!(
            set(&json!({"socket_path": "/tmp/a.sock", "token": token()})).await["registered"],
            true
        );
        assert_eq!(
            set(&json!({"socket_path": "relative", "token": token()})).await["reason"],
            "invalid_socket_path"
        );
        assert_eq!(route().await.unwrap().socket_path, "/tmp/a.sock");
        set(&json!({"socket_path": "/tmp/b.sock", "token": token()})).await;
        assert_eq!(route().await.unwrap().socket_path, "/tmp/b.sock");
        clear_for_tests().await;
    }
}
