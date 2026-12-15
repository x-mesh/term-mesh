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
pub(crate) const REPLY_METHOD: &str = "team.mesh.reply_deliver";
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
            ROUTE_SET.notify_waiters();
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

static ROUTE_SET: LazyLock<tokio::sync::Notify> = LazyLock::new(tokio::sync::Notify::new);

/// How long a proved send waits for an app route that is not there yet.
///
/// The route lives only in this process, so a restarted daemon starts
/// without it, and the app puts it back only when it reconnects (its retry
/// waits 1 s, then 2 s, then 5 s) or when a Hello names this daemon. A host
/// that kept this daemon's socket reaches it first, so failing at once would
/// lose a send the app was about to be able to take.
pub(crate) const ROUTE_WAIT: std::time::Duration = std::time::Duration::from_secs(5);

/// The app route, waiting up to `wait` for a registration when none is held.
pub(crate) async fn route_within(wait: std::time::Duration) -> Option<Route> {
    route_within_after_check(wait, || async {}).await
}

/// `route_within` with a step between the check and the wait, where a test
/// lands a registration in the window a lost wakeup would need.
async fn route_within_after_check<F, Fut>(
    wait: std::time::Duration,
    mut after_check: F,
) -> Option<Route>
where
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = ()>,
{
    let deadline = tokio::time::Instant::now() + wait;
    loop {
        // Created before the check: `notified()` records how many times
        // `notify_waiters` has run, and its first poll completes at once if
        // that count moved (tokio's documented guarantee for
        // `notify_waiters`, unlike `notify_one`, which needs `enable`). So a
        // registration between the check and the wait is not missed.
        let registered = ROUTE_SET.notified();
        if let Some(route) = route().await {
            return Some(route);
        }
        after_check().await;
        if tokio::time::timeout_at(deadline, registered).await.is_err() {
            return route().await;
        }
    }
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
/// What the app receives to deliver a reply this daemon claimed for one of
/// the app's senders: the claim and its framed text, and the token.
pub(crate) fn reply_params(claim: &Value, token: &str) -> Value {
    let mut forwarded = json!({ "route_token": token });
    for key in ["claim_id", "request_id", "sender", "text"] {
        if let Some(value) = claim.get(key).filter(|value| !value.is_null()) {
            forwarded[key] = value.clone();
        }
    }
    forwarded
}

/// Hands a reply the daemon claimed for an app sender to the app, which
/// delivers it and settles the claim itself. An app that cannot be reached,
/// or that refuses the hand-over, has not delivered it: the claim is
/// released so the sender's host may try again. The app answers an error
/// only before it starts delivering (a stale token or bad fields); once it
/// delivers it returns a receipt. A broken exchange leaves the claim in
/// flight until its lease ends, since the app may already have delivered it.
pub(crate) async fn deliver_reply(route: &Route, claim: Value) -> Value {
    let request_id = claim["request_id"].clone();
    let failed = |reason: &str| json!({"state": "failed", "delivered": false, "request_id": request_id, "reason": reason});
    match crate::app_socket::call(
        &route.socket_path,
        REPLY_METHOD,
        reply_params(&claim, &route.token),
    )
    .await
    {
        Ok(receipt) => {
            tracing::info!(state = %receipt["state"], "mesh reply handed to the app");
            receipt
        }
        Err(RpcFailure::Rpc { message, .. }) => {
            let released = release(&claim).await;
            tracing::info!(released, %message, "mesh reply refused by the app");
            failed(&message)
        }
        Err(RpcFailure::Unavailable(_)) => {
            let released = release(&claim).await;
            tracing::info!(released, "mesh reply app unavailable");
            failed("reply_sender_unavailable")
        }
        Err(RpcFailure::Transport(error)) => {
            tracing::warn!(%error, "mesh reply app exchange broke; claim left to its lease");
            failed("mesh_transport_unavailable")
        }
    }
}

async fn release(claim: &Value) -> bool {
    super::mesh_reply_grants::settle(&json!({"claim_id": claim["claim_id"], "delivered": false}))
        .await
        .is_ok()
}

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
    fn the_app_gets_only_the_claim_fields_for_a_reply() {
        let claim = json!({
            "state": "claimed", "claim_id": "c", "request_id": "r",
            "sender": {"kind": "leader", "team_name": "t"}, "text": "framed", "extra": 1,
        });
        let forwarded = reply_params(&claim, "tok");
        assert_eq!(
            forwarded,
            json!({"route_token": "tok", "claim_id": "c", "request_id": "r",
                   "sender": {"kind": "leader", "team_name": "t"}, "text": "framed"})
        );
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

    /// An app that refuses the hand-over (a stale token after it restarted,
    /// say) has not delivered the reply, so the claim must not wait out its
    /// lease: the sender's host can send the same reply again at once.
    #[tokio::test]
    async fn a_reply_the_app_refuses_frees_its_grant_for_a_retry() {
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let manager = Mutex::new(crate::headless::HeadlessManager::new());
        let key = [43u8; 32];
        let principal = super::super::mesh_host_proof::HostPrincipal {
            fingerprint: *blake3::hash(&key).as_bytes(),
        };
        let id = uuid::Uuid::new_v4().to_string();
        let issued = super::super::mesh_reply_grants::issue(
            &manager,
            json!({
                "request_id": id, "peer_public_key": hex::encode(key),
                "sender": {"kind": "leader", "team_name": "mesh"},
            }),
        )
        .await;
        assert!(issued["fingerprint"].is_string(), "{issued}");
        let params = json!({"request_id": id, "text": "answer"});
        let claim =
            super::super::mesh_reply_grants::reply(&manager, Some(&principal), &params, true).await;
        assert_eq!(claim["state"], "claimed", "{claim}");

        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("app.sock");
        let listener = tokio::net::UnixListener::bind(&socket).unwrap();
        let app = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let (read, mut write) = stream.into_split();
            let mut line = String::new();
            BufReader::new(read).read_line(&mut line).await.unwrap();
            let refusal = json!({"jsonrpc": "2.0", "id": 1,
                "error": {"code": "mesh_reply_failed", "message": "reply_sender_unavailable"}});
            write
                .write_all(format!("{refusal}\n").as_bytes())
                .await
                .unwrap();
        });
        let route = Route {
            socket_path: socket.to_str().unwrap().to_string(),
            token: token(),
        };
        let answer = deliver_reply(&route, claim).await;
        app.await.unwrap();
        assert_eq!(answer["reason"], "reply_sender_unavailable", "{answer}");

        let retry =
            super::super::mesh_reply_grants::reply(&manager, Some(&principal), &params, true).await;
        assert_eq!(retry["state"], "claimed", "{retry}");
    }

    /// A send that arrives before the app has registered (right after this
    /// daemon restarted) takes the route the app registers next, and gives up
    /// only after the wait.
    #[tokio::test]
    async fn a_send_waits_for_a_route_the_app_registers_next() {
        let _route = TEST_ROUTE_LOCK.lock().await;
        clear_for_tests().await;
        let start = tokio::time::Instant::now();
        assert!(route_within(std::time::Duration::from_millis(150))
            .await
            .is_none());
        assert!(start.elapsed() >= std::time::Duration::from_millis(150));

        let waiting = tokio::spawn(route_within(std::time::Duration::from_secs(5)));
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        assert!(!waiting.is_finished());
        set(&json!({"socket_path": "/tmp/app.sock", "token": token()})).await;
        let route = tokio::time::timeout(std::time::Duration::from_secs(1), waiting)
            .await
            .expect("woken by the registration")
            .unwrap()
            .expect("the registered route");
        assert_eq!(route.socket_path, "/tmp/app.sock");
        clear_for_tests().await;
    }

    /// A registration that lands after the check finds no route and before
    /// the wait starts must still end the wait at once (#1355 L5).
    #[tokio::test]
    async fn a_registration_between_the_check_and_the_wait_is_not_missed() {
        let _route = TEST_ROUTE_LOCK.lock().await;
        clear_for_tests().await;
        let mut registered = false;
        let start = tokio::time::Instant::now();
        let route = route_within_after_check(std::time::Duration::from_secs(5), || {
            let first = !registered;
            registered = true;
            async move {
                if first {
                    set(&json!({"socket_path": "/tmp/app.sock", "token": token()})).await;
                }
            }
        })
        .await
        .expect("the route registered in the window");
        assert_eq!(route.socket_path, "/tmp/app.sock");
        assert!(
            start.elapsed() < std::time::Duration::from_secs(1),
            "waited {:?} for a route already registered",
            start.elapsed()
        );
        clear_for_tests().await;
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
