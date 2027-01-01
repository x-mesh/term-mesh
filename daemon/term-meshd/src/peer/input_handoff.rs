//! Input that viewers sent and the previous image never read.
//!
//! A viewer learns that its connection ended only after the fact, so what it
//! wrote in the last moments sat unread in the socket and went with it at the
//! `exec`, without an error on either side. The old image therefore stops
//! reading, and hands each connection on. The new one tells the viewer that no
//! more output comes and reads its input until the viewer closes: only the
//! sending side can say which byte was the last.

use std::collections::{HashMap, HashSet};
use std::os::fd::{AsFd, AsRawFd, FromRawFd, OwnedFd};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use peer_proto::v1::{envelope::Payload, input};
use serde::{Deserialize, Serialize};
use tokio::io::AsyncWriteExt;
use tokio::sync::{mpsc, watch, OwnedSemaphorePermit, Semaphore};

use super::framing::FrameReader;
use super::surface::{PtyManager, PtySurface};

pub(crate) const VIEWERS_ENV: &str = "TERMMESH_DAEMON_HANDOFF_VIEWERS";

/// How long connections get to finish the message they are handling. One that
/// does not is not handed on, and ends at the `exec`.
const HOLD_LIMIT: Duration = Duration::from_millis(300);
/// How long a viewer gets to close its side.
const DRAIN_LIMIT: Duration = Duration::from_secs(5);
/// Bytes read from one connection that its surfaces have yet to take. Reading
/// stops there: running out of memory would cost every shell.
const QUEUE_LIMIT: u32 = 4 * 1024 * 1024;
/// Linux refuses an `exec` with a longer environment string than 128 KiB, and
/// that would cost the whole replacement.
const RECORD_LIMIT: usize = 96 * 1024;

#[derive(Serialize, Deserialize)]
struct Record {
    fd: i32,
    surfaces: Vec<String>,
    unread: String,
}

struct Held {
    socket: OwnedFd,
    surfaces: Vec<String>,
    unread: Vec<u8>,
}

type Slot = Mutex<Option<Held>>;

static HOLDING: std::sync::LazyLock<watch::Sender<bool>> =
    std::sync::LazyLock::new(|| watch::channel(false).0);
static SLOTS: Mutex<Vec<Weak<Slot>>> = Mutex::new(Vec::new());
/// How many inputs read from inherited connections each surface has yet to take.
static UNWRITTEN: std::sync::LazyLock<watch::Sender<HashMap<Vec<u8>, usize>>> =
    std::sync::LazyLock::new(|| watch::channel(HashMap::new()).0);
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
            },
            record.fd,
        ));
    }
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

/// Read one inherited connection to its end. Writing is left to a task for
/// each surface, so that one which takes no input holds up neither the reading
/// nor the other surfaces.
async fn drain_one(held: Held, manager: &PtyManager) -> std::io::Result<()> {
    let stream = std::os::unix::net::UnixStream::from(held.socket);
    stream.set_nonblocking(true)?;
    let (mut reader, mut writer) = tokio::net::UnixStream::from_std(stream)?.into_split();
    // The viewer reads this as the end of the connection, closes, and dials
    // again. An error means that it has closed already; its input is still here.
    let _ = writer.shutdown().await;
    let mut frames = FrameReader::with_unread(held.unread);
    let mut queues = HashMap::new();
    let room = Arc::new(Semaphore::new(QUEUE_LIMIT as usize));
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
        if !queues.contains_key(&input.surface_id) {
            let Some(surface) = manager
                .list()
                .into_iter()
                .find(|surface| surface.surface_id == input.surface_id)
            else {
                continue;
            };
            let (queue, queued) = mpsc::unbounded_channel();
            tokio::spawn(write_queued(surface, queued));
            queues.insert(input.surface_id.clone(), queue);
        }
        let size = u32::try_from(bytes.len()).map_or(QUEUE_LIMIT, |size| size.min(QUEUE_LIMIT));
        let Ok(taken) = room.clone().acquire_many_owned(size).await else {
            return Ok(());
        };
        let queue = &queues[&input.surface_id];
        UNWRITTEN.send_modify(|unwritten| *unwritten.entry(input.surface_id).or_default() += 1);
        let _ = queue.send((bytes, taken));
    }
}

async fn write_queued(
    surface: Arc<PtySurface>,
    mut queued: mpsc::UnboundedReceiver<(Vec<u8>, OwnedSemaphorePermit)>,
) {
    while let Some((bytes, _taken)) = queued.recv().await {
        surface.note_interactive_input();
        if let Err(error) = super::connection::write_surface_input(surface.clone(), bytes).await {
            tracing::warn!("viewer's last input: {error}");
        }
        UNWRITTEN.send_modify(|unwritten| {
            if let Some(count) = unwritten.get_mut(&surface.surface_id) {
                *count -= 1;
                if *count == 0 {
                    unwritten.remove(&surface.surface_id);
                }
            }
        });
    }
}

/// Resolves once the surface has no input left from an inherited connection.
/// What a viewer types after it reconnects must not overtake what it typed
/// before.
pub(super) async fn inherited_written(surface_id: &[u8]) {
    let _ = UNWRITTEN
        .subscribe()
        .wait_for(|unwritten| !unwritten.contains_key(surface_id))
        .await;
}
