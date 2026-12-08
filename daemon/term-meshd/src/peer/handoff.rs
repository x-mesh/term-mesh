//! What one daemon image leaves for the next when it replaces itself with
//! `exec`: the PTY surfaces it owns, with the history a viewer would otherwise
//! lose.
//!
//! `exec` keeps the pid, so the shells stay this process's children, and it
//! keeps every fd that is not close-on-exec, so the PTY masters stay open.
//! Memory does not survive. This file is the memory that has to: per surface
//! the replay ring with its sequence numbers, the screen engine's state, and
//! the reader's position in an unfinished sequence.
//!
//! The format is this daemon's own and changes with it. A reader refuses any
//! version it was not built for; [`decode`] is also what the next image runs
//! against a trial copy before the old one gives up its place, because after
//! the `exec` there is nobody left to fall back to.

use super::surface::{SpawnSpec, SurfaceKind, SurfaceLifetime};

const MAGIC: &[u8; 8] = b"TMHNDOFF";
/// Bump on any change to the layout below, and whenever the screen engine's
/// own state format changes under it.
pub const VERSION: u32 = 1;

/// What `term-meshd --check-handoff` prints when it could read the file,
/// followed by the [`VERSION`] it reads. The daemon asking takes only this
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
                "handoff format version {found}; this daemon reads version {VERSION}"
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
    fn bytes(&mut self) -> Result<Vec<u8>, DecodeError> {
        let n = self.u64()?;
        if n > MAX_FIELD_BYTES {
            return Err(DecodeError::Invalid("field length"));
        }
        Ok(self.take(n as usize)?.to_vec())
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

pub fn encode(daemon: &DaemonHandoff) -> Vec<u8> {
    let mut w = Writer(Vec::new());
    w.0.extend_from_slice(MAGIC);
    w.u32(VERSION);
    let handoff = &daemon.manager;
    w.bytes(&handoff.instance_id);
    w.u64(handoff.surfaces.len() as u64);
    for s in &handoff.surfaces {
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
    w.0
}

pub fn decode(bytes: &[u8]) -> Result<DaemonHandoff, DecodeError> {
    let mut r = Reader { bytes, at: 0 };
    if r.take(MAGIC.len()).ok() != Some(MAGIC.as_slice()) {
        return Err(DecodeError::NotAHandoff);
    }
    let version = r.u32()?;
    if version != VERSION {
        return Err(DecodeError::Version(version));
    }
    let instance_id = r.bytes()?;
    let mut surfaces = Vec::new();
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
            replay.push((r.u64()?, r.bytes()?));
        }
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
            replay,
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
    if r.at != bytes.len() {
        return Err(DecodeError::Invalid("trailing bytes"));
    }
    Ok(DaemonHandoff {
        manager: ManagerHandoff {
            instance_id,
            surfaces,
            exited,
            ensured,
        },
        workspaces,
        ephemeral_counter,
        watched,
        presentation_instances,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> DaemonHandoff {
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
        }
    }

    #[test]
    fn a_handoff_reads_back_as_written() {
        let handoff = sample();
        assert_eq!(decode(&encode(&handoff)), Ok(handoff));
    }

    #[test]
    fn another_version_is_refused_by_name() {
        let mut bytes = encode(&sample());
        bytes[8..12].copy_from_slice(&(VERSION + 1).to_le_bytes());
        assert_eq!(decode(&bytes), Err(DecodeError::Version(VERSION + 1)));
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
