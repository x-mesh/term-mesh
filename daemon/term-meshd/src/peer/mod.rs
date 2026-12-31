//! Peer-federation host side (Phase 2.2).
//!
//! Listens on a Unix socket (path via `TERMMESH_PEER_SOCKET`), drives the
//! handshake defined in `docs/peer-federation-protocol.md`, and serves
//! surfaces. Phase 2.2 ships a single synthetic `TickSurface` so the wire
//! protocol can be exercised end-to-end before real PTY integration.

#[cfg(test)]
mod admission_properties;
pub mod background_log;
pub(crate) mod burst_timing;
pub mod connection;
pub(crate) mod fd_limit;
pub mod framing;
pub mod handoff;
pub(crate) mod input_handoff;
pub mod layout;
pub(crate) mod link_open;
pub(crate) mod mesh_app_route;
pub(crate) mod mesh_host_proof;
pub(crate) mod mesh_publications;
pub(crate) mod mesh_reply_grants;
pub(crate) mod mesh_reply_slots;
#[cfg(all(test, feature = "path-bench"))]
pub(crate) mod path_bench;
pub mod persist;
pub mod pty;
pub mod query_filter;
pub(crate) mod section_timing;
pub mod server;
pub mod surface;

pub use server::serve;

use std::sync::{Arc, Mutex, OnceLock, Weak};

use peer_proto::v1::{TeamLeaderCommandRequest, TeamLeaderCommandResponse};

use self::layout::Broadcaster;

static REMOTE_LEADER_ROUTER: OnceLock<Mutex<Weak<Broadcaster>>> = OnceLock::new();

pub(crate) fn install_remote_leader_router(router: &Arc<Broadcaster>) {
    *REMOTE_LEADER_ROUTER
        .get_or_init(|| Mutex::new(Weak::new()))
        .lock()
        .unwrap() = Arc::downgrade(router);
}

pub(crate) async fn call_remote_team_leader(
    request: TeamLeaderCommandRequest,
    target_peer_id: &[u8],
) -> Result<TeamLeaderCommandResponse, String> {
    let router = REMOTE_LEADER_ROUTER
        .get()
        .and_then(|slot| slot.lock().unwrap().upgrade())
        .ok_or_else(|| "peer leader proxy is unavailable".to_string())?;
    router.call_team_leader(request, target_peer_id).await
}
