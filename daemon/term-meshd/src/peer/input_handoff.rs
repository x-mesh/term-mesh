//! Input that viewers sent and the previous image never read.
//!
//! A viewer learns that its connection ended only after the fact, so what it
//! wrote in the last moments sat unread in the socket and went with it at the
//! `exec`, without an error on either side. The old image therefore stops
//! reading, and hands each connection on. The new one tells the viewer that no
//! more output comes and reads its input until the viewer closes: only the
//! sending side can say which byte was the last.

use std::collections::HashSet;
use std::os::fd::{AsFd, AsRawFd, FromRawFd, OwnedFd};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use peer_proto::v1::{envelope::Payload, input};
use serde::{Deserialize, Serialize};
use tokio::io::AsyncWriteExt;
use tokio::sync::watch;

use super::framing::FrameReader;
use super::surface::PtyManager;

pub(crate) const VIEWERS_ENV: &str = "TERMMESH_DAEMON_HANDOFF_VIEWERS";

/// How long connections get to finish the message they are handling. One that
/// does not is not handed on, and ends at the `exec`.
const HOLD_LIMIT: Duration = Duration::from_millis(300);
/// How long a viewer gets to close its side.
const DRAIN_LIMIT: Duration = Duration::from_secs(5);
/// Linux refuses an `exec` with a longer environment string than 128 KiB, and
/// that would cost the whole replacement.
const RECORD_LIMIT: usize = 96 * 1024;
/// Bytes read from all connections together that go into the handoff file. The
/// shells wait while it is written, so it holds a few of the largest frames and
/// not one for every connection.
const UNREAD_LIMIT: usize = 64 * 1024 * 1024;

#[derive(Serialize, Deserialize)]
struct Record {
    fd: i32,
    surfaces: Vec<String>,
    unread: String,
    /// Length of what the handoff file holds in place of `unread`.
    #[serde(default, skip_serializing_if = "is_zero")]
    unread_in_file: usize,
}

fn is_zero(n: &usize) -> bool {
    *n == 0
}

struct Held {
    socket: OwnedFd,
    surfaces: Vec<String>,
    unread: Vec<u8>,
    unread_in_file: usize,
}

type Slot = Mutex<Option<Held>>;

static HOLDING: std::sync::LazyLock<watch::Sender<bool>> =
    std::sync::LazyLock::new(|| watch::channel(false).0);
static SLOTS: Mutex<Vec<Weak<Slot>>> = Mutex::new(Vec::new());
static INHERITED: Mutex<Vec<(Held, i32)>> = Mutex::new(Vec::new());

/// One connection's side of the hold.
pub(super) struct Gate {
    slot: Arc<Slot>,
    holding: watch::Receiver<bool>,
}

impl Gate {
    pub(super) fn register() -> Self {
        let slot = Arc::new(Slot::default());
        let mut slots = SLOTS.lock().unwrap();
        slots.retain(|slot| slot.strong_count() > 0);
        slots.push(Arc::downgrade(&slot));
        Self {
            slot,
            holding: HOLDING.subscribe(),
        }
    }

    /// Resolves when a replacement wants this connection to stop reading.
    pub(super) async fn asked(&mut self) {
        if self.holding.wait_for(|holding| *holding).await.is_err() {
            std::future::pending::<()>().await;
        }
    }

    /// Offer the connection to the next image, and wait. Returns only when
    /// the replacement did not happen; the connection then reads on.
    pub(super) async fn hold<'a>(
        &mut self,
        socket: &impl AsFd,
        surfaces: impl Iterator<Item = &'a Vec<u8>>,
        unread: &[u8],
    ) {
        match socket.as_fd().try_clone_to_owned() {
            Ok(socket) => {
                *self.slot.lock().unwrap() = Some(Held {
                    socket,
                    surfaces: surfaces.map(hex::encode).collect(),
                    unread: unread.to_vec(),
                    unread_in_file: 0,
                });
            }
            Err(error) => tracing::warn!("viewer connection not handed over: {error}"),
        }
        let _ = self.holding.wait_for(|holding| !*holding).await;
        *self.slot.lock().unwrap() = None;
    }
}

/// Connections that stopped reading. Dropping it lets them read on.
pub(crate) struct Hold(Vec<Held>);

impl Drop for Hold {
    fn drop(&mut self) {
        HOLDING.send_replace(false);
    }
}

pub(crate) async fn hold() -> Hold {
    let slots: Vec<_> = SLOTS
        .lock()
        .unwrap()
        .iter()
        .filter_map(Weak::upgrade)
        .collect();
    let mut hold = Hold(Vec::new());
    HOLDING.send_replace(true);
    let deadline = tokio::time::Instant::now() + HOLD_LIMIT;
    let mut waiting = slots;
    loop {
        waiting.retain(|slot| match slot.lock().unwrap().take() {
            Some(held) => {
                hold.0.push(held);
                false
            }
            // Only this list still holds the slot of a connection that ended.
            None => Arc::strong_count(slot) > 1,
        });
        if waiting.is_empty() {
            break;
        }
        if tokio::time::Instant::now() >= deadline {
            tracing::warn!(
                "{} viewer connection(s) did not stop reading in time; input they sent last may be lost",
                waiting.len()
            );
            break;
        }
        tokio::time::sleep(Duration::from_millis(2)).await;
    }
    hold.0.retain(|held| !held.surfaces.is_empty());
    hold
}

impl Hold {
    /// Move what was read from each connection into the handoff file, which
    /// [`restore_unread`] gives back. Only for an image that reads it there.
    pub(crate) fn take_unread(&mut self) -> Vec<(i32, Vec<u8>)> {
        let mut taken = Vec::new();
        let mut size = 0;
        self.0.retain_mut(|held| {
            let length = held.unread.len();
            if length > UNREAD_LIMIT - size {
                tracing::warn!("viewer connection not handed over: {length} bytes read from it");
                return false;
            }
            size += length;
            if length > 0 {
                held.unread_in_file = length;
                taken.push((held.socket.as_raw_fd(), std::mem::take(&mut held.unread)));
            }
            true
        });
        taken
    }

    /// Let the held sockets through the `exec` and name them for the next
    /// image. `None` when there are none.
    pub(crate) fn pass_on(&self) -> Option<String> {
        let mut records = Vec::new();
        let mut size = 2;
        for held in &self.0 {
            let fd = held.socket.as_raw_fd();
            let record = Record {
                fd,
                surfaces: held.surfaces.clone(),
                unread: hex::encode(&held.unread),
                unread_in_file: held.unread_in_file,
            };
            let length = serde_json::to_string(&record).map_or(usize::MAX, |json| json.len() + 1);
            if length > RECORD_LIMIT - size {
                tracing::warn!("viewer connection not handed over: {length} bytes to describe it");
                continue;
            }
            if let Err(error) = crate::live_upgrade::set_inheritable(fd, true) {
                tracing::warn!("viewer connection not handed over: {error}");
                continue;
            }
            size += length;
            records.push(record);
        }
        if records.is_empty() {
            return None;
        }
        serde_json::to_string(&records).ok()
    }
}

/// Take the previous image's viewers out of the environment, while this is
/// the only thread.
pub(crate) fn take_inherited_env() {
    let Ok(raw) = std::env::var(VIEWERS_ENV) else {
        return;
    };
    std::env::remove_var(VIEWERS_ENV);
    let records: Vec<Record> = serde_json::from_str(&raw).unwrap_or_default();
    let mut inherited = INHERITED.lock().unwrap();
    for record in records {
        if record.fd <= 2 || inherited.iter().any(|(_, fd)| *fd == record.fd) {
            continue;
        }
        // Also proves that the number is an open descriptor.
        if crate::live_upgrade::set_inheritable(record.fd, false).is_err() {
            continue;
        }
        let Ok(unread) = hex::decode(&record.unread) else {
            continue;
        };
        // Safety: the previous image duplicated this descriptor for us alone,
        // it is open, and nothing here has taken it.
        let socket = unsafe { OwnedFd::from_raw_fd(record.fd) };
        inherited.push((
            Held {
                socket,
                surfaces: record.surfaces,
                unread,
                unread_in_file: record.unread_in_file,
            },
            record.fd,
        ));
    }
}

/// Give the inherited connections what [`Hold::take_unread`] put in the handoff
/// file.
pub(crate) fn restore_unread(unread: Vec<(i32, Vec<u8>)>) {
    let mut inherited = INHERITED.lock().unwrap();
    for (fd, unread) in unread {
        if let Some((held, _)) = inherited.iter_mut().find(|(_, held_fd)| *held_fd == fd) {
            held.unread = unread;
        }
    }
    // Without its beginning, the rest of a frame would be read as frames.
    inherited.retain(|(held, _)| {
        let whole = held.unread_in_file == 0 || held.unread_in_file == held.unread.len();
        if !whole {
            tracing::warn!("viewer's last input: the handoff lacks the part already read");
        }
        whole
    });
}

/// Close the inherited connections, for a daemon that has no shells to give
/// their input to.
pub(crate) fn discard() {
    INHERITED.lock().unwrap().clear();
}

/// Deliver what the inherited viewers still send to the `carried_on` surfaces,
/// and let the viewers go. Input for any other surface was typed for a shell
/// that ended.
pub(super) fn drain(manager: &Arc<PtyManager>, carried_on: HashSet<Vec<u8>>) {
    let inherited = std::mem::take(&mut *INHERITED.lock().unwrap());
    if inherited.is_empty() {
        return;
    }
    tracing::info!(
        "reading the last input of {} viewer connection(s) of the previous image, which had read {} bytes of it",
        inherited.len(),
        inherited
            .iter()
            .map(|(held, _)| held.unread.len())
            .sum::<usize>()
    );
    for (mut held, _) in inherited {
        held.surfaces
            .retain(|id| hex::decode(id).is_ok_and(|id| carried_on.contains(&id)));
        let manager = manager.clone();
        tokio::spawn(async move {
            match tokio::time::timeout(DRAIN_LIMIT, drain_one(held, &manager)).await {
                Ok(Ok(())) => {}
                Ok(Err(error)) => tracing::warn!("viewer's last input: {error}"),
                Err(_) => {
                    tracing::warn!("a viewer of the previous image was not read to its end in time")
                }
            }
        });
    }
}

/// Read one inherited connection to its end.
async fn drain_one(held: Held, manager: &PtyManager) -> std::io::Result<()> {
    let stream = std::os::unix::net::UnixStream::from(held.socket);
    stream.set_nonblocking(true)?;
    let (mut reader, mut writer) = tokio::net::UnixStream::from_std(stream)?.into_split();
    // The viewer reads this as the end of the connection, closes, and dials
    // again. An error means that it has closed already; its input is still here.
    let _ = writer.shutdown().await;
    let mut frames = FrameReader::with_unread(held.unread);
    loop {
        let envelope = match frames.next(&mut reader).await {
            Ok(envelope) => envelope,
            Err(error)
                if matches!(
                    error.kind(),
                    std::io::ErrorKind::UnexpectedEof | std::io::ErrorKind::ConnectionReset
                ) =>
            {
                return Ok(());
            }
            Err(error) => return Err(error),
        };
        let Some(Payload::Input(input)) = envelope.payload else {
            continue;
        };
        if !held.surfaces.contains(&hex::encode(&input.surface_id)) {
            continue;
        }
        let bytes = match input.kind {
            Some(input::Kind::Keys(keys)) => keys,
            Some(input::Kind::Paste(paste)) => paste.text,
            _ => continue,
        };
        let Some(surface) = manager
            .list()
            .into_iter()
            .find(|surface| surface.surface_id == input.surface_id)
        else {
            continue;
        };
        surface.note_interactive_input();
        surface.send_input(bytes, |written| {
            if let Err(error) = written {
                tracing::warn!("viewer's last input: {error}");
            }
        });
        surface.has_input_room().await;
    }
}
