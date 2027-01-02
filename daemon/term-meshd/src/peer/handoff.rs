//! What one daemon image leaves for the next when it replaces itself with
//! `exec`: the PTY and agent surfaces it owns, with the history a viewer
//! would otherwise lose.
//!
//! `exec` keeps the pid, so the shells stay this process's children, and it
//! keeps every fd that is not close-on-exec, so the PTY masters and an agent
//! child's three pipes stay open. Memory does not survive. This file is the
//! memory that has to: per surface the replay ring with its sequence numbers,
//! the screen engine's state, and the reader's position in an unfinished
//! sequence; per agent surface also the unsent end of its output and the
//! input it accepted but has not written yet.
//!
//! The format is this daemon's own and changes with it. A reader refuses a
//! version newer than its own and reads every version from
//! [`OLDEST_READABLE`] up, so an image from before a format change can still
//! hand over to this one. [`decode`] is also what the next image runs
//! against a trial copy before the old one gives up its place, because after
//! the `exec` there is nobody left to fall back to.

use super::surface::{SpawnSpec, SurfaceKind, SurfaceLifetime};

const MAGIC: &[u8; 8] = b"TMHNDOFF";
/// Bump on any change to the layout below, and whenever the screen engine's
/// own state format changes under it.
pub const VERSION: u32 = 3;

/// [`VERSION`] with [`ManagerHandoff::unwritten_input`] at the end. Written
/// only when there is some, to an image that said it reads it: a daemon can
/// then still be replaced by one from before this version.
pub const VERSION_WITH_INPUT: u32 = 4;

/// [`VERSION_WITH_INPUT`] with [`ManagerHandoff::viewer_unread`] at the end,
/// written on the same terms.
pub const VERSION_WITH_VIEWER_UNREAD: u32 = 5;

/// The oldest version [`decode`] still reads. Version 1 is what an image
/// from before agent surfaces could be handed over writes; it is the same
/// layout without the agent section at the end. Version 2 is version 3
/// without the surface activity section after that.
pub const OLDEST_READABLE: u32 = 1;

/// What `term-meshd --check-handoff` prints when it could read the file,
/// followed by the version of that file. The image asking compares it with
/// the version it wrote, so the answer has to be the file's, not
/// [`VERSION`]: an older image would otherwise read a newer binary's yes as
/// a no. The daemon asking takes only this
/// line as a yes: an exit status of zero is what any program that ignores
/// its arguments returns.
pub const CHECK_OK: &str = "term-meshd handoff readable, format ";

/// A length field larger than this is damage, not data. The largest real
/// field is a replay ring at its 256 MiB ceiling.
const MAX_FIELD_BYTES: u64 = 512 << 20;

/// The whole file.
#[derive(Clone, Debug, PartialEq)]
pub struct DaemonHandoff {
    pub manager: ManagerHandoff,
    /// Each workspace's split tree. Only identity is persisted on disk, so
    /// without this every pane would come back in one balanced default
    /// workspace.
    pub workspaces: Vec<WorkspaceHandoff>,
    /// Numbers the next `shell N` pane.
    pub ephemeral_counter: u64,
    /// Panes that leave their tree when their shell exits. The others stay
    /// as a dead pane until someone attaches.
    pub watched: Vec<Vec<u8>>,
    /// How many times each project's manifest changed. A repair compares
    /// this count with the one it observed, so it only ever counts up for
    /// as long as the instance id does not change.
    pub presentation_instances: Vec<(String, u64)>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct WorkspaceHandoff {
    pub id: Vec<u8>,
    pub name: String,
    pub is_default: bool,
    pub allows_empty: bool,
    pub next_split_id: u64,
    pub root: Option<NodeHandoff>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum NodeHandoff {
    Split {
        id: u64,
        vertical: bool,
        divider: f64,
        first: Box<NodeHandoff>,
        second: Box<NodeHandoff>,
    },
    Pane {
        active: Vec<u8>,
        tabs: Vec<Vec<u8>>,
    },
}

/// A split tree deeper than this is damage. A real one is bounded by how
/// many panes fit on a screen.
const MAX_TREE_DEPTH: usize = 64;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ManagerHandoff {
    /// `Hello.host_instance_id`. A viewer reads a new value as "your shells
    /// are gone", which is exactly what a handoff must not say.
    pub instance_id: Vec<u8>,
    pub surfaces: Vec<SurfaceHandoff>,
    /// Surfaces whose child has exited but which can still be respawned on
    /// the next attach: `(surface id, spec, lifetime)`.
    pub exited: Vec<(Vec<u8>, SpawnSpec, Option<SurfaceLifetime>)>,
    pub ensured: Vec<EnsuredHandoff>,
    /// Live agent surfaces. Empty in a version 1 file.
    pub agents: Vec<AgentSurfaceHandoff>,
    /// When the last viewer left and when a viewer last typed, for the
    /// surfaces that have either. Without them a used declared shell reads
    /// as untouched in the next image, and `daemon.status` stops counting it
    /// among the shells a stop ends. Empty in a file older than version 3.
    pub activity: Vec<SurfaceActivityHandoff>,
    /// Per PTY surface, input accepted from viewers that its child has not
    /// taken yet. Empty in a file older than version 4.
    pub unwritten_input: Vec<(Vec<u8>, Vec<u8>)>,
    /// Per viewer connection handed over, by descriptor, the part of a frame
    /// already read from it. Empty in a file older than version 5.
    pub viewer_unread: Vec<(i32, Vec<u8>)>,
}

impl ManagerHandoff {
    /// Every fd this handoff names: what `exec` has to keep open for the
    /// next image, and what is closed when no image can use it.
    pub fn fds(&self) -> Vec<i32> {
        let masters = self.surfaces.iter().map(|surface| surface.master_fd);
        let pipes = self.agents.iter().flat_map(|agent| {
            [agent.stdin_fd, agent.stdout_fd, agent.stderr_fd]
                .into_iter()
                .filter(|fd| *fd >= 0)
        });
        masters.chain(pipes).collect()
    }
}

/// A surface whose child is an agent bridge on three pipes instead of a PTY.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AgentSurfaceHandoff {
    pub surface_id: Vec<u8>,
    pub title: String,
    pub workspace_name: String,
    pub cwd: String,
    pub spawned_at_unix_secs: u64,
    /// The next byte's sequence number.
    pub byte_seq: u64,
    /// The write end of the child's stdin, or -1 once writing to it failed
    /// and this daemon closed it.
    pub stdin_fd: i32,
    pub stdout_fd: i32,
    pub stderr_fd: i32,
    pub pid: i32,
    pub process_group: i32,
    pub process_start_time: Option<u64>,
    pub agent_cli: String,
    pub replay: Vec<(u64, Vec<u8>)>,
    /// Output the reader holds after the last newline, not sent yet.
    pub stdout_pending: Vec<u8>,
    /// Input accepted from viewers but not written to stdin yet, oldest
    /// first.
    pub pending_inputs: Vec<Vec<u8>>,
    pub stderr_tail: Vec<u8>,
    pub spec: Option<SpawnSpec>,
    pub lifetime: Option<SurfaceLifetime>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SurfaceHandoff {
    pub surface_id: Vec<u8>,
    pub title: String,
    pub workspace_name: String,
    pub cols: u16,
    pub rows: u16,
    pub cwd: String,
    pub spawned_at_unix_secs: u64,
    /// The next byte's sequence number.
    pub byte_seq: u64,
    pub master_fd: i32,
    pub pid: i32,
    pub process_group: i32,
    pub process_start_time: Option<u64>,
    pub modes: Vec<u16>,
    pub replay: Vec<(u64, Vec<u8>)>,
    /// `None` when the engine could not encode its state. The next image
    /// then rebuilds the screen from `replay`.
    pub screen: Option<ScreenHandoff>,
    /// `QueryFilter::into_parts` of the reader that stopped.
    pub filter_state: u8,
    pub filter_pending: Vec<u8>,
    pub spec: Option<SpawnSpec>,
    pub lifetime: Option<SurfaceLifetime>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ScreenHandoff {
    pub state: Vec<u8>,
    pub fed_through: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SurfaceActivityHandoff {
    pub surface_id: Vec<u8>,
    pub detached_at_ms: Option<u64>,
    pub last_input_unix_ms: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EnsuredHandoff {
    pub surface_id: Vec<u8>,
    pub key: String,
    pub spec_hash: [u8; 32],
    pub instance_id: Vec<u8>,
    pub generation: u64,
    pub restored: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub enum DecodeError {
    NotAHandoff,
    /// Written by a daemon whose layout this one does not read.
    Version(u32),
    Truncated,
    Invalid(&'static str),
}

impl std::fmt::Display for DecodeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            DecodeError::NotAHandoff => write!(f, "not a term-meshd handoff file"),
            DecodeError::Version(found) => write!(
                f,
                "handoff format version {found}; this daemon reads versions {OLDEST_READABLE} to {VERSION_WITH_VIEWER_UNREAD}"
            ),
            DecodeError::Truncated => write!(f, "handoff file is truncated"),
            DecodeError::Invalid(what) => write!(f, "handoff file has an invalid {what}"),
        }
    }
}

impl std::error::Error for DecodeError {}

struct Writer(Vec<u8>);

impl Writer {
    fn u8(&mut self, v: u8) {
        self.0.push(v);
    }
    fn u32(&mut self, v: u32) {
        self.0.extend_from_slice(&v.to_le_bytes());
    }
    fn u64(&mut self, v: u64) {
        self.0.extend_from_slice(&v.to_le_bytes());
    }
    fn i32(&mut self, v: i32) {
        self.0.extend_from_slice(&v.to_le_bytes());
    }
    fn bytes(&mut self, v: &[u8]) {
        self.u64(v.len() as u64);
        self.0.extend_from_slice(v);
    }
    fn str(&mut self, v: &str) {
        self.bytes(v.as_bytes());
    }
    fn opt<T>(&mut self, v: Option<&T>, mut put: impl FnMut(&mut Self, &T)) {
        match v {
            Some(v) => {
                self.u8(1);
                put(self, v);
            }
            None => self.u8(0),
        }
    }
}

struct Reader<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], DecodeError> {
        let end = self.at.checked_add(n).ok_or(DecodeError::Truncated)?;
        let out = self.bytes.get(self.at..end).ok_or(DecodeError::Truncated)?;
        self.at = end;
        Ok(out)
    }
    fn u8(&mut self) -> Result<u8, DecodeError> {
        Ok(self.take(1)?[0])
    }
    fn u32(&mut self) -> Result<u32, DecodeError> {
        Ok(u32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }
    fn u64(&mut self) -> Result<u64, DecodeError> {
        Ok(u64::from_le_bytes(self.take(8)?.try_into().unwrap()))
    }
    fn i32(&mut self) -> Result<i32, DecodeError> {
        Ok(i32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }
    fn u16(&mut self) -> Result<u16, DecodeError> {
        u16::try_from(self.u32()?).map_err(|_| DecodeError::Invalid("16-bit value"))
    }
    fn count(&mut self) -> Result<usize, DecodeError> {
        let n = self.u64()?;
        // Every counted item takes at least one byte, so a count beyond the
        // bytes left is damage. Checked here, before anything allocates.
        if n > (self.bytes.len() - self.at) as u64 {
            return Err(DecodeError::Truncated);
        }
        Ok(n as usize)
    }
    fn flag(&mut self, what: &'static str) -> Result<bool, DecodeError> {
        match self.u8()? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(DecodeError::Invalid(what)),
        }
    }
    fn slice(&mut self) -> Result<&'a [u8], DecodeError> {
        let n = self.u64()?;
        if n > MAX_FIELD_BYTES {
            return Err(DecodeError::Invalid("field length"));
        }
        self.take(n as usize)
    }
    fn bytes(&mut self) -> Result<Vec<u8>, DecodeError> {
        Ok(self.slice()?.to_vec())
    }
    fn str(&mut self) -> Result<String, DecodeError> {
        String::from_utf8(self.bytes()?).map_err(|_| DecodeError::Invalid("string"))
    }
    fn opt<T>(
        &mut self,
        mut get: impl FnMut(&mut Self) -> Result<T, DecodeError>,
    ) -> Result<Option<T>, DecodeError> {
        match self.u8()? {
            0 => Ok(None),
            1 => Ok(Some(get(self)?)),
            _ => Err(DecodeError::Invalid("presence flag")),
        }
    }
}

fn lifetime_byte(lifetime: SurfaceLifetime) -> u8 {
    match lifetime {
        SurfaceLifetime::Declared => 0,
        SurfaceLifetime::Session => 1,
        SurfaceLifetime::Temporary => 2,
    }
}

fn put_spec(w: &mut Writer, spec: &SpawnSpec) {
    w.str(&spec.title);
    w.str(&spec.command);
    w.u64(spec.args.len() as u64);
    for arg in &spec.args {
        w.str(arg);
    }
    w.u32(spec.cols.into());
    w.u32(spec.rows.into());
    w.opt(spec.cwd.as_ref(), |w, cwd| w.str(cwd));
    w.str(spec.kind.as_wire_str());
    w.str(&spec.agent_cli);
}

fn get_spec(r: &mut Reader<'_>) -> Result<SpawnSpec, DecodeError> {
    let title = r.str()?;
    let command = r.str()?;
    let mut args = Vec::new();
    for _ in 0..r.count()? {
        args.push(r.str()?);
    }
    Ok(SpawnSpec {
        title,
        command,
        args,
        cols: r.u16()?,
        rows: r.u16()?,
        cwd: r.opt(|r| r.str())?,
        kind: SurfaceKind::from_wire(&r.str()?).ok_or(DecodeError::Invalid("surface kind"))?,
        agent_cli: r.str()?,
    })
}

fn put_node(w: &mut Writer, node: &NodeHandoff) {
    match node {
        NodeHandoff::Split {
            id,
            vertical,
            divider,
            first,
            second,
        } => {
            w.u8(1);
            w.u64(*id);
            w.u8((*vertical).into());
            w.u64(divider.to_bits());
            put_node(w, first);
            put_node(w, second);
        }
        NodeHandoff::Pane { active, tabs } => {
            w.u8(0);
            w.bytes(active);
            w.u64(tabs.len() as u64);
            for tab in tabs {
                w.bytes(tab);
            }
        }
    }
}

fn get_node(r: &mut Reader<'_>, depth: usize) -> Result<NodeHandoff, DecodeError> {
    if depth > MAX_TREE_DEPTH {
        return Err(DecodeError::Invalid("layout depth"));
    }
    match r.u8()? {
        0 => {
            let active = r.bytes()?;
            let mut tabs = Vec::new();
            for _ in 0..r.count()? {
                tabs.push(r.bytes()?);
            }
            if !tabs.contains(&active) {
                return Err(DecodeError::Invalid("active tab"));
            }
            Ok(NodeHandoff::Pane { active, tabs })
        }
        1 => {
            let id = r.u64()?;
            let vertical = r.flag("orientation")?;
            let divider = f64::from_bits(r.u64()?);
            if !(0.0..=1.0).contains(&divider) {
                return Err(DecodeError::Invalid("divider"));
            }
            Ok(NodeHandoff::Split {
                id,
                vertical,
                divider,
                first: Box::new(get_node(r, depth + 1)?),
                second: Box::new(get_node(r, depth + 1)?),
            })
        }
        _ => Err(DecodeError::Invalid("layout node")),
    }
}

fn put_lifetime(w: &mut Writer, lifetime: &SurfaceLifetime) {
    w.u8(lifetime_byte(*lifetime));
}

fn get_lifetime(r: &mut Reader<'_>) -> Result<SurfaceLifetime, DecodeError> {
    match r.u8()? {
        0 => Ok(SurfaceLifetime::Declared),
        1 => Ok(SurfaceLifetime::Session),
        2 => Ok(SurfaceLifetime::Temporary),
        _ => Err(DecodeError::Invalid("surface lifetime")),
    }
}

/// `work` on each of `items`, in their order. The shells print nothing while
/// a replacement saves and restores them, so that runs on every core.
pub(super) fn in_parallel<T: Sync, R: Send>(items: &[T], work: impl Fn(&T) -> R + Sync) -> Vec<R> {
    let next = std::sync::atomic::AtomicUsize::new(0);
    let run = || {
        let mut done = Vec::new();
        while let Some((index, item)) = {
            let index = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            items.get(index).map(|item| (index, item))
        } {
            done.push((index, work(item)));
        }
        done
    };
    let helpers = std::thread::available_parallelism()
        .map_or(1, usize::from)
        .min(items.len())
        .saturating_sub(1);
    let mut done = std::thread::scope(|scope| {
        // A thread the system refuses only leaves more for the others.
        let helpers: Vec<_> = (0..helpers)
            .map_while(|_| std::thread::Builder::new().spawn_scoped(scope, run).ok())
            .collect();
        let mut done = run();
        for helper in helpers {
            match helper.join() {
                Ok(results) => done.extend(results),
                Err(panic) => std::panic::resume_unwind(panic),
            }
        }
        done
    });
    done.sort_unstable_by_key(|(index, _)| *index);
    done.into_iter().map(|(_, result)| result).collect()
}

/// The file as [`encode_parts`] makes it, in one piece.
#[cfg(test)]
pub fn encode(daemon: &DaemonHandoff) -> Vec<u8> {
    encode_parts(daemon).concat()
}

fn put_surface(w: &mut Writer, s: &SurfaceHandoff) {
    w.bytes(&s.surface_id);
    w.str(&s.title);
    w.str(&s.workspace_name);
    w.u32(s.cols.into());
    w.u32(s.rows.into());
    w.str(&s.cwd);
    w.u64(s.spawned_at_unix_secs);
    w.u64(s.byte_seq);
    w.i32(s.master_fd);
    w.i32(s.pid);
    w.i32(s.process_group);
    w.opt(s.process_start_time.as_ref(), |w, v| w.u64(*v));
    w.u64(s.modes.len() as u64);
    for mode in &s.modes {
        w.u32((*mode).into());
    }
    w.u64(s.replay.len() as u64);
    for (seq, bytes) in &s.replay {
        w.u64(*seq);
        w.bytes(bytes);
    }
    w.opt(s.screen.as_ref(), |w, screen| {
        w.bytes(&screen.state);
        w.u64(screen.fed_through);
    });
    w.u8(s.filter_state);
    w.bytes(&s.filter_pending);
    w.opt(s.spec.as_ref(), put_spec);
    w.opt(s.lifetime.as_ref(), put_lifetime);
}

/// What the file holds, in order: what comes before the surfaces, each
/// surface, and the rest.
pub fn encode_parts(daemon: &DaemonHandoff) -> Vec<Vec<u8>> {
    let mut w = Writer(Vec::new());
    w.0.extend_from_slice(MAGIC);
    let handoff = &daemon.manager;
    let version = if !handoff.viewer_unread.is_empty() {
        VERSION_WITH_VIEWER_UNREAD
    } else if !handoff.unwritten_input.is_empty() {
        VERSION_WITH_INPUT
    } else {
        VERSION
    };
    w.u32(version);
    w.bytes(&handoff.instance_id);
    w.u64(handoff.surfaces.len() as u64);
    let mut parts = vec![w.0];
    parts.extend(in_parallel(&handoff.surfaces, |surface| {
        let replay: usize = surface.replay.iter().map(|(_, b)| 16 + b.len()).sum();
        let screen = surface.screen.as_ref().map_or(0, |s| s.state.len());
        let mut w = Writer(Vec::with_capacity(replay + screen + 4096));
        put_surface(&mut w, surface);
        w.0
    }));
    let mut w = Writer(Vec::new());
    w.u64(handoff.exited.len() as u64);
    for (surface_id, spec, lifetime) in &handoff.exited {
        w.bytes(surface_id);
        put_spec(&mut w, spec);
        w.opt(lifetime.as_ref(), put_lifetime);
    }
    w.u64(handoff.ensured.len() as u64);
    for e in &handoff.ensured {
        w.bytes(&e.surface_id);
        w.str(&e.key);
        w.0.extend_from_slice(&e.spec_hash);
        w.bytes(&e.instance_id);
        w.u64(e.generation);
        w.u8(e.restored.into());
    }
    w.u64(daemon.workspaces.len() as u64);
    for workspace in &daemon.workspaces {
        w.bytes(&workspace.id);
        w.str(&workspace.name);
        w.u8(workspace.is_default.into());
        w.u8(workspace.allows_empty.into());
        w.u64(workspace.next_split_id);
        w.opt(workspace.root.as_ref(), put_node);
    }
    w.u64(daemon.ephemeral_counter);
    w.u64(daemon.watched.len() as u64);
    for surface_id in &daemon.watched {
        w.bytes(surface_id);
    }
    w.u64(daemon.presentation_instances.len() as u64);
    for (project_id, count) in &daemon.presentation_instances {
        w.str(project_id);
        w.u64(*count);
    }
    // Version 2: agent surfaces. At the end, so that version 1 is this
    // layout with the section cut off.
    w.u64(handoff.agents.len() as u64);
    for a in &handoff.agents {
        w.bytes(&a.surface_id);
        w.str(&a.title);
        w.str(&a.workspace_name);
        w.str(&a.cwd);
        w.u64(a.spawned_at_unix_secs);
        w.u64(a.byte_seq);
        w.i32(a.stdin_fd);
        w.i32(a.stdout_fd);
        w.i32(a.stderr_fd);
        w.i32(a.pid);
        w.i32(a.process_group);
        w.opt(a.process_start_time.as_ref(), |w, v| w.u64(*v));
        w.str(&a.agent_cli);
        w.u64(a.replay.len() as u64);
        for (seq, bytes) in &a.replay {
            w.u64(*seq);
            w.bytes(bytes);
        }
        w.bytes(&a.stdout_pending);
        w.u64(a.pending_inputs.len() as u64);
        for input in &a.pending_inputs {
            w.bytes(input);
        }
        w.bytes(&a.stderr_tail);
        w.opt(a.spec.as_ref(), put_spec);
        w.opt(a.lifetime.as_ref(), put_lifetime);
    }
    // Version 3: surface activity, after the agents for the same reason.
    w.u64(handoff.activity.len() as u64);
    for a in &handoff.activity {
        w.bytes(&a.surface_id);
        w.opt(a.detached_at_ms.as_ref(), |w, v| w.u64(*v));
        w.opt(a.last_input_unix_ms.as_ref(), |w, v| w.u64(*v));
    }
    if version >= VERSION_WITH_INPUT {
        w.u64(handoff.unwritten_input.len() as u64);
        for (surface_id, input) in &handoff.unwritten_input {
            w.bytes(surface_id);
            w.bytes(input);
        }
    }
    if version >= VERSION_WITH_VIEWER_UNREAD {
        w.u64(handoff.viewer_unread.len() as u64);
        for (fd, unread) in &handoff.viewer_unread {
            w.i32(*fd);
            w.bytes(unread);
        }
    }
    parts.push(w.0);
    parts
}

/// The format version `bytes` was written in, read from its header alone.
pub fn version_of(bytes: &[u8]) -> Result<u32, DecodeError> {
    let mut r = Reader { bytes, at: 0 };
    if r.take(MAGIC.len()).ok() != Some(MAGIC.as_slice()) {
        return Err(DecodeError::NotAHandoff);
    }
    r.u32()
}

fn get_agent(r: &mut Reader<'_>) -> Result<AgentSurfaceHandoff, DecodeError> {
    let surface_id = r.bytes()?;
    let title = r.str()?;
    let workspace_name = r.str()?;
    let cwd = r.str()?;
    let spawned_at_unix_secs = r.u64()?;
    let byte_seq = r.u64()?;
    let stdin_fd = r.i32()?;
    let stdout_fd = r.i32()?;
    let stderr_fd = r.i32()?;
    let pid = r.i32()?;
    let process_group = r.i32()?;
    let process_start_time = r.opt(|r| r.u64())?;
    let agent_cli = r.str()?;
    let mut replay = Vec::new();
    for _ in 0..r.count()? {
        replay.push((r.u64()?, r.bytes()?));
    }
    let stdout_pending = r.bytes()?;
    let mut pending_inputs = Vec::new();
    for _ in 0..r.count()? {
        pending_inputs.push(r.bytes()?);
    }
    let stderr_tail = r.bytes()?;
    let spec = r.opt(get_spec)?;
    let lifetime = r.opt(get_lifetime)?;
    Ok(AgentSurfaceHandoff {
        surface_id,
        title,
        workspace_name,
        cwd,
        spawned_at_unix_secs,
        byte_seq,
        stdin_fd,
        stdout_fd,
        stderr_fd,
        pid,
        process_group,
        process_start_time,
        agent_cli,
        replay,
        stdout_pending,
        pending_inputs,
        stderr_tail,
        spec,
        lifetime,
    })
}

pub fn decode(bytes: &[u8]) -> Result<DaemonHandoff, DecodeError> {
    let mut r = Reader { bytes, at: 0 };
    if r.take(MAGIC.len()).ok() != Some(MAGIC.as_slice()) {
        return Err(DecodeError::NotAHandoff);
    }
    let version = r.u32()?;
    if !(OLDEST_READABLE..=VERSION_WITH_VIEWER_UNREAD).contains(&version) {
        return Err(DecodeError::Version(version));
    }
    let instance_id = r.bytes()?;
    let mut surfaces = Vec::new();
    let mut replays = Vec::new();
    for _ in 0..r.count()? {
        let surface_id = r.bytes()?;
        let title = r.str()?;
        let workspace_name = r.str()?;
        let cols = r.u16()?;
        let rows = r.u16()?;
        let cwd = r.str()?;
        let spawned_at_unix_secs = r.u64()?;
        let byte_seq = r.u64()?;
        let master_fd = r.i32()?;
        let pid = r.i32()?;
        let process_group = r.i32()?;
        let process_start_time = r.opt(|r| r.u64())?;
        let mut modes = Vec::new();
        for _ in 0..r.count()? {
            modes.push(r.u16()?);
        }
        let mut replay = Vec::new();
        for _ in 0..r.count()? {
            replay.push((r.u64()?, r.slice()?));
        }
        replays.push(replay);
        let screen = r.opt(|r| {
            Ok(ScreenHandoff {
                state: r.bytes()?,
                fed_through: r.u64()?,
            })
        })?;
        let filter_state = r.u8()?;
        let filter_pending = r.bytes()?;
        let spec = r.opt(get_spec)?;
        let lifetime = r.opt(get_lifetime)?;
        if master_fd < 0 || pid <= 0 || process_group <= 0 {
            return Err(DecodeError::Invalid("fd or pid"));
        }
        surfaces.push(SurfaceHandoff {
            surface_id,
            title,
            workspace_name,
            cols,
            rows,
            cwd,
            spawned_at_unix_secs,
            byte_seq,
            master_fd,
            pid,
            process_group,
            process_start_time,
            modes,
            replay: Vec::new(),
            screen,
            filter_state,
            filter_pending,
            spec,
            lifetime,
        });
    }
    let mut exited = Vec::new();
    for _ in 0..r.count()? {
        exited.push((r.bytes()?, get_spec(&mut r)?, r.opt(get_lifetime)?));
    }
    let mut ensured = Vec::new();
    for _ in 0..r.count()? {
        ensured.push(EnsuredHandoff {
            surface_id: r.bytes()?,
            key: r.str()?,
            spec_hash: r.take(32)?.try_into().unwrap(),
            instance_id: r.bytes()?,
            generation: r.u64()?,
            restored: r.flag("restored flag")?,
        });
    }
    let mut workspaces = Vec::new();
    for _ in 0..r.count()? {
        workspaces.push(WorkspaceHandoff {
            id: r.bytes()?,
            name: r.str()?,
            is_default: r.flag("default flag")?,
            allows_empty: r.flag("empty flag")?,
            next_split_id: r.u64()?,
            root: r.opt(|r| get_node(r, 0))?,
        });
    }
    let ephemeral_counter = r.u64()?;
    let mut watched = Vec::new();
    for _ in 0..r.count()? {
        watched.push(r.bytes()?);
    }
    let mut presentation_instances = Vec::new();
    for _ in 0..r.count()? {
        presentation_instances.push((r.str()?, r.u64()?));
    }
    let mut agents = Vec::new();
    if version >= 2 {
        for _ in 0..r.count()? {
            agents.push(get_agent(&mut r)?);
        }
    }
    let mut activity = Vec::new();
    if version >= 3 {
        for _ in 0..r.count()? {
            activity.push(SurfaceActivityHandoff {
                surface_id: r.bytes()?,
                detached_at_ms: r.opt(|r| r.u64())?,
                last_input_unix_ms: r.opt(|r| r.u64())?,
            });
        }
    }
    let mut unwritten_input = Vec::new();
    if version >= VERSION_WITH_INPUT {
        for _ in 0..r.count()? {
            unwritten_input.push((r.bytes()?, r.bytes()?));
        }
    }
    let mut viewer_unread = Vec::new();
    if version >= VERSION_WITH_VIEWER_UNREAD {
        for _ in 0..r.count()? {
            viewer_unread.push((r.i32()?, r.bytes()?));
        }
    }
    if r.at != bytes.len() {
        return Err(DecodeError::Invalid("trailing bytes"));
    }
    let replays = in_parallel(&replays, |replay| {
        let owned = |&(seq, bytes): &(u64, &[u8])| (seq, bytes.to_vec());
        replay.iter().map(owned).collect()
    });
    for (surface, replay) in surfaces.iter_mut().zip(replays) {
        surface.replay = replay;
    }
    Ok(DaemonHandoff {
        manager: ManagerHandoff {
            instance_id,
            surfaces,
            exited,
            ensured,
            agents,
            activity,
            unwritten_input,
            viewer_unread,
        },
        workspaces,
        ephemeral_counter,
        watched,
        presentation_instances,
    })
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn sample() -> DaemonHandoff {
        let pane = |n: u8| NodeHandoff::Pane {
            active: vec![n; 16],
            tabs: vec![vec![n; 16], vec![n + 1; 16]],
        };
        DaemonHandoff {
            manager: sample_manager(),
            workspaces: vec![
                WorkspaceHandoff {
                    id: vec![4; 16],
                    name: "작업".into(),
                    is_default: true,
                    allows_empty: false,
                    next_split_id: 3,
                    root: Some(NodeHandoff::Split {
                        id: 1,
                        vertical: true,
                        divider: 0.3,
                        first: Box::new(pane(1)),
                        second: Box::new(NodeHandoff::Split {
                            id: 2,
                            vertical: false,
                            divider: 0.5,
                            first: Box::new(pane(3)),
                            second: Box::new(pane(5)),
                        }),
                    }),
                },
                WorkspaceHandoff {
                    id: vec![5; 16],
                    name: "empty".into(),
                    is_default: false,
                    allows_empty: true,
                    next_split_id: 1,
                    root: None,
                },
            ],
            ephemeral_counter: 12,
            watched: vec![vec![3; 16]],
            presentation_instances: vec![("project-a".into(), 4)],
        }
    }

    fn sample_manager() -> ManagerHandoff {
        ManagerHandoff {
            instance_id: vec![7; 16],
            surfaces: vec![SurfaceHandoff {
                surface_id: vec![1; 16],
                title: "셸".into(),
                workspace_name: "peer-host".into(),
                cols: 120,
                rows: 40,
                cwd: "/tmp".into(),
                spawned_at_unix_secs: 1_796_000_000,
                byte_seq: 4096,
                master_fd: 9,
                pid: 4242,
                process_group: 4242,
                process_start_time: Some(77),
                modes: vec![1000, 1006],
                replay: vec![(0, b"hello".to_vec()), (5, vec![0x1b, b'['])],
                screen: Some(ScreenHandoff {
                    state: vec![1, 2, 3],
                    fed_through: 7,
                }),
                filter_state: 2,
                filter_pending: vec![0x1b, b'['],
                spec: Some(SpawnSpec {
                    title: "셸".into(),
                    command: "/bin/zsh".into(),
                    args: vec!["-l".into()],
                    cols: 120,
                    rows: 40,
                    cwd: None,
                    kind: SurfaceKind::Pty,
                    agent_cli: String::new(),
                }),
                lifetime: Some(SurfaceLifetime::Session),
            }],
            exited: vec![(
                vec![2; 16],
                SpawnSpec {
                    title: "exited".into(),
                    command: "/bin/sh".into(),
                    args: vec![],
                    cols: 80,
                    rows: 24,
                    cwd: Some("/tmp".into()),
                    kind: SurfaceKind::Pty,
                    agent_cli: String::new(),
                },
                Some(SurfaceLifetime::Declared),
            )],
            ensured: vec![EnsuredHandoff {
                surface_id: vec![1; 16],
                key: "project/leader".into(),
                spec_hash: [9; 32],
                instance_id: vec![7; 16],
                generation: 3,
                restored: true,
            }],
            agents: vec![AgentSurfaceHandoff {
                surface_id: vec![6; 16],
                title: "codex".into(),
                workspace_name: "peer-host".into(),
                cwd: "/tmp".into(),
                spawned_at_unix_secs: 1_796_000_001,
                byte_seq: 11,
                stdin_fd: 12,
                stdout_fd: 13,
                stderr_fd: -1,
                pid: 4343,
                process_group: 4343,
                process_start_time: None,
                agent_cli: "codex".into(),
                replay: vec![(0, b"{\"t\":1}\n".to_vec())],
                stdout_pending: b"{\"t\":".to_vec(),
                pending_inputs: vec![b"turn 1\n".to_vec(), b"turn 2\n".to_vec()],
                stderr_tail: b"warning\n".to_vec(),
                spec: Some(SpawnSpec {
                    title: "codex".into(),
                    command: "/bin/sh".into(),
                    args: vec!["-c".into(), "bridge".into()],
                    cols: 0,
                    rows: 0,
                    cwd: Some("/tmp".into()),
                    kind: SurfaceKind::Agent,
                    agent_cli: "codex".into(),
                }),
                lifetime: Some(SurfaceLifetime::Temporary),
            }],
            activity: vec![
                SurfaceActivityHandoff {
                    surface_id: vec![1; 16],
                    detached_at_ms: Some(1_797_000_000_000),
                    last_input_unix_ms: None,
                },
                SurfaceActivityHandoff {
                    surface_id: vec![6; 16],
                    detached_at_ms: None,
                    last_input_unix_ms: Some(1_797_000_000_500),
                },
            ],
            unwritten_input: vec![],
            viewer_unread: vec![],
        }
    }

    /// What `tests/fixtures/handoff-v1.bin` holds. That file was written by
    /// the version 1 encoder itself, before version 2 existed, and is never
    /// regenerated: it is how this test knows an older image's handoff
    /// still reads.
    fn version_1_fixture() -> DaemonHandoff {
        DaemonHandoff {
            manager: ManagerHandoff {
                instance_id: vec![7; 16],
                surfaces: vec![SurfaceHandoff {
                    surface_id: vec![1; 16],
                    title: "shell".into(),
                    workspace_name: "peer-host".into(),
                    cols: 80,
                    rows: 24,
                    cwd: "/tmp".into(),
                    spawned_at_unix_secs: 1_796_000_000,
                    byte_seq: 12,
                    master_fd: 9,
                    pid: 4242,
                    process_group: 4242,
                    process_start_time: Some(77),
                    modes: vec![1000],
                    replay: vec![(0, b"hello\n".to_vec()), (6, b"world\n".to_vec())],
                    screen: None,
                    filter_state: 0,
                    filter_pending: vec![],
                    spec: Some(SpawnSpec {
                        title: "shell".into(),
                        command: "/bin/sh".into(),
                        args: vec!["-l".into()],
                        cols: 80,
                        rows: 24,
                        cwd: None,
                        kind: SurfaceKind::Pty,
                        agent_cli: String::new(),
                    }),
                    lifetime: Some(SurfaceLifetime::Session),
                }],
                exited: vec![(
                    vec![2; 16],
                    SpawnSpec {
                        title: "exited".into(),
                        command: "/bin/sh".into(),
                        args: vec![],
                        cols: 80,
                        rows: 24,
                        cwd: Some("/tmp".into()),
                        kind: SurfaceKind::Pty,
                        agent_cli: String::new(),
                    },
                    Some(SurfaceLifetime::Declared),
                )],
                ensured: vec![EnsuredHandoff {
                    surface_id: vec![1; 16],
                    key: "project/leader".into(),
                    spec_hash: [9; 32],
                    instance_id: vec![7; 16],
                    generation: 3,
                    restored: true,
                }],
                agents: vec![],
                activity: vec![],
                unwritten_input: vec![],
                viewer_unread: vec![],
            },
            workspaces: vec![WorkspaceHandoff {
                id: vec![4; 16],
                name: "default".into(),
                is_default: true,
                allows_empty: false,
                next_split_id: 1,
                root: Some(NodeHandoff::Pane {
                    active: vec![1; 16],
                    tabs: vec![vec![1; 16]],
                }),
            }],
            ephemeral_counter: 3,
            watched: vec![vec![1; 16]],
            presentation_instances: vec![("project-a".into(), 4)],
        }
    }

    #[test]
    fn a_version_1_file_still_reads() {
        let bytes = include_bytes!("../../tests/fixtures/handoff-v1.bin");
        assert_eq!(version_of(bytes), Ok(1));
        assert_eq!(decode(bytes), Ok(version_1_fixture()));
    }

    #[test]
    fn a_version_1_file_has_no_agent_section_to_read() {
        let mut bytes = include_bytes!("../../tests/fixtures/handoff-v1.bin").to_vec();
        bytes.extend_from_slice(&0u64.to_le_bytes());
        assert_eq!(decode(&bytes), Err(DecodeError::Invalid("trailing bytes")));
    }

    /// `tests/fixtures/handoff-v2.bin` was written by the version 2 encoder
    /// from `sample()` as it was then, before version 3 existed, and is never
    /// regenerated: every image up to 0.316.0-preview.21 writes version 2.
    #[test]
    fn a_version_2_file_still_reads_without_activity() {
        let bytes = include_bytes!("../../tests/fixtures/handoff-v2.bin");
        assert_eq!(version_of(bytes), Ok(2));
        let mut expected = sample();
        expected.manager.activity.clear();
        assert_eq!(decode(bytes), Ok(expected));
    }

    #[test]
    fn a_version_2_file_has_no_activity_section_to_read() {
        let mut bytes = include_bytes!("../../tests/fixtures/handoff-v2.bin").to_vec();
        bytes.extend_from_slice(&0u64.to_le_bytes());
        assert_eq!(decode(&bytes), Err(DecodeError::Invalid("trailing bytes")));
    }

    #[test]
    fn only_a_handoff_with_unwritten_input_is_written_as_version_4() {
        let mut handoff = sample();
        assert_eq!(version_of(&encode(&handoff)), Ok(3));
        handoff.manager.unwritten_input = vec![(vec![1; 16], b"typed\xff".to_vec())];
        let bytes = encode(&handoff);
        assert_eq!(version_of(&bytes), Ok(4));
        assert_eq!(decode(&bytes), Ok(handoff));
        for cut in 0..bytes.len() {
            assert!(decode(&bytes[..cut]).is_err(), "cut at {cut}");
        }
    }

    #[test]
    fn only_a_handoff_with_viewer_unread_is_written_as_version_5() {
        let mut handoff = sample();
        handoff.manager.viewer_unread = vec![(21, b"half a fr\xff".to_vec())];
        for input in [vec![], vec![(vec![1; 16], b"typed".to_vec())]] {
            handoff.manager.unwritten_input = input;
            let bytes = encode(&handoff);
            assert_eq!(version_of(&bytes), Ok(5));
            assert_eq!(decode(&bytes).as_ref(), Ok(&handoff));
            for cut in 0..bytes.len() {
                assert!(decode(&bytes[..cut]).is_err(), "cut at {cut}");
            }
        }
    }

    #[test]
    fn the_fds_of_a_handoff_are_every_master_and_every_open_pipe() {
        // stderr_fd -1 stands for a pipe already closed.
        assert_eq!(sample_manager().fds(), vec![9, 12, 13]);
    }

    #[test]
    fn a_handoff_reads_back_as_written() {
        let handoff = sample();
        assert_eq!(decode(&encode(&handoff)), Ok(handoff));
    }

    #[test]
    fn another_version_is_refused_by_name() {
        let mut bytes = encode(&sample());
        bytes[8..12].copy_from_slice(&(VERSION_WITH_VIEWER_UNREAD + 1).to_le_bytes());
        assert_eq!(
            decode(&bytes),
            Err(DecodeError::Version(VERSION_WITH_VIEWER_UNREAD + 1))
        );
        bytes[8..12].copy_from_slice(&0u32.to_le_bytes());
        assert_eq!(decode(&bytes), Err(DecodeError::Version(0)));
    }

    #[test]
    fn every_truncation_is_refused() {
        let bytes = encode(&sample());
        for cut in 0..bytes.len() {
            assert!(decode(&bytes[..cut]).is_err(), "cut at {cut}");
        }
    }

    #[test]
    fn trailing_bytes_are_refused() {
        let mut bytes = encode(&sample());
        bytes.push(0);
        assert_eq!(decode(&bytes), Err(DecodeError::Invalid("trailing bytes")));
    }

    #[test]
    fn a_huge_count_is_refused_before_it_allocates() {
        let mut bytes = encode(&DaemonHandoff {
            manager: ManagerHandoff {
                instance_id: vec![],
                surfaces: vec![],
                exited: vec![],
                ensured: vec![],
                agents: vec![],
                activity: vec![],
                unwritten_input: vec![],
                viewer_unread: vec![],
            },
            workspaces: vec![],
            ephemeral_counter: 0,
            watched: vec![],
            presentation_instances: vec![],
        });
        // The surface count follows magic, version and the empty instance id.
        let at = MAGIC.len() + 4 + 8;
        bytes[at..at + 8].copy_from_slice(&u64::MAX.to_le_bytes());
        assert_eq!(decode(&bytes), Err(DecodeError::Truncated));
    }

    #[test]
    fn something_else_is_not_a_handoff() {
        assert_eq!(decode(b"{\"json\": true}"), Err(DecodeError::NotAHandoff));
        assert_eq!(decode(b""), Err(DecodeError::NotAHandoff));
    }

    #[test]
    fn a_layout_nested_past_any_real_one_is_refused() {
        let mut node = NodeHandoff::Pane {
            active: vec![1],
            tabs: vec![vec![1]],
        };
        for id in 0..(MAX_TREE_DEPTH as u64 + 2) {
            node = NodeHandoff::Split {
                id,
                vertical: false,
                divider: 0.5,
                first: Box::new(node),
                second: Box::new(NodeHandoff::Pane {
                    active: vec![2],
                    tabs: vec![vec![2]],
                }),
            };
        }
        let mut handoff = sample();
        handoff.workspaces[0].root = Some(node);
        assert_eq!(
            decode(&encode(&handoff)),
            Err(DecodeError::Invalid("layout depth"))
        );
    }
}
