//! Authoritative workspace layout for a daemon-only peer host.
//!
//! A daemon host has no bonsplit windows — it owns a flat set of forkpty
//! surfaces. This module keeps the split tree those surfaces are arranged
//! in, so `ListWorkspaces` and the `WorkspaceLayoutChanged` push both
//! serialize the SAME tree (a stateless re-tile would reset the user's
//! arrangement on every reconnect).
//!
//! The tree lives in memory only: the PTYs are children of this process,
//! so a daemon restart kills the shells anyway — persisting the layout
//! past them would restore panes onto dead surfaces.
//!
//! Locking contract (matches the rest of `peer::`): the store is wrapped
//! in a `std::sync::Mutex` by its owner; guards are never held across an
//! `.await`, and mutations return owned snapshots so broadcasting happens
//! outside the lock.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use peer_proto::v1::{
    envelope::Payload, workspace_control, workspace_layout, workspace_update, Envelope, PaneTab,
    TeamLeaderCommandRequest, TeamLeaderCommandResponse, Workspace, WorkspaceControl,
    WorkspaceLayout, WorkspaceLayoutChanged, WorkspaceListChanged, WorkspacePane, WorkspaceRemoved,
    WorkspaceSplit, WorkspaceUpdate,
};
use tokio::sync::{mpsc, oneshot, watch};

use super::persist::PersistedWorkspace;
use super::section_timing::{time_section, LOCK_LIMIT, WORKER_LIMIT};
use super::surface::{
    surface_id_from_name, EnsureError, EnsureOutcome, PtyManager, PtySurface, SpawnSpec,
    SurfaceKind, SurfaceLifetime, SurfaceSpec,
};
use crate::monitor::SystemSnapshot;

pub type SurfaceId = Vec<u8>;

/// Proto uses the strings "horizontal" / "vertical" on the wire; anything
/// else is a client bug and the request carrying it is dropped (F4).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Orientation {
    Horizontal,
    Vertical,
}

impl Orientation {
    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "horizontal" => Some(Self::Horizontal),
            "vertical" => Some(Self::Vertical),
            _ => None,
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::Horizontal => "horizontal",
            Self::Vertical => "vertical",
        }
    }
}

/// The client's divider fast-path compares split ids across pushes, so an
/// id must survive every mutation that does not remove its split. Ids are
/// meaningful only within one daemon lifetime (the tree is memory-only),
/// so a counter is enough — no UUID needed.
fn split_id_bytes(id: u64) -> Vec<u8> {
    id.to_be_bytes().to_vec()
}

/// Short hex of a workspace id for log lines — enough to correlate
/// create/remove without dumping the full 16 bytes.
fn hex_prefix(id: &[u8]) -> String {
    id.iter().take(4).map(|b| format!("{b:02x}")).collect()
}

/// Nearest ancestor of `cwd` holding a `.git` entry, or empty when the pane
/// is not inside a repository. Only the host can answer this — a client
/// staring at `/srv/app/backend` cannot tell a project root from one of its
/// subdirectories — so it rides the layout snapshot the wire already builds.
///
/// Memoized per cwd: a pane's directory changes rarely while layout
/// snapshots fire on every split, resize and tab switch, and the walk costs
/// one `exists()` per ancestor. The map is bounded and cleared wholesale
/// when it fills, since a stale entry only outlives an actual `git init`
/// (or a repo being deleted) under that exact path.
pub(super) fn project_root_for(cwd: &str) -> String {
    const MAX_CACHED: usize = 512;
    static CACHE: Mutex<Option<HashMap<String, String>>> = Mutex::new(None);

    if cwd.is_empty() {
        return String::new();
    }
    if let Ok(mut guard) = CACHE.lock() {
        let cache = guard.get_or_insert_with(HashMap::new);
        if let Some(hit) = cache.get(cwd) {
            return hit.clone();
        }
        let resolved = walk_to_git_root(cwd);
        if cache.len() >= MAX_CACHED {
            cache.clear();
        }
        cache.insert(cwd.to_string(), resolved.clone());
        return resolved;
    }
    // Poisoned lock: answering without the cache beats poisoning the wire.
    walk_to_git_root(cwd)
}

fn walk_to_git_root(cwd: &str) -> String {
    let mut dir = PathBuf::from(cwd);
    if !dir.is_absolute() {
        return String::new();
    }
    loop {
        // `.git` is a directory in a normal clone and a FILE in a worktree
        // or submodule, so test for existence rather than for a directory —
        // term-mesh's own worktrees would otherwise report no project.
        let dotgit = dir.join(".git");
        if dotgit.exists() {
            // A linked worktree is a temporary station of its primary
            // project, not a project of its own: an agent working in
            // `demo-executor-260728-a3f2` is working on `demo`, and
            // reporting the worktree path fragmented the sidebar's project
            // grouping into one ghost project per agent. Resolve it to the
            // primary. A submodule's `.git` is also a file but points into
            // `.git/modules/…` — that one IS its own project (ghostty inside
            // term-mesh), so it keeps its own root.
            if let Some(primary) = linked_worktree_primary(&dotgit) {
                return primary;
            }
            return dir.to_string_lossy().into_owned();
        }
        if !dir.pop() {
            return String::new();
        }
    }
}

/// The primary checkout's root when `.git` is a linked-worktree pointer
/// file (`gitdir: <primary>/.git/worktrees/<name>`), else None. Reads the
/// file rather than running git: this sits on the layout-snapshot path.
fn linked_worktree_primary(dotgit: &Path) -> Option<String> {
    if !dotgit.is_file() {
        return None;
    }
    let text = std::fs::read_to_string(dotgit).ok()?;
    let target = text.strip_prefix("gitdir:")?.trim();
    // `<primary>/.git/worktrees/<name>` — anything else (a submodule's
    // `.git/modules/…`, an unrecognised layout) is not a linked worktree.
    let target_path = Path::new(target);
    let worktrees_dir = target_path.parent()?; // …/.git/worktrees
    let git_dir = worktrees_dir.parent()?; // …/.git
    if worktrees_dir.file_name()? != "worktrees" || git_dir.file_name()? != ".git" {
        return None;
    }
    let primary = git_dir.parent()?;
    if !primary.is_absolute() {
        return None;
    }
    Some(primary.to_string_lossy().into_owned())
}

#[derive(Clone, Debug)]
pub enum LayoutNode {
    Split {
        id: u64,
        orientation: Orientation,
        /// Fraction of the first child, clamped to [0.05, 0.95] like the
        /// Swift host's `performSetDivider`.
        divider: f64,
        first: Box<LayoutNode>,
        second: Box<LayoutNode>,
    },
    Pane {
        /// Invariant: `active` is always an element of `tabs`.
        active: SurfaceId,
        tabs: Vec<SurfaceId>,
    },
}

#[derive(Debug, PartialEq, Eq)]
pub enum LayoutError {
    /// Refusing to close the only pane left — an empty workspace has no
    /// meaning on the client, and unlike tmux there is no session to end.
    LastPane,
    /// Target pane / split / tab not in the tree. Callers treat this as a
    /// silent no-op per the fire-and-forget contract.
    NotFound,
}

/// One workspace's tree and the surfaces in it, taken under the host's
/// `workspaces` lock and serialized after its release.
struct LayoutCapture {
    root: Option<LayoutNode>,
    surfaces: HashMap<SurfaceId, Arc<PtySurface>>,
}

impl LayoutCapture {
    /// Serialize the tree for the wire, reading live pane metadata as it
    /// goes. Surfaces that vanished from the manager still serialize (with
    /// empty metadata) so the tree and the wire never disagree about shape.
    ///
    /// Reading a surface makes system calls (its directory, its foreground
    /// process) and takes its child lock, so call this with no host lock
    /// held. Only a pane's active surface is read; a background tab carries
    /// just its title. Not `PtySurface::info`: that also discovers the git
    /// repository for a branch no layout field carries.
    fn into_proto(self) -> Option<WorkspaceLayout> {
        self.root.as_ref().map(|root| self.node_to_proto(root))
    }

    fn node_to_proto(&self, node: &LayoutNode) -> WorkspaceLayout {
        match node {
            LayoutNode::Pane { active, tabs } => {
                let title = |id: &SurfaceId| {
                    self.surfaces
                        .get(id)
                        .map(|surface| surface.display_title())
                        .unwrap_or_default()
                };
                let surface = self.surfaces.get(active);
                let cwd = surface.map(|s| s.current_cwd()).unwrap_or_default();
                let project_root = project_root_for(&cwd);
                // Read once: the pane and its active tab must agree.
                let active_title = title(active);
                WorkspaceLayout {
                    node: Some(workspace_layout::Node::Pane(WorkspacePane {
                        surface_id: active.clone(),
                        title: active_title.clone(),
                        cols: surface.map_or(0, |s| s.cols.load(Ordering::Relaxed)),
                        rows: surface.map_or(0, |s| s.rows.load(Ordering::Relaxed)),
                        cwd,
                        tabs: tabs
                            .iter()
                            .map(|id| PaneTab {
                                surface_id: id.clone(),
                                title: if id == active {
                                    active_title.clone()
                                } else {
                                    title(id)
                                },
                                // This daemon is the session owner itself.
                                session_owner_surface_id: Vec::new(),
                                // A daemon renders no other machine's pane.
                                origin: None,
                            })
                            .collect(),
                        busy: surface.is_some_and(|s| s.is_busy()),
                        project_root,
                        session_owner_surface_id: Vec::new(),
                        origin: None,
                    })),
                }
            }
            LayoutNode::Split {
                id,
                orientation,
                divider,
                first,
                second,
            } => WorkspaceLayout {
                node: Some(workspace_layout::Node::Split(Box::new(WorkspaceSplit {
                    orientation: orientation.as_str().to_string(),
                    divider_position: *divider,
                    first: Some(Box::new(self.node_to_proto(first))),
                    second: Some(Box::new(self.node_to_proto(second))),
                    split_id: split_id_bytes(*id),
                }))),
            },
        }
    }
}

pub struct LayoutStore {
    root: Option<LayoutNode>,
    next_split_id: u64,
}

/// Every mutation returns `Ok(true)` when the tree changed (the caller
/// must broadcast a fresh snapshot), `Ok(false)` when the request was
/// valid but changed nothing, and `Err` when it must be dropped. A failed
/// mutation never leaves the tree partially modified.
impl LayoutStore {
    /// Seed the tree by tiling the startup surfaces into a balanced grid
    /// (orientation alternates by depth, so 4 surfaces make a 2x2). This
    /// is the old stateless `tile_surfaces` demoted to a constructor.
    pub fn balanced_from_surfaces(surfaces: &[Arc<PtySurface>]) -> Self {
        let mut store = Self {
            root: None,
            next_split_id: 1,
        };
        let ids: Vec<SurfaceId> = surfaces.iter().map(|s| s.surface_id.clone()).collect();
        store.root = store.build_balanced(&ids, 0);
        store
    }

    fn build_balanced(&mut self, ids: &[SurfaceId], depth: usize) -> Option<LayoutNode> {
        match ids.len() {
            0 => None,
            1 => Some(LayoutNode::Pane {
                active: ids[0].clone(),
                tabs: vec![ids[0].clone()],
            }),
            n => {
                let mid = n / 2;
                let first = self.build_balanced(&ids[..mid], depth + 1)?;
                let second = self.build_balanced(&ids[mid..], depth + 1)?;
                Some(LayoutNode::Split {
                    id: self.take_split_id(),
                    orientation: if depth % 2 == 0 {
                        Orientation::Horizontal
                    } else {
                        Orientation::Vertical
                    },
                    divider: 0.5,
                    first: Box::new(first),
                    second: Box::new(second),
                })
            }
        }
    }

    fn take_split_id(&mut self) -> u64 {
        let id = self.next_split_id;
        self.next_split_id += 1;
        id
    }

    /// Split the pane containing `pane_id`, placing `new_surface` in the
    /// second half. The existing pane keeps its node identity (tabs and
    /// active selection), so the client can reuse its view for it.
    pub fn split_pane(
        &mut self,
        pane_id: &[u8],
        orientation: Orientation,
        new_surface: SurfaceId,
    ) -> Result<bool, LayoutError> {
        let id = self.take_split_id();
        let Some(root) = self.root.as_mut() else {
            return Err(LayoutError::NotFound);
        };
        if !Self::split_in(root, pane_id, orientation, &new_surface, id, false) {
            // The reserved id is simply skipped; gaps are harmless.
            return Err(LayoutError::NotFound);
        }
        Ok(true)
    }

    fn move_pane(
        &mut self,
        source: &[u8],
        target: &[u8],
        orientation: Orientation,
        first: bool,
    ) -> bool {
        if source == target || !self.surface_ids().iter().any(|id| id == target) {
            return false;
        }
        if !self.remove_surface(source) {
            return false;
        }
        let id = self.take_split_id();
        Self::split_in(
            self.root.as_mut().unwrap(),
            target,
            orientation,
            &source.to_vec(),
            id,
            first,
        )
    }

    fn split_in(
        node: &mut LayoutNode,
        pane_id: &[u8],
        orientation: Orientation,
        new_surface: &SurfaceId,
        split_id: u64,
        insert_first: bool,
    ) -> bool {
        match node {
            LayoutNode::Pane { tabs, .. } => {
                if !tabs.iter().any(|t| t == pane_id) {
                    return false;
                }
                let old = std::mem::replace(
                    node,
                    LayoutNode::Pane {
                        active: new_surface.clone(),
                        tabs: vec![new_surface.clone()],
                    },
                );
                let new_pane = std::mem::replace(
                    node,
                    LayoutNode::Split {
                        id: split_id,
                        orientation,
                        divider: 0.5,
                        first: Box::new(old),
                        second: Box::new(LayoutNode::Pane {
                            active: new_surface.clone(),
                            tabs: vec![new_surface.clone()],
                        }),
                    },
                );
                // `new_pane` was the placeholder we swapped in; drop it.
                drop(new_pane);
                if insert_first {
                    if let LayoutNode::Split { first, second, .. } = node {
                        std::mem::swap(first, second);
                    }
                }
                true
            }
            LayoutNode::Split { first, second, .. } => {
                Self::split_in(
                    first,
                    pane_id,
                    orientation,
                    new_surface,
                    split_id,
                    insert_first,
                ) || Self::split_in(
                    second,
                    pane_id,
                    orientation,
                    new_surface,
                    split_id,
                    insert_first,
                )
            }
        }
    }

    /// Remove the pane containing `pane_id`, promoting its sibling. The
    /// removed pane's surfaces are returned so the caller can kill their
    /// PTYs (outside the layout lock).
    ///
    /// Delegates uniformly to `close_in` regardless of whether `root` is
    /// itself a `Pane` or a `Split` — a bare-`Pane` root with more than
    /// one tab (grown via `add_tab` without ever splitting) must remove
    /// just that tab like any other multi-tab pane, not be refused as the
    /// "last pane". `close_in`'s `Split` branch always resolves a child's
    /// `RemoveMe` into `Closed` by promoting the sibling in its place, so
    /// `RemoveMe` reaching *this* level means `root` itself has no parent
    /// to promote into: it was a `Pane` that just lost its last tab. That
    /// is the only real "last pane" case, and `close_in` leaves the node
    /// unmutated on that path, so putting `root` back is always safe.
    pub fn close_pane(&mut self, pane_id: &[u8]) -> Result<Vec<SurfaceId>, LayoutError> {
        let Some(mut root) = self.root.take() else {
            return Err(LayoutError::NotFound);
        };
        match Self::close_in(&mut root, pane_id) {
            CloseOutcome::NotHere => {
                self.root = Some(root);
                Err(LayoutError::NotFound)
            }
            CloseOutcome::Closed(removed) => {
                self.root = Some(root);
                Ok(removed)
            }
            CloseOutcome::RemoveMe(_) => {
                self.root = Some(root);
                Err(LayoutError::LastPane)
            }
        }
    }

    pub fn close_pane_allow_empty(
        &mut self,
        pane_id: &[u8],
    ) -> Result<Vec<SurfaceId>, LayoutError> {
        if let Some(LayoutNode::Pane { tabs, .. }) = &self.root {
            if tabs.len() == 1 && tabs[0] == pane_id {
                let removed = tabs.clone();
                self.root = None;
                return Ok(removed);
            }
        }
        self.close_pane(pane_id)
    }

    /// Sub-tab close semantics: when the pane has several tabs, closing a
    /// tab keeps the pane; only a pane's last tab removes the pane itself.
    fn close_in(node: &mut LayoutNode, pane_id: &[u8]) -> CloseOutcome {
        match node {
            LayoutNode::Pane { active, tabs } => {
                let Some(idx) = tabs.iter().position(|t| t == pane_id) else {
                    return CloseOutcome::NotHere;
                };
                if tabs.len() > 1 {
                    let removed = tabs.remove(idx);
                    if active == &removed {
                        *active = tabs[idx.min(tabs.len() - 1)].clone();
                    }
                    CloseOutcome::Closed(vec![removed])
                } else {
                    CloseOutcome::RemoveMe(tabs.clone())
                }
            }
            LayoutNode::Split { first, second, .. } => {
                let outcome_first = Self::close_in(first, pane_id);
                let (removed, promote_second) = match outcome_first {
                    CloseOutcome::Closed(removed) => return CloseOutcome::Closed(removed),
                    CloseOutcome::RemoveMe(removed) => (removed, true),
                    CloseOutcome::NotHere => match Self::close_in(second, pane_id) {
                        CloseOutcome::NotHere => return CloseOutcome::NotHere,
                        CloseOutcome::Closed(removed) => return CloseOutcome::Closed(removed),
                        CloseOutcome::RemoveMe(removed) => (removed, false),
                    },
                };
                // Promote the surviving sibling over this split node.
                let placeholder = LayoutNode::Pane {
                    active: Vec::new(),
                    tabs: Vec::new(),
                };
                let sibling = if promote_second {
                    std::mem::replace(second.as_mut(), placeholder)
                } else {
                    std::mem::replace(first.as_mut(), placeholder)
                };
                *node = sibling;
                CloseOutcome::Closed(removed)
            }
        }
    }

    /// Clamped like the Swift host (Provider `performSetDivider`): 0.05–0.95.
    /// Non-finite ratios are adversarial input (F3) and are dropped.
    pub fn set_divider(&mut self, split_id: &[u8], ratio: f64) -> Result<bool, LayoutError> {
        if !ratio.is_finite() {
            return Err(LayoutError::NotFound);
        }
        let clamped = ratio.clamp(0.05, 0.95);
        let Some(root) = self.root.as_mut() else {
            return Err(LayoutError::NotFound);
        };
        match Self::set_divider_in(root, split_id, clamped) {
            None => Err(LayoutError::NotFound),
            Some(changed) => Ok(changed),
        }
    }

    fn set_divider_in(node: &mut LayoutNode, split_id: &[u8], ratio: f64) -> Option<bool> {
        match node {
            LayoutNode::Pane { .. } => None,
            LayoutNode::Split {
                id,
                divider,
                first,
                second,
                ..
            } => {
                if split_id_bytes(*id) == split_id {
                    let changed = (*divider - ratio).abs() > f64::EPSILON;
                    *divider = ratio;
                    Some(changed)
                } else {
                    Self::set_divider_in(first, split_id, ratio)
                        .or_else(|| Self::set_divider_in(second, split_id, ratio))
                }
            }
        }
    }

    /// Add `new_surface` as a tab of the pane containing `pane_id` and
    /// make it active (the Swift host's `newTerminalSurface(focus: true)`).
    pub fn add_tab(&mut self, pane_id: &[u8], new_surface: SurfaceId) -> Result<bool, LayoutError> {
        let Some(root) = self.root.as_mut() else {
            return Err(LayoutError::NotFound);
        };
        if Self::add_tab_in(root, pane_id, &new_surface) {
            Ok(true)
        } else {
            Err(LayoutError::NotFound)
        }
    }

    fn add_tab_in(node: &mut LayoutNode, pane_id: &[u8], new_surface: &SurfaceId) -> bool {
        match node {
            LayoutNode::Pane { active, tabs } => {
                if !tabs.iter().any(|t| t == pane_id) {
                    return false;
                }
                tabs.push(new_surface.clone());
                *active = new_surface.clone();
                true
            }
            LayoutNode::Split { first, second, .. } => {
                Self::add_tab_in(first, pane_id, new_surface)
                    || Self::add_tab_in(second, pane_id, new_surface)
            }
        }
    }

    /// Select `surface_id` as the active tab of the pane containing
    /// `pane_id`. F5: a surface that is not one of the pane's tabs is
    /// adversarial input and is dropped.
    pub fn activate_tab(&mut self, pane_id: &[u8], surface_id: &[u8]) -> Result<bool, LayoutError> {
        let Some(root) = self.root.as_mut() else {
            return Err(LayoutError::NotFound);
        };
        match Self::activate_in(root, pane_id, surface_id) {
            None => Err(LayoutError::NotFound),
            Some(changed) => Ok(changed),
        }
    }

    fn activate_in(node: &mut LayoutNode, pane_id: &[u8], surface_id: &[u8]) -> Option<bool> {
        match node {
            LayoutNode::Pane { active, tabs } => {
                if !tabs.iter().any(|t| t == pane_id) {
                    return None;
                }
                if !tabs.iter().any(|t| t == surface_id) {
                    return None;
                }
                let changed = active != surface_id;
                *active = surface_id.to_vec();
                Some(changed)
            }
            LayoutNode::Split { first, second, .. } => {
                Self::activate_in(first, pane_id, surface_id)
                    .or_else(|| Self::activate_in(second, pane_id, surface_id))
            }
        }
    }

    /// Drop a surface wherever it appears — the dead-watcher path for an
    /// ephemeral (split-spawned) shell that exited on its own. A sole
    /// surviving pane is kept as a dead pane rather than emptying the
    /// tree: a self-exit is not a user request, so there is nothing to
    /// refuse — and nothing left to render if we removed everything.
    pub fn remove_surface(&mut self, surface_id: &[u8]) -> bool {
        match self.close_pane(surface_id) {
            Ok(_) => true,
            Err(LayoutError::LastPane) => false,
            Err(LayoutError::NotFound) => false,
        }
    }

    /// [`capture`](Self::capture) and [`LayoutCapture::into_proto`] in one
    /// step, for a caller that holds no lock over the tree.
    #[cfg(test)]
    pub fn snapshot_proto(&self, manager: &PtyManager) -> Option<WorkspaceLayout> {
        self.capture(manager).into_proto()
    }

    /// Copy what [`LayoutCapture::into_proto`] needs. The tree sits behind
    /// the host's `workspaces` lock, so this reads no surface: it only looks
    /// each one up.
    fn capture(&self, manager: &PtyManager) -> LayoutCapture {
        LayoutCapture {
            root: self.root.clone(),
            surfaces: self
                .surface_ids()
                .into_iter()
                .filter_map(|id| manager.peek(&id).map(|surface| (id, surface)))
                .collect(),
        }
    }

    /// Surface ids currently present in the tree, in-order. Lets the
    /// caller reconcile the tree against the manager (e.g. seed checks in
    /// tests) without exposing the node structure.
    pub fn surface_ids(&self) -> Vec<SurfaceId> {
        let mut out = Vec::new();
        if let Some(root) = &self.root {
            Self::collect_ids(root, &mut out);
        }
        out
    }

    fn collect_ids(node: &LayoutNode, out: &mut Vec<SurfaceId>) {
        match node {
            LayoutNode::Pane { tabs, .. } => out.extend(tabs.iter().cloned()),
            LayoutNode::Split { first, second, .. } => {
                Self::collect_ids(first, out);
                Self::collect_ids(second, out);
            }
        }
    }

    /// Seed a brand-new workspace's tree with its very first pane. Used by
    /// `PeerHost::new_tab` when a `NewTabRequest` carries `workspace_id`
    /// instead of a resolvable `pane_id` — the client's "create the first
    /// pane in this (till now empty) workspace" case, right after
    /// `CreateWorkspaceRequest`. Refuses (returns `false`, tree
    /// untouched) once the tree already has content — that path goes
    /// through `add_tab`/`split_pane` instead, which know how to target
    /// an existing pane.
    pub fn seed_first_pane(&mut self, surface_id: SurfaceId) -> bool {
        if self.root.is_some() {
            return false;
        }
        self.root = Some(LayoutNode::Pane {
            active: surface_id.clone(),
            tabs: vec![surface_id],
        });
        true
    }

    /// Register a daemon-owned surface in the first pane of this workspace.
    /// Ensured runners use this deterministic placement rather than requiring
    /// a client-side picker or an inferred pane target.
    pub fn register_surface(&mut self, surface_id: SurfaceId) -> bool {
        if self.surface_ids().iter().any(|id| id == &surface_id) {
            return false;
        }
        let Some(root) = self.root.as_mut() else {
            return self.seed_first_pane(surface_id);
        };
        Self::register_in_first_pane(root, &surface_id);
        true
    }

    fn register_in_first_pane(node: &mut LayoutNode, surface_id: &SurfaceId) {
        match node {
            LayoutNode::Pane { active, tabs } => {
                tabs.push(surface_id.clone());
                *active = surface_id.clone();
            }
            LayoutNode::Split { first, .. } => Self::register_in_first_pane(first, surface_id),
        }
    }

    /// Explicit runner termination may leave a named workspace empty. This
    /// differs from interactive ClosePane, which still refuses its last pane.
    pub fn remove_surface_allow_empty(&mut self, surface_id: &[u8]) -> bool {
        if matches!(&self.root, Some(LayoutNode::Pane { tabs, .. }) if tabs.len() == 1 && tabs[0] == surface_id)
        {
            self.root = None;
            return true;
        }
        self.close_pane(surface_id).is_ok()
    }

    pub fn is_empty(&self) -> bool {
        self.root.is_none()
    }
}

enum CloseOutcome {
    /// Target pane is not in this subtree.
    NotHere,
    /// Closed a tab (or a descendant pane); subtree structure already fixed.
    Closed(Vec<SurfaceId>),
    /// This whole node must be removed; the parent promotes the sibling.
    RemoveMe(Vec<SurfaceId>),
}

/// Fallback name for the default workspace a daemon-only host always has.
/// Used only as the last-resort name (constructors that skip persistence
/// entirely, e.g. `PeerHost::new`) or as a defensive title in
/// `default_workspace_title` — production boot (`persist::boot`) instead
/// names the default workspace from a persisted rename, the hostname, or
/// `TERMMESH_PEER_WORKSPACE_TITLE`. M1 dropped the prior
/// `surface_id_from_name(DAEMON_WORKSPACE)` id derivation: a workspace's
/// id is now a random 16 bytes assigned once at creation (see
/// `persist::PersistedWorkspace`), so it survives a rename unchanged
/// instead of being re-derivable from (and therefore coupled to) the name.
pub const DAEMON_WORKSPACE: &str = "term-meshd";

/// The start of every key the Mac app ensures for a shell its user opened
/// (`DaemonOwnedPanes.keyPrefix` in the app). Part of the contract between
/// the two: changing one side alone hides these shells from the count the
/// app reads before it replaces the daemon.
pub(crate) const USER_SHELL_KEY_PREFIX: &str = "local-pane-";

/// Outgoing handles of every connection that reached `Ready`, so a layout
/// mutation made over one connection can push the new tree to all of
/// them. Registration hands back an RAII guard; a dropped connection
/// unregisters itself even on panic.
///
/// The lock is only ever held to copy the sender list out — sending
/// happens after the guard is dropped, and with `try_send`, so one slow
/// client (its 128-slot channel full) skips its push instead of stalling
/// everyone else's. A skipped client is stale until the next layout
/// change; that is acceptable for a cosmetic push and avoids unbounded
/// buffering.
pub struct Broadcaster {
    clients: Mutex<HashMap<u64, RegisteredClient>>,
    client_changes: watch::Sender<u64>,
    next_id: AtomicU64,
    next_leader_generation: AtomicU64,
    leader_pending: Mutex<HashMap<Vec<u8>, PendingLeaderResponse>>,
}

#[derive(Clone)]
struct RegisteredClient {
    tx: mpsc::Sender<Envelope>,
    peer_id: Vec<u8>,
    /// The connection's own outgoing seq counter — pushes must continue
    /// each connection's monotonic sequence, not share a global one.
    seq: Arc<AtomicU64>,
    /// Set once this connection sends `SubscribeWorkspaceList`.
    ///
    /// Shared with the connection task, which is the only writer: the
    /// subscription arrives on its receive loop, long after registration.
    /// Without it the roster went to every client on every layout push —
    /// including a viewer watching one pane, which had already been sent
    /// the scoped delta it actually needed.
    wants_roster: Arc<AtomicBool>,
    supports_durable_workspace: bool,
}

struct PendingLeaderResponse {
    generation: u64,
    routes: Vec<PendingLeaderRoute>,
    target_peer_id: Vec<u8>,
    request: TeamLeaderCommandRequest,
    senders: Vec<oneshot::Sender<Result<TeamLeaderCommandResponse, String>>>,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
struct PendingLeaderRoute {
    connection_id: u64,
    correlation_id: u64,
}

impl Broadcaster {
    fn fail_pending_leader_generation_if_matches(
        &self,
        request_id: &[u8],
        generation: u64,
        message: &str,
    ) -> bool {
        let entry = {
            let mut pending = self.leader_pending.lock().unwrap();
            let matches = pending
                .get(request_id)
                .is_some_and(|entry| entry.generation == generation);
            matches.then(|| pending.remove(request_id)).flatten()
        };
        let Some(entry) = entry else { return false };
        for sender in entry.senders {
            let _ = sender.send(Err(message.to_string()));
        }
        true
    }

    /// Retire one unusable connection route. The command remains pending as
    /// long as another connection for the same peer can still answer it.
    fn remove_pending_leader_route(
        &self,
        request_id: &[u8],
        generation: u64,
        route: PendingLeaderRoute,
        message: &str,
    ) -> bool {
        let entry = {
            let mut pending = self.leader_pending.lock().unwrap();
            let Some(entry) = pending.get_mut(request_id) else {
                return false;
            };
            if entry.generation != generation {
                return false;
            }
            let Some(index) = entry
                .routes
                .iter()
                .position(|candidate| *candidate == route)
            else {
                return false;
            };
            entry.routes.swap_remove(index);
            entry
                .routes
                .is_empty()
                .then(|| pending.remove(request_id))
                .flatten()
        };
        let Some(entry) = entry else { return false };
        for sender in entry.senders {
            let _ = sender.send(Err(message.to_string()));
        }
        true
    }

    pub fn new() -> Self {
        let (client_changes, _) = watch::channel(0);
        Self {
            clients: Mutex::new(HashMap::new()),
            client_changes,
            next_id: AtomicU64::new(1),
            next_leader_generation: AtomicU64::new(1),
            leader_pending: Mutex::new(HashMap::new()),
        }
    }

    #[cfg(test)]
    pub fn register(
        self: &Arc<Self>,
        tx: mpsc::Sender<Envelope>,
        seq: Arc<AtomicU64>,
        peer_id: Vec<u8>,
    ) -> BroadcastGuard {
        self.register_with_roster_flag(tx, seq, peer_id, Arc::new(AtomicBool::new(false)), false)
    }

    /// `register`, plus the handle the connection flips when it subscribes to
    /// the workspace roster.
    pub fn register_with_roster_flag(
        self: &Arc<Self>,
        tx: mpsc::Sender<Envelope>,
        seq: Arc<AtomicU64>,
        peer_id: Vec<u8>,
        wants_roster: Arc<AtomicBool>,
        supports_durable_workspace: bool,
    ) -> BroadcastGuard {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.clients.lock().unwrap().insert(
            id,
            RegisteredClient {
                tx,
                peer_id,
                seq,
                wants_roster,
                supports_durable_workspace,
            },
        );
        self.client_changes.send_modify(|generation| {
            *generation = generation.wrapping_add(1);
        });
        BroadcastGuard {
            broadcaster: Arc::clone(self),
            id,
        }
    }

    /// Fan a payload out to every registered connection, stamping each
    /// envelope with that connection's next seq. Clone-then-send: the
    /// guard is released before any channel interaction.
    /// Whether anyone has asked for the workspace roster.
    ///
    /// Checked before the roster is built, not after: assembling it walks
    /// every workspace's pane tree, so with no subscriber the cheapest
    /// correct thing is to never start.
    pub fn has_roster_subscriber(&self) -> bool {
        self.clients
            .lock()
            .unwrap()
            .values()
            .any(|client| client.wants_roster.load(Ordering::Relaxed))
    }

    pub fn all_clients_support_durable_workspace(&self) -> bool {
        let clients = self.clients.lock().unwrap();
        !clients.is_empty()
            && clients
                .values()
                .all(|client| client.supports_durable_workspace)
    }

    /// Send only to connections that subscribed to the roster.
    pub fn broadcast_to_roster_subscribers(&self, payload: &peer_proto::v1::envelope::Payload) {
        let clients: Vec<RegisteredClient> = self
            .clients
            .lock()
            .unwrap()
            .values()
            .filter(|client| client.wants_roster.load(Ordering::Relaxed))
            .cloned()
            .collect();
        self.send_to(clients, payload);
    }

    pub fn broadcast(&self, payload: &peer_proto::v1::envelope::Payload) {
        let clients: Vec<RegisteredClient> =
            self.clients.lock().unwrap().values().cloned().collect();
        self.send_to(clients, payload);
    }

    fn send_to(&self, clients: Vec<RegisteredClient>, payload: &peer_proto::v1::envelope::Payload) {
        for client in clients {
            let env = Envelope {
                seq: client.seq.fetch_add(1, Ordering::Relaxed) + 1,
                correlation_id: 0,
                payload: Some(payload.clone()),
            };
            if client.tx.try_send(env).is_err() {
                tracing::debug!("layout push skipped: peer outgoing channel full or closed");
            }
        }
    }

    /// Send a scoped remote-leader command to an authenticated viewer and
    /// wait for its authoritative control-plane response. The request itself
    /// carries the expiring grant; this router never accepts a lifecycle
    /// method or a filesystem/process field.
    pub async fn call_team_leader(
        &self,
        request: TeamLeaderCommandRequest,
        target_peer_id: &[u8],
    ) -> Result<TeamLeaderCommandResponse, String> {
        if request.request_id.len() != peer_proto::team_leader::REQUEST_ID_BYTES {
            return Err("invalid request_id".into());
        }
        let deadline = tokio::time::Instant::now()
            + Duration::from_secs(peer_proto::team_leader::COMMAND_PENDING_TIMEOUT_SECS);
        let mut client_changes = self.client_changes.subscribe();
        let targets = loop {
            let targets = self
                .clients
                .lock()
                .unwrap()
                .iter()
                .filter(|(_, client)| client.peer_id == target_peer_id)
                .map(|(id, client)| (*id, client.clone()))
                .collect::<Vec<_>>();
            if !targets.is_empty() {
                break targets;
            }
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero()
                || tokio::time::timeout(remaining, client_changes.changed())
                    .await
                    .is_err()
            {
                return Err("authorized peer viewer did not reconnect".into());
            }
        };
        let (tx, rx) = oneshot::channel();
        let mut joined = false;
        let generation;
        let routes;
        {
            let mut pending = self.leader_pending.lock().unwrap();
            if let Some(existing) = pending.get_mut(&request.request_id) {
                if existing.target_peer_id != target_peer_id || existing.request != request {
                    return Err("request_id conflicts with an in-flight request".into());
                }
                existing.senders.push(tx);
                generation = existing.generation;
                routes = Vec::new();
                joined = true;
            } else {
                generation = self.next_leader_generation.fetch_add(1, Ordering::Relaxed);
                routes = targets
                    .iter()
                    .map(|(connection_id, client)| PendingLeaderRoute {
                        connection_id: *connection_id,
                        correlation_id: client.seq.fetch_add(1, Ordering::Relaxed) + 1,
                    })
                    .collect::<Vec<_>>();
                pending.insert(
                    request.request_id.clone(),
                    PendingLeaderResponse {
                        generation,
                        routes: routes.clone(),
                        target_peer_id: target_peer_id.to_vec(),
                        request: request.clone(),
                        senders: vec![tx],
                    },
                );
            }
        }
        if joined {
            return match tokio::time::timeout(
                deadline.saturating_duration_since(tokio::time::Instant::now()),
                rx,
            )
            .await
            {
                Ok(Ok(result)) => result,
                Ok(Err(_)) => Err("peer viewer dropped the command response".into()),
                Err(_) => Err("peer leader command timed out".into()),
            };
        }
        // Re-check every selected connection after installing the pending
        // entry. Disconnects and channel backpressure retire only that route;
        // another connection for the same peer may still answer.
        {
            let registered = self.clients.lock().unwrap();
            for ((_, client), route) in targets.into_iter().zip(routes.iter().copied()) {
                let still_registered = registered
                    .get(&route.connection_id)
                    .is_some_and(|candidate| candidate.peer_id == target_peer_id);
                let sent = still_registered
                    && client
                        .tx
                        .try_send(Envelope {
                            seq: route.correlation_id,
                            correlation_id: 0,
                            payload: Some(Payload::TeamLeaderCommandRequest(request.clone())),
                        })
                        .is_ok();
                if !sent {
                    self.remove_pending_leader_route(
                        &request.request_id,
                        generation,
                        route,
                        "authorized peer viewer is unavailable",
                    );
                }
            }
        }
        match tokio::time::timeout(
            deadline.saturating_duration_since(tokio::time::Instant::now()),
            rx,
        )
        .await
        {
            Ok(Ok(result)) => result,
            Ok(Err(_)) => Err("peer viewer dropped the command response".into()),
            Err(_) => {
                self.fail_pending_leader_generation_if_matches(
                    &request.request_id,
                    generation,
                    "peer leader command timed out",
                );
                Err("peer leader command timed out".into())
            }
        }
    }

    /// Complete a pending reverse request. Duplicate responses are expected
    /// when several attached panes share the same viewer; only the first one
    /// wins, while the local control-plane's request cache prevents duplicate
    /// mutation on the viewer side.
    pub fn resolve_team_leader(
        &self,
        connection_id: u64,
        correlation_id: u64,
        response: TeamLeaderCommandResponse,
    ) -> bool {
        let mut pending = self.leader_pending.lock().unwrap();
        let Some(expected) = pending.get(&response.request_id) else {
            return false;
        };
        if !expected.routes.iter().any(|route| {
            route.connection_id == connection_id && route.correlation_id == correlation_id
        }) {
            return false;
        }
        let Some(expected) = pending.remove(&response.request_id) else {
            return false;
        };
        for sender in expected.senders {
            let _ = sender.send(Ok(response.clone()));
        }
        true
    }
}

pub struct BroadcastGuard {
    broadcaster: Arc<Broadcaster>,
    id: u64,
}

impl BroadcastGuard {
    pub fn connection_id(&self) -> u64 {
        self.id
    }
}

impl Drop for BroadcastGuard {
    fn drop(&mut self) {
        self.broadcaster.clients.lock().unwrap().remove(&self.id);
        self.broadcaster.client_changes.send_modify(|generation| {
            *generation = generation.wrapping_add(1);
        });
        // A reverse leader request may be in flight on several connections
        // for the same peer. Retire only this connection's route and fail the
        // callers immediately only when no route remains.
        let removed = {
            let mut pending = self.broadcaster.leader_pending.lock().unwrap();
            let request_ids = pending
                .iter_mut()
                .filter_map(|(request_id, entry)| {
                    entry.routes.retain(|route| route.connection_id != self.id);
                    entry.routes.is_empty().then(|| request_id.clone())
                })
                .collect::<Vec<_>>();
            request_ids
                .into_iter()
                .filter_map(|request_id| pending.remove(&request_id))
                .collect::<Vec<_>>()
        };
        for entry in removed {
            for sender in entry.senders {
                let _ = sender.send(Err("authorized peer viewer is unavailable".into()));
            }
        }
    }
}

/// One named workspace on a daemon host: its stable id, display name, and
/// the split tree its surfaces are arranged in. A daemon boots with
/// exactly one (`DAEMON_WORKSPACE`); the collection exists so a later task
/// (Create/Rename/Delete workspace RPCs) can grow it without another pass
/// over this module's locking/broadcast plumbing.
pub struct WorkspaceEntry {
    pub id: Vec<u8>,
    pub name: String,
    /// True for exactly one entry in a host's collection at all times.
    /// Invariant enforced by `PeerHost::with_workspaces` (promotes the
    /// first entry if none is marked) and `PeerHost::remove_workspace`
    /// (refuses to remove the entry carrying this flag).
    pub is_default: bool,
    /// Runtime-only marker for an intentionally empty durable session.
    /// Persisted workspaces boot with this false and keep legacy seeding.
    pub allows_empty: bool,
    /// Projects that claimed this workspace; see
    /// `PersistedWorkspace::project_ids`.
    pub project_ids: BTreeSet<String>,
    pub store: LayoutStore,
}

/// One roster entry as returned by `PeerHost::list_workspaces` — the
/// generic (N-workspace) counterpart to the single hardcoded `Workspace`
/// connection.rs's `ListWorkspaces` handler used to build before M2.
pub struct WorkspaceRosterEntry {
    pub id: Vec<u8>,
    pub title: String,
    pub layout: Option<WorkspaceLayout>,
    pub is_default: bool,
}

static ACTIVE_HOST: std::sync::OnceLock<Mutex<Weak<PeerHost>>> = std::sync::OnceLock::new();

/// One durable manifest as an operator sees it (`peer.project_presentations.list`).
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct ProjectPresentationStatus {
    pub project_id: String,
    /// Which instance of this project id the record is. See
    /// `project_presentation_instances`.
    pub instance: u64,
    pub team_name: String,
    pub working_directory: String,
    pub owner_peer_id: String,
    pub leader_surface_id: String,
    pub revision: u64,
    pub referenced_surfaces: usize,
    pub live_surfaces: usize,
    pub directory_present: bool,
}

/// One thing wrong with a durable manifest, and the command that fixes it.
///
/// `severity` separates "this project is already broken" from "this will
/// break the next time something attaches", because the two deserve different
/// urgency from whoever is reading. The remedy is a literal command rather
/// than a description: an operator staring at a host at 2am should be able to
/// copy it, not translate it.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct PeerHostFinding {
    /// Stable machine-readable identifier, e.g. `surface_predates_record`.
    pub code: &'static str,
    /// `error` when the project is already unusable, `warning` when it still
    /// works but rests on something untrue.
    pub severity: &'static str,
    pub project_id: String,
    pub team_name: String,
    /// `leader` or `member` — which slot of the manifest names this surface.
    pub role: &'static str,
    pub surface_id: String,
    /// One sentence an operator can act on, with the numbers that prove it.
    pub detail: String,
    /// A command that repairs this finding.
    pub remedy: String,
    /// Exact arguments for callers that must not parse the human command.
    pub repair_argv: Vec<String>,
}

impl PeerHostFinding {
    fn shell_quote(value: &str) -> String {
        format!("'{}'", value.replace('\'', "'\\''"))
    }

    fn repair(project_id: &str, apply: bool) -> (String, Vec<String>) {
        let mut argv = vec![
            "tm-agent",
            "daemon",
            "project-presentations",
            "prune",
            "--project-id",
            project_id,
        ]
        .into_iter()
        .map(str::to_string)
        .collect::<Vec<_>>();
        if apply {
            argv.push("--apply".into());
        }
        let command = argv
            .iter()
            .map(|arg| Self::shell_quote(arg))
            .collect::<Vec<_>>()
            .join(" ");
        (command, argv)
    }

    fn inspect() -> (String, Vec<String>) {
        let argv = vec!["tm-agent", "daemon", "project-presentations", "list"]
            .into_iter()
            .map(str::to_string)
            .collect::<Vec<_>>();
        let command = argv
            .iter()
            .map(|arg| Self::shell_quote(arg))
            .collect::<Vec<_>>()
            .join(" ");
        (command, argv)
    }

    fn malformed_surface_id(
        record: &super::persist::PersistedProjectPresentation,
        role: &'static str,
        encoded: &str,
        can_prune: bool,
    ) -> Self {
        let (remedy, repair_argv) = if can_prune {
            Self::repair(&record.project_id, true)
        } else {
            Self::inspect()
        };
        let live_note = if can_prune {
            ""
        } else {
            "; another referenced surface is live, so prune would refuse this record"
        };
        Self {
            code: "malformed_surface_id",
            severity: "error",
            project_id: record.project_id.clone(),
            team_name: record.team_name.clone(),
            role,
            surface_id: encoded.to_string(),
            detail: format!(
                "{role} surface id {encoded:?} is not hex and names nothing{live_note}"
            ),
            remedy,
            repair_argv,
        }
    }

    fn surface_missing(
        record: &super::persist::PersistedProjectPresentation,
        role: &'static str,
        encoded: &str,
        can_prune: bool,
    ) -> Self {
        let (remedy, repair_argv) = if can_prune {
            Self::repair(&record.project_id, true)
        } else {
            Self::inspect()
        };
        let live_note = if can_prune {
            ""
        } else {
            "; another referenced surface is live, so prune would refuse this record"
        };
        Self {
            code: "surface_missing",
            severity: "error",
            project_id: record.project_id.clone(),
            team_name: record.team_name.clone(),
            role,
            surface_id: encoded.to_string(),
            detail: format!(
                "{role} surface {encoded} is named by this manifest but no live surface holds it{live_note}"
            ),
            remedy,
            repair_argv,
        }
    }

    fn surface_predates_record(
        record: &super::persist::PersistedProjectPresentation,
        role: &'static str,
        encoded: &str,
        spawned_at_unix_secs: u64,
    ) -> Self {
        let older_by = record
            .created_at_unix_secs
            .saturating_sub(spawned_at_unix_secs);
        let (remedy, repair_argv) = Self::inspect();
        Self {
            code: "surface_predates_record",
            severity: "warning",
            project_id: record.project_id.clone(),
            team_name: record.team_name.clone(),
            role,
            surface_id: encoded.to_string(),
            detail: format!(
                "{role} surface {encoded} was spawned {older_by}s before this manifest was \
                 written. The publisher and daemon can have different wall clocks, so this is \
                 suspicious but does not prove ownership"
            ),
            remedy,
            repair_argv,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct ProjectPresentationPruneSkip {
    pub project_id: String,
    pub reason: &'static str,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct ProjectPresentationPruneReport {
    pub applied: bool,
    pub forced: bool,
    pub backup_path: Option<String>,
    /// Surfaces retired because the removed records held their last durable
    /// reference. Zero is the normal case for a record whose panes another
    /// manifest also names.
    pub terminated_surfaces: usize,
    /// Workspaces the removed records had claimed and that held nothing
    /// anyone used; on a dry run, the ones an apply would remove. See
    /// `PeerHost::reclaim_orphaned_project_workspaces`.
    pub workspaces_removed: Vec<WorkspaceResetEntry>,
    pub removed: Vec<ProjectPresentationStatus>,
    pub skipped: Vec<ProjectPresentationPruneSkip>,
}

/// What a peer state reset is allowed to touch. Deliberately not "everything
/// under the state directory": ensured-surface records, the agent session DB
/// and the sync stores are out of scope, because losing those costs task
/// history and device trust rather than a stale name.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PeerStateResetScope {
    Projects,
    Workspaces,
    All,
}

impl PeerStateResetScope {
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "projects" => Some(Self::Projects),
            "workspaces" => Some(Self::Workspaces),
            "all" => Some(Self::All),
            _ => None,
        }
    }

    fn covers_projects(self) -> bool {
        matches!(self, Self::Projects | Self::All)
    }

    fn covers_workspaces(self) -> bool {
        matches!(self, Self::Workspaces | Self::All)
    }
}

/// One workspace a reset removed, or would remove on `--apply`.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct WorkspaceResetEntry {
    pub workspace_id: String,
    pub name: String,
    /// Host processes this removal kills. A reset is not a tidy-up when this
    /// is non-zero, which is why the dry-run reports it before anything runs.
    pub surfaces: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct WorkspaceResetSkip {
    pub workspace_id: String,
    pub name: String,
    pub reason: &'static str,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct PeerStateResetReport {
    pub applied: bool,
    /// Present when the scope covered manifests. Carries its own backup path
    /// and per-record skip reasons.
    pub projects: Option<ProjectPresentationPruneReport>,
    pub workspaces_backup_path: Option<String>,
    pub workspaces_removed: Vec<WorkspaceResetEntry>,
    pub workspaces_skipped: Vec<WorkspaceResetSkip>,
}

/// Shared state of one daemon peer host: the PTYs, the workspaces they are
/// arranged into, and the connections to push layout changes to. This is
/// what `connection::run` receives instead of a bare `PtyManager`.
///
/// Lock discipline (as everywhere in `peer::`): guards never cross an
/// `.await`, and mutation results are broadcast after unlock. Nesting is
/// one-directional — a method may hold `workspaces` and, separately (never
/// nested), `surface_workspace` — but no code path takes either lock while
/// holding a manager guard, so the order is consistent and cannot
/// deadlock.
/// Reads one surface's agent transcript for a peer that asks for it over
/// `team.call.v1`.
///
/// The reader lives where the session logs and the pane tracker are, so the
/// daemon installs it at boot instead of this module reaching for either.
/// Unset leaves the call refused, which is what every test wants and what any
/// build that cannot resolve sessions has to say.
pub type TranscriptProvider =
    Arc<dyn Fn(&[u8], usize) -> Result<serde_json::Value, String> + Send + Sync>;

/// Installed once at boot, read whenever a peer asks. A global for the same
/// reason `ACTIVE_HOST` is one: the reader is built where the session logs and
/// the pane tracker live, and the host is built inside the peer server.
static TRANSCRIPT_PROVIDER: std::sync::OnceLock<TranscriptProvider> = std::sync::OnceLock::new();

/// Read a surface's transcript without occupying the caller's task.
///
/// The provider touches the filesystem, and a peer connection's reader task
/// also pumps that connection's PTY bytes: a session log read on it stalls
/// the pane. `None` means this build has no provider installed.
pub async fn transcript_off_thread(
    surface_id: Vec<u8>,
    limit: usize,
) -> Option<Result<serde_json::Value, String>> {
    let provider = TRANSCRIPT_PROVIDER.get()?.clone();
    match tokio::task::spawn_blocking(move || provider(&surface_id, limit)).await {
        Ok(value) => Some(value),
        Err(e) => Some(Err(format!("transcript reader failed: {e}"))),
    }
}

/// Install the transcript reader. Called once, at boot.
pub fn set_transcript_provider(provider: TranscriptProvider) {
    let _ = TRANSCRIPT_PROVIDER.set(provider);
}

/// The Claude session running in a surface, as the daemon's pane tracker
/// and session logs know it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClaudeSurfaceSession {
    pub session_id: String,
    pub transcript: std::path::PathBuf,
    /// When the claude process started, in Unix seconds.
    pub started_at: i64,
}

/// Finds the Claude session in a surface. `Ok(None)`: no claude runs there,
/// or it has not written its transcript yet. Installed at boot for the same
/// reason as [`TranscriptProvider`].
pub type ClaudeSessionProvider =
    Arc<dyn Fn(&[u8]) -> Result<Option<ClaudeSurfaceSession>, String> + Send + Sync>;

static CLAUDE_SESSION_PROVIDER: std::sync::OnceLock<ClaudeSessionProvider> =
    std::sync::OnceLock::new();

pub fn set_claude_session_provider(provider: ClaudeSessionProvider) {
    let _ = CLAUDE_SESSION_PROVIDER.set(provider);
}

/// `None` when this build has no provider installed.
pub fn claude_session_provider() -> Option<ClaudeSessionProvider> {
    CLAUDE_SESSION_PROVIDER.get().cloned()
}

/// A command a codex session runs in the background: a child it started as
/// the leader of a session of its own.
#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub struct CodexExecChild {
    pub pid: u32,
    /// Unix seconds, with the kernel's tick resolution.
    pub started_at: f64,
    pub argv: Vec<String>,
}

/// The codex session running in a surface: the rollout its process holds
/// open and the commands it is running.
#[derive(Debug, Clone, PartialEq)]
pub struct CodexSurfaceSession {
    pub session_id: String,
    pub rollout: std::path::PathBuf,
    /// When the codex process started, in Unix seconds.
    pub started_at: i64,
    pub execs: Vec<CodexExecChild>,
}

/// Finds the codex session in a surface. `Ok(None)`: no codex runs there, or
/// it holds no single rollout open.
pub type CodexSessionProvider =
    Arc<dyn Fn(&[u8]) -> Result<Option<CodexSurfaceSession>, String> + Send + Sync>;

static CODEX_SESSION_PROVIDER: std::sync::OnceLock<CodexSessionProvider> =
    std::sync::OnceLock::new();

pub fn set_codex_session_provider(provider: CodexSessionProvider) {
    let _ = CODEX_SESSION_PROVIDER.set(provider);
}

/// `None` when this build has no provider installed.
pub fn codex_session_provider() -> Option<CodexSessionProvider> {
    CODEX_SESSION_PROVIDER.get().cloned()
}

/// `TERMMESH_PANEL_ID` → agent CLI for every pane process the daemon's pane
/// tracker has found. A surface's panel id is its `hex_id`.
pub type SurfaceAgentProvider = Arc<dyn Fn() -> HashMap<String, String> + Send + Sync>;

/// Installed once at boot, like the transcript reader and for the same
/// reason: the pane tracker lives in the daemon, not in the peer server.
static SURFACE_AGENT_PROVIDER: std::sync::OnceLock<SurfaceAgentProvider> =
    std::sync::OnceLock::new();

pub fn set_surface_agent_provider(provider: SurfaceAgentProvider) {
    let _ = SURFACE_AGENT_PROVIDER.set(provider);
}

/// The agent CLI running in each of this host's surfaces, for `HostStats`.
/// Empty when no provider is installed, which every test and embedder gets.
pub fn surface_agents(host: &PeerHost) -> Vec<peer_proto::v1::SurfaceAgent> {
    let Some(provider) = SURFACE_AGENT_PROVIDER.get() else {
        return Vec::new();
    };
    surface_agents_from(&host.pty.list(), &provider())
}

/// Pure half of [`surface_agents`], so the pairing is testable without a
/// running tracker.
pub fn surface_agents_from(
    surfaces: &[Arc<PtySurface>],
    agents_by_panel_id: &HashMap<String, String>,
) -> Vec<peer_proto::v1::SurfaceAgent> {
    if agents_by_panel_id.is_empty() {
        return Vec::new();
    }
    surfaces
        .iter()
        .filter_map(|surface| {
            let cli = agents_by_panel_id.get(&super::surface::hex_id(&surface.surface_id))?;
            Some(peer_proto::v1::SurfaceAgent {
                surface_id: surface.surface_id.clone(),
                cli: cli.clone(),
            })
        })
        .collect()
}

pub struct PeerHost {
    pub pty: Arc<PtyManager>,
    /// Every workspace this host currently serves, keyed by workspace id.
    /// Invariant: never empty after `new()` returns — `DAEMON_WORKSPACE`
    /// always exists.
    pub workspaces: Mutex<HashMap<Vec<u8>, WorkspaceEntry>>,
    pub clients: Arc<Broadcaster>,
    /// Id of the current default entry. Before M3 this was stable for the
    /// daemon's lifetime; M3 lets the default workspace itself be deleted
    /// (`remove_workspace`), promoting a survivor and updating this field,
    /// so it is now a `Mutex` rather than a plain field. Not `pub` — every
    /// reader goes through `default_id()` so the lock discipline lives in
    /// one place; `connection.rs`/`server.rs` never touched the field
    /// directly even when it was public (verified before this change).
    workspace_id: Mutex<Vec<u8>>,
    /// Reverse index from surface id to the workspace whose tree currently
    /// contains it. `surface_id` is globally unique across all workspaces,
    /// so this is a simple flat map. Used to route `apply_control`
    /// mutations and `watch_ephemeral` removals to the right tree without
    /// scanning every workspace.
    surface_workspace: Mutex<HashMap<SurfaceId, Vec<u8>>>,
    /// Held across an abandoned-surface reap's last-pane check and its
    /// `pty.remove`, so two reaps of sibling panes cannot both pass the check
    /// before either has removed anything.
    pub(crate) reap_lock: Mutex<()>,
    /// Names split/new-tab surfaces (`split-1`, `split-2`, …). Host-wide
    /// (not per-workspace) so ephemeral ids never collide across
    /// workspaces.
    ephemeral_counter: AtomicU64,
    /// Makes the counter above unique across daemon *processes*, not just
    /// within one.
    ///
    /// The counter restarts at 1 every time the daemon does, so on its own
    /// the first split pane of every run hashed to the same surface id —
    /// and a pane from a previous run can still be alive to hold it. That
    /// happened: a leader pane spawned minutes after a restart took the id
    /// of a six-day-old orphan, and the viewer attaching to the id it had
    /// been handed reached the wrong surface. Ids are also written into a
    /// project manifest that outlives the process that minted them, so
    /// "lifetime of this daemon" was never true of what they identify.
    ///
    /// A per-process nonce keeps the sequence from ever repeating while
    /// leaving the `\0` prefix — and the declared-name guarantee that rests
    /// on it — exactly as it was.
    ephemeral_nonce: String,
    /// Workspace ids with a debounced layout push currently pending —
    /// collapses a burst of mutations (divider drags especially) against
    /// the SAME workspace into one push, while still letting a different
    /// workspace's mutation schedule (and fire) its own push
    /// independently. Keyed by workspace id rather than a single flag
    /// because M2 made pushes per-workspace (see `schedule_layout_push`).
    pending_pushes: Mutex<HashSet<Vec<u8>>>,
    /// On-disk path the workspace collection is persisted to after every
    /// create/rename/delete. `None` for hosts built without a
    /// persistence path (every test constructor: `new`/`with_workspaces`
    /// default to this) — those mutate in memory only, exactly like
    /// before M1/M2. Production boot (`server::serve`) sets this via
    /// `set_persist_path` right after construction.
    persist_path: Mutex<Option<PathBuf>>,
    /// Serializes each workspace mutation through the snapshot+save boundary,
    /// preventing an older concurrent snapshot from winning the final rename.
    workspace_persistence: Mutex<()>,
    /// Host-level lifecycle boundary covering PTY, layout, and reverse index.
    /// The manager's per-id lock remains authoritative for PTY internals.
    surface_lifecycle: Mutex<HashMap<SurfaceId, Weak<Mutex<()>>>>,
    /// Serializes ownerless shutdown admission with surface creation.
    surface_admission: Mutex<SurfaceAdmission>,
    /// Live system stats for the machine this host runs on, if the daemon
    /// wired its monitor in. `None` for every host built without one (the
    /// test constructors, and any embedder that has no monitor) — those
    /// simply never push `HostStats`, which is the same thing a client
    /// sees when talking to a daemon too old to have it. Set by
    /// `server::serve` right after construction, mirroring `persist_path`.
    monitor: Mutex<Option<watch::Receiver<Option<SystemSnapshot>>>>,
    /// The daemon's agent-team manager, when one was wired in. `None` for
    /// every host built without it (tests, embedders), which is exactly what
    /// a client sees from a daemon too old to answer `ListTeams` — so the
    /// capability is advertised only when this is set.
    teams: Mutex<Option<Arc<tokio::sync::Mutex<crate::headless::HeadlessManager>>>>,
    /// The daemon's task board, when one was wired in.
    ///
    /// Separate from `teams` because they answer different questions: the team
    /// manager knows about running agents, the task board knows where a task
    /// did its work. `team.task.diff` needs the second and nothing else, and a
    /// host without a board answers that method honestly rather than guessing
    /// at a directory.
    agents: Mutex<Option<Arc<crate::agent::AgentSessionManager>>>,
    /// Durable project → surface ownership map. Unlike a workspace layout,
    /// this includes agent surfaces (which intentionally never enter the
    /// tree) and survives every viewer disconnect.
    project_presentations: Mutex<HashMap<String, super::persist::PersistedProjectPresentation>>,
    project_presentations_path: Mutex<Option<PathBuf>>,
    project_presentations_persistence: Mutex<()>,
    /// How many times each project id's manifest has been written or removed.
    ///
    /// Locking: take `project_presentations` first and this second, always.
    /// The counter is only meaningful paired with the record it counts, so a
    /// read or a write that does not hold both can hand out a stale count for
    /// a fresh record — which is the whole defect it exists to prevent.
    ///
    /// Entries outlive their records on purpose. Dropping one when its record
    /// is deleted would restart the count at zero for that project id, and a
    /// republished manifest would again be indistinguishable from the one it
    /// replaced.
    ///
    /// `revision` cannot identify a manifest instance: it restarts at 1
    /// whenever a project id has no record, so a delete followed by a
    /// republish produces a second instance that reads as the first. A repair
    /// that compared revisions alone would accept an observation of the record
    /// that is gone as evidence about the record that replaced it. This only
    /// counts up, and the repair compares it under the same lock that removes.
    project_presentation_instances: Mutex<HashMap<String, u64>>,
    project_presentation_watchers: Mutex<HashSet<Vec<u8>>>,
    /// Surfaces `watch_ephemeral` is waiting on, so a daemon image that
    /// takes over from this one can watch the same ones and no others.
    ephemeral_watched: Mutex<HashSet<SurfaceId>>,
    /// Runs at the start of every roster build, for a test that holds one
    /// open.
    #[cfg(test)]
    roster_build_gate: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
}

struct SurfaceAdmission {
    closed: bool,
}

/// Debounce window for layout pushes. Mirrors the Swift host's 120 ms
/// (`PeerServerHost.scheduleLayoutBroadcast`); the client itself debounces
/// divider sends at 150 ms, so anything in this range coalesces a drag
/// into a handful of pushes instead of hundreds.
const PUSH_DEBOUNCE: Duration = Duration::from_millis(120);
/// Shortest gap between two layout pushes that only carry new pane titles.
/// A busy agent retitles its pane several times a second (a spinner), and
/// every push rebuilds the roster for each subscriber.
const TITLE_PUSH_INTERVAL: Duration = Duration::from_secs(1);

/// Failure modes for `PeerHost::remove_workspace`, wired up to
/// `DeleteWorkspaceRequest` in `connection.rs`. Through M2 the collection-
/// level invariant here was "the default workspace can never be removed";
/// M3 relaxes that to "the LAST workspace can never be removed" — the
/// default is deletable like any other entry as long as a survivor can be
/// promoted to take its place (see `remove_workspace`).
#[derive(Debug, PartialEq, Eq)]
pub enum RemoveWorkspaceError {
    NotFound,
    /// Refusing to remove the only workspace left — un-namespaced control
    /// (and `default_id()`) always needs a home to resolve to.
    LastWorkspace,
}

/// Undoes [`PeerHost::park_for_handoff`] when dropped. A panic between the
/// stop and the `exec` ends only its own task; without this the daemon would
/// run on with every shell's output stopped.
pub struct ResumeOnDrop<'a>(pub &'a PeerHost);

impl Drop for ResumeOnDrop<'_> {
    fn drop(&mut self) {
        self.0.resume_after_handoff();
    }
}

impl PeerHost {
    /// Convenience constructor for callers that don't care about
    /// persistence (every existing test, and any future in-process
    /// caller that just wants a working host): a single default
    /// workspace, freshly random id, `DAEMON_WORKSPACE` as its name.
    /// Production boot goes through `with_workspaces` instead, seeded by
    /// `persist::boot` (see `server::serve`) — so in a non-test build this
    /// constructor's only caller is `server::serve_with_manager`, itself
    /// test-only for the same reason. Kept `pub` (not `#[cfg(test)]`)
    /// because it is the documented entry point for any future in-process
    /// embedder that wants a working host without touching persistence.
    #[allow(dead_code)]
    pub fn new(pty: Arc<PtyManager>) -> Self {
        Self::with_workspaces(
            pty,
            vec![PersistedWorkspace {
                id: super::connection::random_peer_bytes(16),
                name: DAEMON_WORKSPACE.to_string(),
                is_default: true,
                project_ids: Vec::new(),
            }],
        )
    }

    /// Build a host from an already-resolved workspace collection — the
    /// result of `persist::boot`, or a hand-built single entry (`new`).
    /// The manager's current surfaces are tiled into the default entry's
    /// tree exactly like the pre-M1 constructor did; every other entry
    /// starts as an empty workspace (M1 boots named workspaces empty —
    /// only the default one ever inherits startup surfaces).
    ///
    /// Exactly one entry must be `is_default`; if none is (defensive —
    /// `persist::boot` already guards this, but a hand-built `Vec`
    /// passed by some future caller might not), the first entry is
    /// promoted so the collection is never left without a home for
    /// un-namespaced control commands.
    pub fn with_workspaces(pty: Arc<PtyManager>, mut entries: Vec<PersistedWorkspace>) -> Self {
        debug_assert!(
            !entries.is_empty(),
            "workspace collection must never be empty"
        );
        if !entries.iter().any(|e| e.is_default) {
            if let Some(first) = entries.first_mut() {
                first.is_default = true;
            }
        }

        // PTY surfaces only: an agent surface never tiles into a workspace
        // tree. `WorkspacePane` carries no surface_type, so a viewer reading
        // the layout could only render such a pane as a terminal — until the
        // wire can name the kind, staying out of the tree IS the contract
        // (the surface remains reachable through SurfaceList/attach).
        let surfaces: Vec<Arc<PtySurface>> = pty
            .list()
            .into_iter()
            .filter(|s| s.kind() == SurfaceKind::Pty)
            .collect();
        let mut surface_workspace = HashMap::new();
        let mut workspaces = HashMap::new();
        let mut default_id = None;
        for entry in entries {
            let store = if entry.is_default {
                default_id = Some(entry.id.clone());
                for surface in &surfaces {
                    surface_workspace.insert(surface.surface_id.clone(), entry.id.clone());
                }
                LayoutStore::balanced_from_surfaces(&surfaces)
            } else {
                LayoutStore {
                    root: None,
                    next_split_id: 1,
                }
            };
            workspaces.insert(
                entry.id.clone(),
                WorkspaceEntry {
                    id: entry.id,
                    name: entry.name,
                    is_default: entry.is_default,
                    allows_empty: false,
                    project_ids: entry.project_ids.into_iter().collect(),
                    store,
                },
            );
        }
        // Guaranteed by the promotion above: some entry is always default.
        let workspace_id = default_id.expect("workspace collection must contain a default entry");

        Self {
            pty,
            workspaces: Mutex::new(workspaces),
            clients: Arc::new(Broadcaster::new()),
            workspace_id: Mutex::new(workspace_id),
            surface_workspace: Mutex::new(surface_workspace),
            reap_lock: Mutex::new(()),
            ephemeral_counter: AtomicU64::new(1),
            ephemeral_nonce: uuid::Uuid::new_v4().simple().to_string(),
            pending_pushes: Mutex::new(HashSet::new()),
            persist_path: Mutex::new(None),
            workspace_persistence: Mutex::new(()),
            surface_lifecycle: Mutex::new(HashMap::new()),
            surface_admission: Mutex::new(SurfaceAdmission { closed: false }),
            monitor: Mutex::new(None),
            teams: Mutex::new(None),
            agents: Mutex::new(None),
            project_presentations: Mutex::new(HashMap::new()),
            project_presentations_path: Mutex::new(None),
            project_presentations_persistence: Mutex::new(()),
            project_presentation_instances: Mutex::new(HashMap::new()),
            project_presentation_watchers: Mutex::new(HashSet::new()),
            ephemeral_watched: Mutex::new(HashSet::new()),
            #[cfg(test)]
            roster_build_gate: Mutex::new(None),
        }
    }

    /// Stop every surface's reader and return what a new daemon image needs
    /// to carry this host on. No pane can be created until either `exec`
    /// replaces this image or [`PeerHost::resume_after_handoff`] runs: one
    /// created in between would belong to nobody.
    pub async fn park_for_handoff(
        &self,
    ) -> Result<super::handoff::DaemonHandoff, super::surface::HandoffRefusal> {
        {
            let mut admission = self.surface_admission.lock().unwrap();
            if std::mem::replace(&mut admission.closed, true) {
                // Closed by a committed shutdown; that stays closed.
                return Err(super::surface::HandoffRefusal::ShuttingDown);
            }
        }
        let resume = ResumeOnDrop(self);
        let handoff = self.handoff_with(self.pty.park_for_handoff().await?);
        std::mem::forget(resume);
        Ok(handoff)
    }

    /// Undo [`PeerHost::park_for_handoff`] for a handoff that did not happen.
    pub fn resume_after_handoff(&self) {
        self.pty.resume_after_handoff();
        self.surface_admission.lock().unwrap().closed = false;
    }

    /// The handoff as it would be now, with every reader still running. See
    /// [`PtyManager::handoff_trial`].
    pub fn handoff_trial(
        &self,
    ) -> Result<super::handoff::DaemonHandoff, super::surface::HandoffRefusal> {
        Ok(self.handoff_with(self.pty.handoff_trial()?))
    }

    fn handoff_with(
        &self,
        manager: super::handoff::ManagerHandoff,
    ) -> super::handoff::DaemonHandoff {
        fn node(node: &LayoutNode) -> super::handoff::NodeHandoff {
            match node {
                LayoutNode::Split {
                    id,
                    orientation,
                    divider,
                    first,
                    second,
                } => super::handoff::NodeHandoff::Split {
                    id: *id,
                    vertical: *orientation == Orientation::Vertical,
                    divider: *divider,
                    first: Box::new(node_handoff(first)),
                    second: Box::new(node_handoff(second)),
                },
                LayoutNode::Pane { active, tabs } => super::handoff::NodeHandoff::Pane {
                    active: active.clone(),
                    tabs: tabs.clone(),
                },
            }
        }
        fn node_handoff(n: &LayoutNode) -> super::handoff::NodeHandoff {
            node(n)
        }
        let workspaces = self
            .workspaces
            .lock()
            .unwrap()
            .values()
            .map(|entry| super::handoff::WorkspaceHandoff {
                id: entry.id.clone(),
                name: entry.name.clone(),
                is_default: entry.is_default,
                allows_empty: entry.allows_empty,
                next_split_id: entry.store.next_split_id,
                root: entry.store.root.as_ref().map(node),
            })
            .collect();
        super::handoff::DaemonHandoff {
            manager,
            workspaces,
            ephemeral_counter: self.ephemeral_counter.load(Ordering::Relaxed),
            watched: self
                .ephemeral_watched
                .lock()
                .unwrap()
                .iter()
                .cloned()
                .collect(),
            presentation_instances: self
                .project_presentation_instances
                .lock()
                .unwrap()
                .iter()
                .map(|(project_id, count)| (project_id.clone(), *count))
                .collect(),
        }
    }

    /// Arrange the surfaces this host's manager adopted the way the previous
    /// daemon image had them. Call once, right after construction and before
    /// `seed_empty_workspaces`.
    ///
    /// The workspace roster on disk stays the authority for which workspaces
    /// exist; the handoff only says what is inside each. A pane naming a
    /// surface that was not adopted and cannot be respawned is dropped, and a
    /// workspace emptied that way is seeded like any restored one.
    pub fn adopt_layout(
        self: &Arc<Self>,
        handoff_workspaces: Vec<super::handoff::WorkspaceHandoff>,
        ephemeral_counter: u64,
        watched: Vec<Vec<u8>>,
        presentation_instances: Vec<(String, u64)>,
    ) {
        let watched: HashSet<SurfaceId> = watched.into_iter().collect();
        {
            let mut instances = self.project_presentation_instances.lock().unwrap();
            for (project_id, count) in presentation_instances {
                let current = instances.entry(project_id).or_insert(0);
                *current = (*current).max(count);
            }
        }
        fn node(node: super::handoff::NodeHandoff) -> LayoutNode {
            match node {
                super::handoff::NodeHandoff::Split {
                    id,
                    vertical,
                    divider,
                    first,
                    second,
                } => LayoutNode::Split {
                    id,
                    orientation: if vertical {
                        Orientation::Vertical
                    } else {
                        Orientation::Horizontal
                    },
                    divider: divider.clamp(0.05, 0.95),
                    first: Box::new(convert(*first)),
                    second: Box::new(convert(*second)),
                },
                super::handoff::NodeHandoff::Pane { active, tabs } => {
                    LayoutNode::Pane { active, tabs }
                }
            }
        }
        fn convert(n: super::handoff::NodeHandoff) -> LayoutNode {
            node(n)
        }
        self.ephemeral_counter
            .fetch_max(ephemeral_counter, Ordering::Relaxed);
        let mut index = HashMap::new();
        {
            let mut workspaces = self.workspaces.lock().unwrap();
            // `with_workspaces` put every surface in the default workspace.
            for entry in workspaces.values_mut() {
                entry.store = LayoutStore {
                    root: None,
                    next_split_id: 1,
                };
            }
            for handed in handoff_workspaces {
                let Some(entry) = workspaces.get_mut(&handed.id) else {
                    tracing::warn!(
                        "handoff names workspace {} that is not in the roster; its panes are unplaced",
                        hex_prefix(&handed.id)
                    );
                    continue;
                };
                entry.allows_empty = handed.allows_empty;
                let mut store = LayoutStore {
                    root: handed.root.map(node),
                    next_split_id: handed.next_split_id.max(1),
                };
                for surface_id in store.surface_ids() {
                    if self.pty.registered_kind(&surface_id).is_some() {
                        index.insert(surface_id, handed.id.clone());
                    } else {
                        tracing::warn!(
                            "handoff pane {} has no surface behind it; dropped",
                            hex_prefix(&surface_id)
                        );
                        store.remove_surface_allow_empty(&surface_id);
                    }
                }
                entry.store = store;
            }
        }
        *self.surface_workspace.lock().unwrap() = index.clone();
        for surface in self.pty.list() {
            let surface_id = surface.surface_id.clone();
            if !index.contains_key(&surface_id) {
                continue;
            }
            // A watched shell that exited during the handoff still has to
            // leave the tree: watch_ephemeral removes a dead pane at once.
            if watched.contains(&surface_id) {
                self.watch_ephemeral(Arc::clone(&surface));
            }
            if !surface.is_live() {
                continue;
            }
            // Whatever grace timer the previous image had running is gone.
            // Nobody is attached yet, so start one; a viewer that reconnects
            // inside it keeps the pane.
            super::connection::reap_if_abandoned(self, &surface_id);
        }
    }

    fn surface_lifecycle_lock(&self, surface_id: &[u8]) -> Arc<Mutex<()>> {
        let mut locks = self.surface_lifecycle.lock().unwrap();
        locks.retain(|_, lock| lock.strong_count() > 0);
        if let Some(lock) = locks.get(surface_id).and_then(Weak::upgrade) {
            return lock;
        }
        let lock = Arc::new(Mutex::new(()));
        locks.insert(surface_id.to_vec(), Arc::downgrade(&lock));
        lock
    }

    pub fn with_open_surface_admission<T>(&self, body: impl FnOnce() -> T) -> Option<T> {
        let guard = self.surface_admission.lock().unwrap();
        if guard.closed {
            return None;
        }
        Some(body())
    }

    pub fn evaluate_surface_admission(&self, body: impl FnOnce() -> bool) {
        let mut guard = self.surface_admission.lock().unwrap();
        if body() {
            guard.closed = true;
        }
    }

    /// Wire the on-disk persistence path after construction. Kept out of
    /// `with_workspaces` itself so that constructor stays I/O-free (every
    /// existing test calls it directly and must not race real disk
    /// access) — production boot (`server::serve`) calls this once right
    /// after building the host, and every workspace-lifecycle mutation
    /// below (`create_workspace`/`rename_workspace`/`remove_workspace`)
    /// persists through it via `persist_workspaces`.
    pub fn set_persist_path(self: &Arc<Self>, path: PathBuf) {
        self.pty
            .set_ensured_persist_path(super::persist::ensured_surfaces_path(&path));
        let project_path = super::persist::project_presentations_path(&path);
        let records = super::persist::load_project_presentations(&project_path)
            .into_iter()
            .map(|record| (record.project_id.clone(), record))
            .collect();
        *self.project_presentations.lock().unwrap() = records;
        *self.project_presentations_path.lock().unwrap() = Some(project_path);
        *self.persist_path.lock().unwrap() = Some(path);
        for surface in self.pty.list() {
            if self.presentation_references_surface(&surface.surface_id) {
                self.watch_presentation_surface(surface);
            }
        }
    }

    pub fn project_presentations(&self) -> Vec<super::persist::PersistedProjectPresentation> {
        self.project_presentations
            .lock()
            .unwrap()
            .values()
            .cloned()
            .collect()
    }

    /// Publish this host as the process-wide active host so control-socket
    /// RPCs (`peer.project_presentations.*`) can reach it without threading
    /// the handle through `socket::Context`. Mirrors the replay-capacity
    /// static: the daemon has exactly one host, tests construct their own
    /// and never register.
    pub fn register_active_host(self: &Arc<Self>) {
        let slot = ACTIVE_HOST.get_or_init(|| Mutex::new(Weak::new()));
        let mut current = slot.lock().unwrap();
        if let Some(previous) = current.upgrade() {
            if !Arc::ptr_eq(&previous, self) {
                tracing::warn!(
                    "replacing a live active peer host; control RPCs now target the new one"
                );
            }
        }
        *current = Arc::downgrade(self);
    }

    pub fn active_host() -> Option<Arc<PeerHost>> {
        ACTIVE_HOST
            .get()
            .and_then(|slot| slot.lock().unwrap().upgrade())
    }

    /// Surface ids the registry currently reports attachable — the same
    /// liveness the roster advertises, so an administrative view never
    /// disagrees with what a client can see.
    fn live_surface_ids(&self) -> HashSet<Vec<u8>> {
        self.pty
            .list()
            .into_iter()
            .filter(|surface| surface.is_live())
            .map(|surface| surface.surface_id.clone())
            .collect()
    }

    pub(crate) fn has_live_attachable_surfaces(&self) -> bool {
        self.pty.list().into_iter().any(|surface| surface.is_live())
    }

    /// Shells the app's user opened on this machine's daemon that still run.
    /// The app ensures each under a key with this prefix. They belong to no
    /// Project, and replacing the daemon ends them all the same.
    /// The live shells users opened on this machine, for the app to find
    /// the ones no pane shows. `(key, surface)`.
    pub(crate) fn live_user_shells(&self) -> Vec<(String, Arc<PtySurface>)> {
        let live: HashMap<Vec<u8>, Arc<PtySurface>> = self
            .pty
            .list()
            .into_iter()
            .filter(|surface| surface.is_live())
            .map(|surface| (surface.surface_id.clone(), surface))
            .collect();
        let mut shells: Vec<(String, Arc<PtySurface>)> = self
            .pty
            .ensured_keys_with_prefix(USER_SHELL_KEY_PREFIX)
            .into_iter()
            .filter_map(|(surface_id, key)| live.get(&surface_id).map(|s| (key, s.clone())))
            .collect();
        shells.sort_by(|a, b| a.0.cmp(&b.0));
        shells
    }

    pub(crate) fn live_user_shell_count(&self) -> usize {
        let live = self.live_surface_ids();
        self.pty
            .ensured_ids_with_key_prefix(USER_SHELL_KEY_PREFIX)
            .iter()
            .filter(|surface_id| live.contains(*surface_id))
            .count()
    }

    /// Every live surface a stop of this daemon ends, whatever made it: an
    /// ensure under any key, a split, a new tab, a workspace seed, an agent.
    /// Counting by origin missed the splits, and an update that read 0 stopped
    /// a daemon running 27 shells (2026-12-20). Left out is only a declared
    /// surface nobody has attached to or typed into, such as the shell every
    /// daemon starts with: a stop loses nothing of it and the next start
    /// declares it again.
    pub(crate) fn live_surfaces_a_stop_ends(&self) -> usize {
        self.pty
            .list()
            .into_iter()
            .filter(|surface| surface.is_live())
            .filter(|surface| !self.is_untouched_declared(surface))
            .count()
    }

    /// Every live surface's id with the pid of the process started in it.
    pub(crate) fn live_surface_roots(&self) -> Vec<(String, u32)> {
        self.pty
            .list()
            .into_iter()
            .filter(|surface| surface.is_live())
            .filter_map(|surface| {
                let pid = u32::try_from(surface.pid()).ok().filter(|pid| *pid > 0)?;
                Some((hex::encode(&surface.surface_id), pid))
            })
            .collect()
    }

    /// A viewer that left is remembered by its detach time, which outlives
    /// the attach count; like the input time it starts again with each image.
    fn is_untouched_declared(&self, surface: &PtySurface) -> bool {
        self.pty.lifetime(&surface.surface_id) == Some(SurfaceLifetime::Declared)
            && self.pty.attacher_count(&surface.surface_id) == 0
            && self.pty.detached_at_ms(&surface.surface_id).is_none()
            && surface.last_input_unix_ms().is_none()
    }

    /// Every PTY surface with who watches it, what refers to it and when it
    /// was last used: `peer.surfaces.activity` and the `peer_surfaces` GC
    /// category.
    pub(crate) fn surface_activity(&self) -> Vec<crate::gc::PeerSurfaceActivity> {
        let _timing = time_section("surface_activity", WORKER_LIMIT);
        let surfaces = self.pty.list();
        self.pty.prune_detach_times(
            &surfaces
                .iter()
                .map(|surface| surface.surface_id.clone())
                .collect(),
        );
        let ensured: HashMap<Vec<u8>, String> =
            self.pty.ensured_keys_with_prefix("").into_iter().collect();
        let observed_since_ms = crate::IMAGE_STARTED_AT_MS.get().copied().unwrap_or(0);
        let mut rows: Vec<crate::gc::PeerSurfaceActivity> = surfaces
            .iter()
            .map(|surface| {
                let id = &surface.surface_id;
                crate::gc::PeerSurfaceActivity {
                    surface_id: hex::encode(id),
                    title: surface.title.clone(),
                    workspace: surface.workspace_name.clone(),
                    kind: if surface.is_agent() {
                        "agent"
                    } else {
                        "terminal"
                    }
                    .to_string(),
                    lifetime: self.pty.lifetime(id).map(|lifetime| {
                        match lifetime {
                            SurfaceLifetime::Declared => "declared",
                            SurfaceLifetime::Session => "session",
                            SurfaceLifetime::Temporary => "temporary",
                        }
                        .to_string()
                    }),
                    live: surface.is_live(),
                    attachers: self.pty.attacher_count(id),
                    spawned_at_ms: surface.spawned_at_unix_secs.saturating_mul(1000),
                    detached_at_ms: self.pty.detached_at_ms(id),
                    last_output_ms: surface.last_output_unix_ms(),
                    last_input_ms: surface.last_input_unix_ms(),
                    foreground_busy: surface.foreground_workload_active(),
                    project_manifest: self.presentation_references_surface(id),
                    last_pane: self.surface_is_last_pane(id),
                    ensured_key: ensured.get(id).cloned(),
                    observed_since_ms,
                }
            })
            .collect();
        rows.sort_by(|a, b| a.surface_id.cmp(&b.surface_id));
        rows
    }

    /// End an idle surface a GC sweep chose. Checked again under the reaper's
    /// lock: a viewer that attached, a manifest that began naming it, or a
    /// sibling that closed since the plan keeps it.
    pub(crate) fn reclaim_idle_surface(&self, surface_hex: &str) -> Result<(), String> {
        let surface_id =
            hex::decode(surface_hex).map_err(|error| format!("bad surface id: {error}"))?;
        let _reaping = self.reap_lock.lock().unwrap();
        if self.pty.attacher_count(&surface_id) > 0 {
            return Err("attached".into());
        }
        if self.presentation_references_surface(&surface_id) {
            return Err("project_manifest".into());
        }
        if self.surface_is_last_pane(&surface_id) {
            return Err("last_pane".into());
        }
        // Its death wakes the ephemeral watcher, which takes it out of the
        // workspace tree, as for a surface the reaper ends.
        if !self.pty.remove(&surface_id) {
            return Err("surface_gone".into());
        }
        tracing::info!("gc ended idle surface {surface_hex}");
        Ok(())
    }

    pub(crate) fn live_project_surface_count(&self) -> usize {
        let live = self.live_surface_ids();
        let records = self.project_presentations.lock().unwrap();
        records
            .values()
            .flat_map(Self::presentation_surface_ids)
            .collect::<HashSet<_>>()
            .intersection(&live)
            .count()
    }

    fn presentation_status(
        record: &super::persist::PersistedProjectPresentation,
        live: &HashSet<Vec<u8>>,
        instance: u64,
    ) -> ProjectPresentationStatus {
        let ids = Self::presentation_surface_ids(record);
        ProjectPresentationStatus {
            project_id: record.project_id.clone(),
            instance,
            team_name: record.team_name.clone(),
            working_directory: record.working_directory.clone(),
            owner_peer_id: record.owner_peer_id.clone(),
            leader_surface_id: record.leader_surface_id.clone(),
            revision: record.revision,
            referenced_surfaces: ids.len(),
            live_surfaces: ids.iter().filter(|id| live.contains(*id)).count(),
            directory_present: !record.working_directory.is_empty()
                && Path::new(&record.working_directory).is_dir(),
        }
    }

    /// Record that this project id's manifest changed, and report the new
    /// instance. Called for every write and every removal.
    fn bump_presentation_instance(&self, project_id: &str) -> u64 {
        let mut instances = self.project_presentation_instances.lock().unwrap();
        let counter = instances.entry(project_id.to_string()).or_insert(0);
        *counter += 1;
        *counter
    }

    fn presentation_instance(&self, project_id: &str) -> u64 {
        self.project_presentation_instances
            .lock()
            .unwrap()
            .get(project_id)
            .copied()
            .unwrap_or(0)
    }

    /// One durable manifest's facts, or None when nothing holds that id.
    ///
    /// Reads the whole liveness set for a single record on purpose: a repair
    /// must judge the record against the same snapshot a prune would, not
    /// against a cheaper per-surface probe that could disagree with it.
    pub fn project_presentation_status(
        &self,
        project_id: &str,
    ) -> Option<ProjectPresentationStatus> {
        let live = self.live_surface_ids();
        let records = self.project_presentations.lock().unwrap();
        // Read inside the map lock. Taken before it, the count could be the one
        // a delete had already published for a record this then reads fresh.
        let instance = self.presentation_instance(project_id);
        records
            .get(project_id)
            .map(|record| Self::presentation_status(record, &live, instance))
    }

    /// Every durable manifest with the facts an operator needs to judge it:
    /// how many of its surfaces are live and whether its directory exists.
    pub fn project_presentation_statuses(&self) -> Vec<ProjectPresentationStatus> {
        let live = self.live_surface_ids();
        let mut statuses: Vec<_> = self
            .project_presentations
            .lock()
            .unwrap()
            .values()
            .map(|record| {
                let instance = self.presentation_instance(&record.project_id);
                Self::presentation_status(record, &live, instance)
            })
            .collect();
        statuses.sort_by(|a, b| a.project_id.cmp(&b.project_id));
        statuses
    }

    /// Host-side removal of manifests nothing can resume.
    ///
    /// This bypasses ownership on purpose, so it is the path for records
    /// another installation owns, which protocol deletion answers `not_owner`
    /// for. Two callers reach it: the local operator over the control socket,
    /// and — only with `expected` naming an exact instance it already observed
    /// stale — the `project.presentation.repair.v1` handler.
    ///
    /// Selection: with `project_ids` the named records are candidates; without
    /// them only records whose working directory is gone. A record with any
    /// live surface is never removed, whichever way it was selected — a
    /// project that is merely idle must stay resumable. `apply = false`
    /// reports without writing; an applied prune first copies the current
    /// file to a timestamped `.bak`.
    ///
    /// A workspace goes only when the removed records were the last to claim
    /// it and it holds nothing anyone used; see
    /// `reclaim_orphaned_project_workspaces`. Every other workspace is left
    /// exactly as it was.
    ///
    /// Removing a record does drop its surfaces' last durable reference. A
    /// declared surface has no death watcher on purpose — its dead pane stays
    /// in the tree and revives on the next attach — so leaving them behind
    /// strands panes nothing can revive or reach. Whatever no remaining
    /// manifest names is therefore retired here, exactly as the owner-side
    /// delete does.
    pub fn prune_stale_project_presentations(
        self: &Arc<Self>,
        project_ids: &[String],
        apply: bool,
    ) -> Result<ProjectPresentationPruneReport, &'static str> {
        self.prune_stale_project_presentations_expecting(project_ids, apply, None)
    }

    /// `expected` is `(project_id, instance)`: the record that id held when
    /// the caller observed it stale. It is checked under the lock that
    /// commits, so a manifest deleted and republished between the observation
    /// and here is refused instead of removed unseen.
    pub fn prune_stale_project_presentations_expecting(
        self: &Arc<Self>,
        project_ids: &[String],
        apply: bool,
        expected: Option<(&str, u64)>,
    ) -> Result<ProjectPresentationPruneReport, &'static str> {
        self.prune_project_presentations(project_ids, apply, expected, false)
    }

    /// Host operators can explicitly retire live projects; peer repair cannot.
    pub fn force_prune_project_presentations(
        self: &Arc<Self>,
        project_ids: &[String],
        apply: bool,
    ) -> Result<ProjectPresentationPruneReport, &'static str> {
        self.prune_project_presentations(project_ids, apply, None, true)
    }

    fn prune_project_presentations(
        self: &Arc<Self>,
        project_ids: &[String],
        apply: bool,
        expected: Option<(&str, u64)>,
        force: bool,
    ) -> Result<ProjectPresentationPruneReport, &'static str> {
        let _persist_guard = self.project_presentations_persistence.lock().unwrap();
        let live = self.live_surface_ids();
        let mut records = self.project_presentations.lock().unwrap();
        let explicit = !project_ids.is_empty();
        let mut targets: Vec<String> = if explicit {
            project_ids.to_vec()
        } else {
            records.keys().cloned().collect()
        };
        targets.sort();
        targets.dedup();

        let mut removed = Vec::new();
        let mut skipped = Vec::new();
        for project_id in targets {
            let Some(record) = records.get(&project_id) else {
                skipped.push(ProjectPresentationPruneSkip {
                    project_id,
                    reason: "not_found",
                });
                continue;
            };
            let status =
                Self::presentation_status(record, &live, self.presentation_instance(&project_id));
            if !force && status.live_surfaces > 0 {
                skipped.push(ProjectPresentationPruneSkip {
                    project_id,
                    reason: "live",
                });
                continue;
            }
            if let Some((expected_id, expected_instance)) = expected {
                if expected_id == project_id && status.instance != expected_instance {
                    skipped.push(ProjectPresentationPruneSkip {
                        project_id,
                        reason: "record_changed",
                    });
                    continue;
                }
            }
            if !force && !explicit && status.directory_present {
                skipped.push(ProjectPresentationPruneSkip {
                    project_id,
                    reason: "directory_present",
                });
                continue;
            }
            removed.push(status);
        }

        if !apply || removed.is_empty() {
            let going: HashSet<&str> = removed
                .iter()
                .map(|status| status.project_id.as_str())
                .collect();
            let (live_projects, referenced) = Self::presentation_claims(
                records
                    .values()
                    .filter(|record| !going.contains(record.project_id.as_str())),
            );
            // Every candidate passed with no live surface, or under `force`:
            // an apply takes each surface no remaining record names.
            let leaving: HashSet<Vec<u8>> = records
                .values()
                .filter(|record| going.contains(record.project_id.as_str()))
                .flat_map(Self::presentation_surface_ids)
                .filter(|surface_id| !referenced.contains(surface_id))
                .collect();
            drop(records);
            let going: HashSet<String> = going.into_iter().map(String::from).collect();
            let workspaces_removed = self
                .orphaned_project_workspaces(&live_projects, &referenced, &leaving, Some(&going))
                .into_iter()
                .map(|(_, entry)| entry)
                .collect();
            return Ok(ProjectPresentationPruneReport {
                applied: false,
                forced: force,
                backup_path: None,
                terminated_surfaces: 0,
                workspaces_removed,
                removed,
                skipped,
            });
        }

        // The liveness set above is a snapshot: an attach can respawn a dead
        // surface (`get_or_respawn`) between it and the removal below. Look
        // again before committing so a record that just came back to life is
        // reported as live instead of removed.
        //
        // Liveness lives in the PtyManager, not under the records lock this
        // holds, so `get_or_respawn` can revive a surface at any point in
        // here. The gap between the last read and the removal is therefore
        // the whole exposure, and it used to span a file copy. It is asked
        // twice now: once as a cheap filter that can return without writing a
        // backup at all, and again after the backup, immediately before the
        // records leave the map. That leaves an in-memory partition rather
        // than disk I/O in the window. It does not close it — closing it
        // means holding the reservation `get_or_respawn` takes, which would
        // put a records → reservation order against the reservation → records
        // one the PTY paths already use.
        let still_dead =
            |records: &HashMap<String, super::persist::PersistedProjectPresentation>,
             candidates: Vec<ProjectPresentationStatus>,
             skipped: &mut Vec<ProjectPresentationPruneSkip>| {
                if force {
                    return candidates;
                }
                let live_now = self.live_surface_ids();
                let (dead, revived): (Vec<_>, Vec<_>) =
                    candidates.into_iter().partition(|status| {
                        records
                            .get(&status.project_id)
                            .map(|record| {
                                let instance = self.presentation_instance(&status.project_id);
                                Self::presentation_status(record, &live_now, instance).live_surfaces
                                    == 0
                            })
                            .unwrap_or(false)
                    });
                for status in revived {
                    skipped.push(ProjectPresentationPruneSkip {
                        project_id: status.project_id,
                        reason: "live",
                    });
                }
                dead
            };

        let removed = still_dead(&records, removed, &mut skipped);
        if removed.is_empty() {
            return Ok(ProjectPresentationPruneReport {
                applied: false,
                forced: force,
                backup_path: None,
                terminated_surfaces: 0,
                workspaces_removed: Vec::new(),
                removed,
                skipped,
            });
        }
        let path = self.project_presentations_path.lock().unwrap().clone();
        let backup_path = match &path {
            Some(path) => super::persist::backup_state_file(path)?,
            None => None,
        };
        let removed = still_dead(&records, removed, &mut skipped);
        if removed.is_empty() {
            // The backup is already written. Reporting it is the point: it is
            // the only trace that this ran at all.
            return Ok(ProjectPresentationPruneReport {
                applied: false,
                forced: force,
                backup_path,
                terminated_surfaces: 0,
                workspaces_removed: Vec::new(),
                removed,
                skipped,
            });
        }
        let previous: Vec<_> = removed
            .iter()
            .filter_map(|status| records.remove(&status.project_id))
            .collect();
        if let Some(path) = &path {
            let snapshot: Vec<_> = records.values().cloned().collect();
            if super::persist::save_project_presentations(path, &snapshot).is_err() {
                for record in previous {
                    records.insert(record.project_id.clone(), record);
                }
                // The records are back, so nothing lost a reference and no
                // instance changed: a rolled-back prune must be invisible.
                return Err("persistence_failed");
            }
        }
        // Surfaces the removed records named that nothing left names. Computed
        // while the map is still locked so a concurrent upsert cannot make a
        // still-referenced surface look orphaned.
        let orphaned: Vec<Vec<u8>> = previous
            .iter()
            .flat_map(Self::presentation_surface_ids)
            .filter(|surface_id| {
                let encoded = hex::encode(surface_id);
                !records.values().any(|record| {
                    record.leader_surface_id == encoded
                        || record
                            .members
                            .iter()
                            .any(|member| member.surface_id == encoded)
                })
            })
            .collect();
        // Under the map lock, with the removal: a counter bumped after the
        // records lock is released leaves a window where a republished
        // manifest reads with the count of the record it replaced.
        for status in &removed {
            self.bump_presentation_instance(&status.project_id);
        }
        drop(records);
        drop(_persist_guard);
        // Same shape as the owner-side delete: take each surface's lifecycle
        // lock and re-check the reference under it, so a manifest published
        // between the snapshot above and here keeps its pane.
        let mut terminated_surfaces = 0;
        let mut failed_surfaces = HashSet::new();
        for surface_id in orphaned {
            let lifecycle = self.surface_lifecycle_lock(&surface_id);
            let Ok(_lifecycle_guard) = lifecycle.lock() else {
                failed_surfaces.insert(surface_id);
                continue;
            };
            if !self.presentation_references_surface(&surface_id) {
                let result = if force {
                    self.terminate_surface_locked(&surface_id)
                } else {
                    self.retire_surface_locked(&surface_id)
                };
                match result {
                    Ok(true) => terminated_surfaces += 1,
                    Ok(false) => {}
                    Err(_) => {
                        failed_surfaces.insert(surface_id);
                    }
                }
            }
        }
        let mut removed = removed;
        if force && !failed_surfaces.is_empty() {
            // A failed termination must retain its manifest so the operator can retry.
            let _persist_guard = self.project_presentations_persistence.lock().unwrap();
            let mut records = self.project_presentations.lock().unwrap();
            for record in previous {
                if Self::presentation_surface_ids(&record)
                    .iter()
                    .any(|id| failed_surfaces.contains(id))
                {
                    removed.retain(|status| status.project_id != record.project_id);
                    skipped.push(ProjectPresentationPruneSkip {
                        project_id: record.project_id.clone(),
                        reason: "surface_termination_failed",
                    });
                    records.entry(record.project_id.clone()).or_insert(record);
                }
            }
            if let Some(path) = &path {
                let snapshot: Vec<_> = records.values().cloned().collect();
                super::persist::save_project_presentations(path, &snapshot)
                    .map_err(|_| "persistence_failed")?;
            }
        }
        let pruned: HashSet<String> = removed
            .iter()
            .map(|status| status.project_id.clone())
            .collect();
        let workspaces_removed = self.reclaim_project_workspaces(Some(&pruned));
        self.broadcast_workspace_roster();
        Ok(ProjectPresentationPruneReport {
            applied: true,
            forced: force,
            backup_path,
            terminated_surfaces,
            workspaces_removed,
            removed,
            skipped,
        })
    }

    /// Empty this host's durable peer state so a name it still holds stops
    /// blocking a new Project.
    ///
    /// Distinct from `prune_stale_project_presentations`, which only reclaims
    /// what nothing could resume: an idle manifest whose working directory
    /// still exists is skipped there, and a project folder does not disappear,
    /// so a leader that died leaves a record that never becomes a candidate.
    /// A reset is the operator saying "remove it anyway".
    ///
    /// What it still refuses is live work. A manifest with a live surface, and
    /// the default workspace, are reported as skipped rather than removed —
    /// the point is to clear names, not to kill sessions the user can see.
    /// Removing a non-default workspace does kill that workspace's processes
    /// (`remove_workspace`), so the dry-run names the surface count first.
    ///
    /// Workspaces go first, and under `All` that ordering is the whole point.
    /// A manifest whose leader lives in a named workspace is live right up
    /// until that workspace is removed, so pruning first would skip it as
    /// `live`, kill its leader moments later, and leave the operator holding
    /// the name they asked to have cleared — the exact failure this command
    /// exists to end. Running the removal first means the prune sees the
    /// post-removal surface set: `remove_workspace` drops each surface from
    /// the registry synchronously, so `live_surface_ids` is already current.
    ///
    /// It also puts every failure that can abort the call before the first
    /// manifest is deleted. The workspace backup is the one step here that
    /// returns `Err`, and returning it early costs nothing, where returning
    /// it after the prune would discard the report carrying that prune's own
    /// backup path.
    pub fn reset_peer_state(
        self: &Arc<Self>,
        scope: PeerStateResetScope,
        apply: bool,
    ) -> Result<PeerStateResetReport, &'static str> {
        let mut removed = Vec::new();
        let mut skipped = Vec::new();
        let mut workspaces_backup_path = None;

        if scope.covers_workspaces() {
            let default_id = self.default_id();
            let inventory: Vec<(Vec<u8>, String, bool, usize)> = {
                let workspaces = self.workspaces.lock().unwrap();
                workspaces
                    .iter()
                    .map(|(id, entry)| {
                        (
                            id.clone(),
                            entry.name.clone(),
                            entry.is_default,
                            entry.store.surface_ids().len(),
                        )
                    })
                    .collect()
            };

            let mut candidates = Vec::new();
            for (id, name, is_default, surfaces) in inventory {
                if is_default || id == default_id {
                    skipped.push(WorkspaceResetSkip {
                        workspace_id: hex::encode(&id),
                        name,
                        reason: "default",
                    });
                    continue;
                }
                candidates.push((id, name, surfaces));
            }
            candidates.sort_by(|a, b| a.1.cmp(&b.1));

            if !apply {
                removed = candidates
                    .into_iter()
                    .map(|(id, name, surfaces)| WorkspaceResetEntry {
                        workspace_id: hex::encode(&id),
                        name,
                        surfaces,
                    })
                    .collect();
            } else if !candidates.is_empty() {
                let path = self.persist_path.lock().unwrap().clone();
                if let Some(path) = &path {
                    workspaces_backup_path = super::persist::backup_state_file(path)?;
                }
                for (id, name, surfaces) in candidates {
                    // `remove_workspace` persists and broadcasts on its own,
                    // and refuses to leave the host with no workspace at all.
                    match self.remove_workspace(&id) {
                        Ok(()) => removed.push(WorkspaceResetEntry {
                            workspace_id: hex::encode(&id),
                            name,
                            surfaces,
                        }),
                        Err(RemoveWorkspaceError::LastWorkspace) => {
                            skipped.push(WorkspaceResetSkip {
                                workspace_id: hex::encode(&id),
                                name,
                                reason: "last_workspace",
                            })
                        }
                        Err(RemoveWorkspaceError::NotFound) => skipped.push(WorkspaceResetSkip {
                            workspace_id: hex::encode(&id),
                            name,
                            reason: "not_found",
                        }),
                    }
                }
            }
        }

        let projects = if scope.covers_projects() {
            // Every id named explicitly: that is what makes the prune ignore
            // `directory_present`, which is the whole reason a dead leader's
            // record survives an ordinary prune.
            let ids: Vec<String> = self
                .project_presentations
                .lock()
                .unwrap()
                .keys()
                .cloned()
                .collect();
            Some(self.prune_stale_project_presentations(&ids, apply)?)
        } else {
            None
        };

        let applied = apply
            && (projects.as_ref().is_some_and(|report| report.applied) || !removed.is_empty());
        Ok(PeerStateResetReport {
            applied,
            projects,
            workspaces_backup_path,
            workspaces_removed: removed,
            workspaces_skipped: skipped,
        })
    }

    /// Every surface id a stored manifest names, leader first.
    ///
    /// Malformed entries are skipped rather than failing the caller: a record
    /// that reached the map already passed validation, and a reap list is not
    /// the place to discover otherwise.
    fn presentation_surface_ids(
        record: &super::persist::PersistedProjectPresentation,
    ) -> Vec<Vec<u8>> {
        std::iter::once(&record.leader_surface_id)
            .chain(record.members.iter().map(|member| &member.surface_id))
            .filter_map(|encoded| hex::decode(encoded).ok())
            .collect()
    }

    /// Read-only health check over this host's durable manifests.
    ///
    /// Written because diagnosing a lost leader took an ssh session, `ps`,
    /// `ss -lxp`, and reading `/proc/<pid>/environ` by hand — and the one
    /// number an operator would have reached for was reassuring and wrong.
    /// `peer.project_presentations.list` reported the project's surfaces as
    /// 5 live out of 5 referenced while its leader id resolved to a six-day-old
    /// orphan from a previous daemon run. Every check here is a fact that
    /// listing could not express.
    ///
    /// Nothing is removed and nothing is signalled: each finding names an
    /// existing command that would repair it, so the operator stays the one
    /// who decides.
    pub fn diagnose(&self) -> Vec<PeerHostFinding> {
        let live: HashMap<Vec<u8>, Arc<super::surface::PtySurface>> = self
            .pty
            .list()
            .into_iter()
            .filter(|surface| surface.is_live())
            .map(|surface| (surface.surface_id.clone(), surface))
            .collect();

        let records: Vec<_> = self
            .project_presentations
            .lock()
            .unwrap()
            .values()
            .cloned()
            .collect();

        let mut findings = Vec::new();
        for record in records {
            let mut labelled = vec![("leader", record.leader_surface_id.clone())];
            labelled.extend(
                record
                    .members
                    .iter()
                    .map(|member| ("member", member.surface_id.clone())),
            );
            let live_references = labelled
                .iter()
                .filter_map(|(_, encoded)| hex::decode(encoded).ok())
                .filter(|id| live.contains_key(id))
                .count();
            let can_prune = live_references == 0;

            for (role, encoded) in labelled {
                let Some(id) = hex::decode(&encoded).ok() else {
                    findings.push(PeerHostFinding::malformed_surface_id(
                        &record, role, &encoded, can_prune,
                    ));
                    continue;
                };
                let Some(surface) = live.get(&id) else {
                    findings.push(PeerHostFinding::surface_missing(
                        &record, role, &encoded, can_prune,
                    ));
                    continue;
                };
                // A surface that already existed when the manifest was written
                // cannot be one the manifest created. Records written before
                // `created_at_unix_secs` existed carry 0 and are not judged;
                // neither is a surface whose spawn clock is unavailable.
                if record.created_at_unix_secs > 0
                    && surface.spawned_at_unix_secs > 0
                    && surface.spawned_at_unix_secs < record.created_at_unix_secs
                {
                    findings.push(PeerHostFinding::surface_predates_record(
                        &record,
                        role,
                        &encoded,
                        surface.spawned_at_unix_secs,
                    ));
                }
            }
        }
        findings.sort_by(|a, b| {
            (&a.project_id, &a.code, &a.surface_id).cmp(&(&b.project_id, &b.code, &b.surface_id))
        });
        findings
    }

    #[cfg(test)]
    pub fn delete_project_presentation(
        self: &Arc<Self>,
        owner_peer_ids: &[Vec<u8>],
        project_id: &str,
    ) -> Result<bool, &'static str> {
        self.delete_project_presentation_with_released(owner_peer_ids, project_id)
            .map(|released| released.is_some())
    }

    /// Remove one manifest and retire surfaces that lost their final Project reference.
    ///
    /// The ids are taken from the record this call actually removed, while
    /// the persistence and records locks are still held. A caller that reads
    /// the manifest first and deletes second would be reaping a snapshot: a
    /// replace landing in between makes it release surfaces the live manifest
    /// still names while stranding the ones that really lost their last
    /// reference. `Ok(None)` means there was no such project — nothing was
    /// removed and nothing is released. Losing THIS manifest's reference is
    /// not the same as being unreferenced, so another project naming the same
    /// surface still protects it. The persistence guard stays held through the
    /// final-reference decision; surface lifecycle locks serialize retirement
    /// against a concurrent upsert's under-lock liveness recheck.
    pub(crate) fn delete_project_presentation_with_released(
        self: &Arc<Self>,
        owner_peer_ids: &[Vec<u8>],
        project_id: &str,
    ) -> Result<Option<Vec<Vec<u8>>>, &'static str> {
        if owner_peer_ids.is_empty()
            || owner_peer_ids.iter().any(|id| id.len() != 16)
            || project_id.is_empty()
            || project_id.len() > 128
        {
            return Err("invalid_manifest");
        }
        let _persist_guard = self.project_presentations_persistence.lock().unwrap();
        let mut records = self.project_presentations.lock().unwrap();
        let Some(existing) = records.get(project_id) else {
            return Ok(None);
        };
        if !owner_peer_ids
            .iter()
            .any(|peer_id| existing.owner_peer_id == hex::encode(peer_id))
        {
            return Err("not_owner");
        }
        let previous = records.remove(project_id).expect("checked above");
        let released = Self::presentation_surface_ids(&previous);
        if let Some(path) = self.project_presentations_path.lock().unwrap().clone() {
            let snapshot: Vec<_> = records.values().cloned().collect();
            if super::persist::save_project_presentations(&path, &snapshot).is_err() {
                // The record is back, so its surfaces never lost their
                // reference: a rolled-back delete releases nothing.
                records.insert(project_id.to_string(), previous);
                return Err("persistence_failed");
            }
        }
        let unreferenced = released
            .iter()
            .filter(|surface_id| {
                let encoded = hex::encode(surface_id);
                !records.values().any(|record| {
                    record.leader_surface_id == encoded
                        || record
                            .members
                            .iter()
                            .any(|member| member.surface_id == encoded)
                })
            })
            .cloned()
            .collect::<Vec<_>>();
        // Whatever replaces this project id next is a different manifest, and
        // `revision` will not say so: it restarts at 1 for an id with no
        // record. Counting the removal is what keeps the two apart, and it has
        // to happen under the map lock that removed it.
        self.bump_presentation_instance(project_id);
        drop(records);
        drop(_persist_guard);
        for surface_id in unreferenced {
            let lifecycle = self.surface_lifecycle_lock(&surface_id);
            let _lifecycle_guard = lifecycle.lock().map_err(|_| "surface_lifecycle_poisoned")?;
            if !self.presentation_references_surface(&surface_id) {
                // Unconditional on purpose, and covered by
                // `explicit_delete_terminates_a_project_surface_even_while_attached`:
                // the owner asked for this Project to be retired, so its panes
                // go with it whether or not a viewer is looking at one. The
                // prune path cannot claim that authority — see
                // `retire_surface_locked`.
                let _ = self.terminate_surface_locked(&surface_id);
            }
        }
        Ok(Some(released))
    }

    /// Whether any durable project manifest still names this surface.
    ///
    /// Read by the roster watcher below and by `reap_if_abandoned`: a
    /// published manifest is itself a live reference, so a surface it names
    /// is never abandoned merely because the viewer that published it left.
    pub(crate) fn presentation_references_surface(&self, surface_id: &[u8]) -> bool {
        let encoded = hex::encode(surface_id);
        self.project_presentations
            .lock()
            .unwrap()
            .values()
            .any(|record| {
                record.leader_surface_id == encoded
                    || record
                        .members
                        .iter()
                        .any(|member| member.surface_id == encoded)
            })
    }

    fn watch_presentation_surface(self: &Arc<Self>, surface: Arc<PtySurface>) -> bool {
        if !self
            .project_presentation_watchers
            .lock()
            .unwrap()
            .insert(surface.surface_id.clone())
        {
            return false;
        }
        let host = Arc::downgrade(self);
        tokio::spawn(async move {
            while !surface.dead.load(Ordering::Acquire) {
                tokio::select! {
                    _ = surface.dead_notify.notified() => {},
                    _ = tokio::time::sleep(Duration::from_millis(100)) => {},
                }
            }
            let Some(host) = host.upgrade() else { return };
            host.project_presentation_watchers
                .lock()
                .unwrap()
                .remove(&surface.surface_id);
            if host.presentation_references_surface(&surface.surface_id) {
                host.broadcast_workspace_roster();
            }
        });
        true
    }

    /// Replace one complete manifest. First writer owns the project; later
    /// updates must come from that same authenticated installation. Every
    /// named surface is checked against the live registry before persistence,
    /// so discovery can never advertise an unrelated or already-dead pane.
    #[cfg(test)]
    pub fn upsert_project_presentation(
        self: &Arc<Self>,
        owner_peer_ids: &[Vec<u8>],
        project: &peer_proto::v1::Team,
    ) -> Result<(u64, bool), &'static str> {
        self.upsert_project_presentation_with_released(owner_peer_ids, project)
            .map(|(revision, changed, _)| (revision, changed))
    }

    pub(crate) fn upsert_project_presentation_with_released(
        self: &Arc<Self>,
        owner_peer_ids: &[Vec<u8>],
        project: &peer_proto::v1::Team,
    ) -> Result<(u64, bool, Vec<Vec<u8>>), &'static str> {
        if owner_peer_ids.is_empty()
            || owner_peer_ids.iter().any(|id| id.len() != 16)
            || project.project_id.is_empty()
            || project.project_id.len() > 128
            || project.name.is_empty()
            || project.name.len() > 128
            || project.team_uuid.is_empty()
            || project.team_uuid.len() > 128
            || project.working_directory.len() > 4096
            || project.project_root.len() > 4096
            || project.leader_cli.len() > 128
            || project.leader_model.len() > 256
            || project.leader_surface_id.len() != 16
            || project.members.len() > 64
        {
            return Err("invalid_manifest");
        }
        let mut seen_instances = HashSet::new();
        let mut seen_surfaces = HashSet::from([project.leader_surface_id.clone()]);
        for member in &project.members {
            if member.name.is_empty()
                || member.agent_instance_id.is_empty()
                || member.name.len() > 128
                || member.agent_instance_id.len() > 128
                || member.cli.len() > 128
                || member.model.len() > 256
                || member.agent_type.len() > 128
                || member.color.len() > 64
                || member.working_directory.len() > 4096
                || member.surface_type.len() > 32
                || !seen_instances.insert(member.agent_instance_id.clone())
                || member.surface_id.len() != 16
                || !seen_surfaces.insert(member.surface_id.clone())
            {
                return Err("invalid_member");
            }
        }

        let _persist_guard = self.project_presentations_persistence.lock().unwrap();
        let mut ordered_surface_ids = seen_surfaces.iter().cloned().collect::<Vec<_>>();
        ordered_surface_ids.sort();
        let lifecycle_locks = ordered_surface_ids
            .iter()
            .map(|surface_id| self.surface_lifecycle_lock(surface_id))
            .collect::<Vec<_>>();
        let _lifecycle_guards = lifecycle_locks
            .iter()
            .map(|lock| lock.lock().map_err(|_| "surface_lifecycle_poisoned"))
            .collect::<Result<Vec<_>, _>>()?;
        let surfaces: HashMap<Vec<u8>, _> = self
            .pty
            .list()
            .into_iter()
            .map(|surface| (surface.surface_id.clone(), surface))
            .collect();
        let Some(leader) = surfaces.get(&project.leader_surface_id) else {
            return Err("leader_surface_missing");
        };
        if !leader.is_live() {
            return Err("leader_surface_missing");
        }
        let mut members = Vec::with_capacity(project.members.len());
        for member in &project.members {
            let Some(surface) = surfaces.get(&member.surface_id) else {
                return Err("member_surface_missing");
            };
            let info = surface.info();
            if !info.attachable || info.surface_type != member.surface_type {
                return Err("member_surface_mismatch");
            }
            members.push(super::persist::PersistedProjectMember {
                name: member.name.clone(),
                agent_instance_id: member.agent_instance_id.clone(),
                cli: member.cli.clone(),
                model: member.model.clone(),
                agent_type: member.agent_type.clone(),
                color: member.color.clone(),
                working_directory: member.working_directory.clone(),
                surface_id: hex::encode(&member.surface_id),
                surface_type: member.surface_type.clone(),
            });
        }
        let owner = hex::encode(&owner_peer_ids[0]);
        let mut records = self.project_presentations.lock().unwrap();
        let previous_surface_ids: Vec<Vec<u8>> = records
            .get(&project.project_id)
            .map(Self::presentation_surface_ids)
            .unwrap_or_default();
        if let Some(existing) = records.get(&project.project_id) {
            // Surface liveness is not an ownership-transfer protocol. A dead
            // leader may be replaced by its owner, but it must not turn a
            // durable project ID into a first-writer race for other peers.
            if !owner_peer_ids
                .iter()
                .any(|peer_id| existing.owner_peer_id == hex::encode(peer_id))
            {
                return Err("not_owner");
            }
        }
        let revision = records
            .get(&project.project_id)
            .map_or(1, |record| record.revision.saturating_add(1));
        let mut record = super::persist::PersistedProjectPresentation {
            // Preserve the original owner while an alias authorizes this
            // write. Rotation recovery must not silently rewrite ownership;
            // that keeps every retained alias usable across offline hosts.
            owner_peer_id: records
                .get(&project.project_id)
                .map_or(owner, |record| record.owner_peer_id.clone()),
            project_id: project.project_id.clone(),
            team_name: project.name.clone(),
            team_uuid: project.team_uuid.clone(),
            working_directory: project.working_directory.clone(),
            project_root: project.project_root.clone(),
            leader_cli: project.leader_cli.clone(),
            leader_model: project.leader_model.clone(),
            delegation_configured: project.delegation_configured.clone(),
            delegation_effective: project.delegation_effective.clone(),
            delegation_pending: project.delegation_pending.clone(),
            created_at_unix_secs: project.created_at_unix_secs,
            leader_surface_id: hex::encode(&project.leader_surface_id),
            members,
            revision,
        };
        if let Some(existing) = records.get(&project.project_id) {
            record.revision = existing.revision;
            if existing == &record {
                let existing_revision = existing.revision;
                let watched = std::iter::once(project.leader_surface_id.as_slice())
                    .chain(
                        project
                            .members
                            .iter()
                            .map(|member| member.surface_id.as_slice()),
                    )
                    .filter_map(|surface_id| surfaces.get(surface_id).cloned())
                    .collect::<Vec<_>>();
                drop(records);
                let mut watchers_changed = false;
                for surface in watched {
                    watchers_changed |= self.watch_presentation_surface(surface);
                }
                drop(_lifecycle_guards);
                drop(_persist_guard);
                // Here too: a record published before claims were recorded
                // comes back unchanged each time its owner refreshes the
                // host, and no other write would ever reach it.
                self.claim_project_workspace(
                    &project.project_id,
                    &project.leader_surface_id,
                    &seen_surfaces,
                );
                return Ok((existing_revision, watchers_changed, Vec::new()));
            }
            record.revision = revision;
        }
        let previous = records.insert(project.project_id.clone(), record);
        if let Some(path) = self.project_presentations_path.lock().unwrap().clone() {
            let snapshot: Vec<_> = records.values().cloned().collect();
            if super::persist::save_project_presentations(&path, &snapshot).is_err() {
                if let Some(previous) = previous {
                    records.insert(project.project_id.clone(), previous);
                } else {
                    records.remove(&project.project_id);
                }
                return Err("persistence_failed");
            }
        }
        let watched = std::iter::once(project.leader_surface_id.as_slice())
            .chain(
                project
                    .members
                    .iter()
                    .map(|member| member.surface_id.as_slice()),
            )
            .filter_map(|surface_id| surfaces.get(surface_id).cloned())
            .collect::<Vec<_>>();
        // Under the map lock, with the write, for the same reason the removal
        // paths count under theirs.
        self.bump_presentation_instance(&project.project_id);
        drop(records);
        for surface in watched {
            self.watch_presentation_surface(surface);
        }
        let released = previous_surface_ids
            .into_iter()
            .filter(|surface_id| !seen_surfaces.contains(surface_id))
            .collect();
        drop(_lifecycle_guards);
        drop(_persist_guard);
        self.claim_project_workspace(
            &project.project_id,
            &project.leader_surface_id,
            &seen_surfaces,
        );
        Ok((revision, true, released))
    }

    /// Wire the daemon's system monitor so connections can push `HostStats`.
    ///
    /// Injected after construction for the same reason as the persistence
    /// path: the constructors stay free of daemon-wide dependencies, so
    /// every test and embedder keeps building a host without one. A host
    /// left unwired never pushes stats, which is indistinguishable from a
    /// daemon predating the feature — exactly the fallback the capability
    /// gate already gives an older client.
    pub fn set_monitor(&self, monitor: watch::Receiver<Option<SystemSnapshot>>) {
        *self.monitor.lock().unwrap() = Some(monitor);
    }

    pub fn set_teams(&self, teams: Arc<tokio::sync::Mutex<crate::headless::HeadlessManager>>) {
        *self.teams.lock().unwrap() = Some(teams);
    }

    /// The team manager, if one was wired in. Cloned out of the lock so the
    /// caller can await on the manager's own mutex without holding this one.
    pub fn team_manager(
        &self,
    ) -> Option<Arc<tokio::sync::Mutex<crate::headless::HeadlessManager>>> {
        self.teams.lock().unwrap().clone()
    }

    pub fn set_agents(&self, agents: Arc<crate::agent::AgentSessionManager>) {
        *self.agents.lock().unwrap() = Some(agents);
    }

    /// The task board, if one was wired in.
    pub fn agent_store(&self) -> Option<Arc<crate::agent::AgentSessionManager>> {
        self.agents.lock().unwrap().clone()
    }

    /// A receiver for the live system stats, if a monitor was wired in.
    ///
    /// Each caller gets its own receiver so one connection's polling does
    /// not consume another's — `watch` marks per-receiver seen state.
    pub fn monitor_receiver(&self) -> Option<watch::Receiver<Option<SystemSnapshot>>> {
        self.monitor.lock().unwrap().clone()
    }

    /// Deterministically ensure a runner and expose it in the default
    /// workspace. The manager owns process/persistence; the host owns only
    /// workspace placement and client visibility.
    pub fn ensure_surface(
        self: &Arc<Self>,
        key: &str,
        spec: &SurfaceSpec,
    ) -> Result<EnsureOutcome, EnsureError> {
        self.ensure_surface_with_env(key, spec, &[])
    }

    /// [`Self::ensure_surface`], spawning the child with `env` added.
    pub fn ensure_surface_with_env(
        self: &Arc<Self>,
        key: &str,
        spec: &SurfaceSpec,
        env: &[(String, String)],
    ) -> Result<EnsureOutcome, EnsureError> {
        let admission_guard = self.surface_admission.lock().unwrap();
        if admission_guard.closed {
            return Err(EnsureError::Closing);
        }
        let surface_id = surface_id_from_name(key);
        let lifecycle = self.surface_lifecycle_lock(&surface_id);
        let _lifecycle_guard = lifecycle
            .lock()
            .map_err(|_| EnsureError::Internal("host surface lifecycle lock poisoned"))?;
        let outcome = self.pty.ensure_with_env(key, spec, env)?;
        // An agent surface is ensured, attachable, and listed in
        // SurfaceList — but NEVER placed in a workspace tree. See
        // `with_workspaces` for why non-exposure is the contract. Skipping
        // the reverse index too keeps its invariant ("workspace whose tree
        // holds this surface"): `terminate_surface` then simply finds no
        // layout entry, which is the truth.
        if spec.kind != SurfaceKind::Pty {
            return Ok(outcome);
        }
        let workspace_id = self.default_id();
        let changed = {
            let mut workspaces = self.workspaces.lock().unwrap();
            workspaces
                .get_mut(&workspace_id)
                .is_some_and(|entry| entry.store.register_surface(outcome.surface_id.clone()))
        };
        self.surface_workspace
            .lock()
            .unwrap()
            .insert(outcome.surface_id.clone(), workspace_id.clone());
        if changed {
            self.schedule_layout_push(workspace_id);
        }
        Ok(outcome)
    }

    /// Remove an ensured runner from runtime, logical persistence, and the
    /// workspace roster. Repeating termination is a harmless no-op.
    pub fn terminate_surface(self: &Arc<Self>, surface_id: &[u8]) -> Result<bool, EnsureError> {
        let lifecycle = self.surface_lifecycle_lock(surface_id);
        let _lifecycle_guard = lifecycle
            .lock()
            .map_err(|_| EnsureError::Internal("host surface lifecycle lock poisoned"))?;
        self.terminate_surface_locked(surface_id)
    }

    /// Drop a surface a prune orphaned, unless it came back to life while
    /// that was being decided.
    ///
    /// The authority is what separates this from the owner-side delete. There,
    /// the owner asked for the Project to be retired and its panes go with it,
    /// attached or not. A prune asks nobody: it reclaims a name from an
    /// installation that is gone, on the strength of having found nothing
    /// live. Acting on that finding after it stopped being true would take a
    /// pane on no authority at all.
    ///
    /// The lifecycle lock held by the callers does not make that safe on its
    /// own: a peer attach reaches `PtyManager::get_or_respawn` directly and
    /// takes only that manager's reservation, which is a different mutex. The
    /// liveness re-check therefore lives inside `terminate_if_dead`, under
    /// the lock a respawn also needs. `Ok(false)` means nothing changed.
    fn retire_surface_locked(self: &Arc<Self>, surface_id: &[u8]) -> Result<bool, EnsureError> {
        let workspace_id = self.workspace_id_for_surface(surface_id);
        if !self.pty.terminate_if_dead(surface_id)? {
            return Ok(false);
        }
        let layout_removed = workspace_id.as_ref().is_some_and(|workspace_id| {
            self.with_store(workspace_id, |store| {
                store.remove_surface_allow_empty(surface_id)
            })
            .unwrap_or(false)
        });
        self.surface_workspace.lock().unwrap().remove(surface_id);
        if layout_removed {
            self.schedule_layout_push(workspace_id.expect("checked above"));
        }
        Ok(true)
    }

    fn terminate_surface_locked(self: &Arc<Self>, surface_id: &[u8]) -> Result<bool, EnsureError> {
        let workspace_id = self.workspace_id_for_surface(surface_id);
        // Durable PTY/logical-state deletion commits first. On failure the
        // manager restores the live process, so layout/index remain untouched.
        // TerminateSurface is the explicit destructive verb, not the
        // interactive ClosePane verb. It therefore applies to ordinary PTY
        // surfaces as well as ensured runners and may leave a named workspace
        // empty (the layout helper below deliberately allows that).
        let runtime_removed = self.pty.terminate(surface_id)?;
        let layout_removed = workspace_id.as_ref().is_some_and(|workspace_id| {
            self.with_store(workspace_id, |store| {
                store.remove_surface_allow_empty(surface_id)
            })
            .unwrap_or(false)
        });
        self.surface_workspace.lock().unwrap().remove(surface_id);
        if layout_removed {
            self.schedule_layout_push(workspace_id.expect("checked above"));
        }
        Ok(runtime_removed || layout_removed)
    }

    /// Best-effort save of the full workspace collection to
    /// `persist_path`, if one was set. Matches `persist::boot`'s policy
    /// of logging on failure rather than propagating it — an RPC that
    /// already mutated in-memory state must not roll back just because
    /// the disk write failed; the next successful mutation retries the
    /// same save.
    fn persist_workspaces(&self) {
        let path = self.persist_path.lock().unwrap().clone();
        let Some(path) = path else { return };
        let entries: Vec<PersistedWorkspace> = self
            .workspaces
            .lock()
            .unwrap()
            .values()
            .map(|e| PersistedWorkspace {
                id: e.id.clone(),
                name: e.name.clone(),
                is_default: e.is_default,
                project_ids: e.project_ids.iter().cloned().collect(),
            })
            .collect();
        if let Err(e) = super::persist::save(&path, &entries) {
            tracing::warn!("peer-workspaces.json save failed ({}): {e}", path.display());
        }
    }

    /// Current default workspace id. Reads through the `Mutex` so callers
    /// never touch the field's lock discipline directly — see the field's
    /// doc comment for why it became a `Mutex` in M3.
    pub fn default_id(&self) -> Vec<u8> {
        self.workspace_id.lock().unwrap().clone()
    }

    /// Display title for the default workspace: its persisted (or
    /// renamed, or `TERMMESH_PEER_WORKSPACE_TITLE`-overridden) `name`.
    /// Falls back to `DAEMON_WORKSPACE` only in the should-never-happen
    /// case where the default entry is missing from the collection.
    #[cfg(test)]
    pub fn default_workspace_title(&self) -> String {
        self.workspaces
            .lock()
            .unwrap()
            .get(&self.default_id())
            .map(|entry| entry.name.clone())
            .unwrap_or_else(|| DAEMON_WORKSPACE.to_string())
    }

    /// Delete a workspace, default or not: every surface currently in its
    /// tree is torn down exactly like `close_pane` tears down a single
    /// pane (dropped from `pty` — ephemeral specs are lost so a closed
    /// id can't respawn, declared specs keep theirs — and out of the
    /// reverse index), the now-empty collection entry is removed, and the
    /// remaining collection is persisted. Refuses (no removal, no side
    /// effects at all) only when `workspace_id` is empty, unknown, or
    /// names the LAST workspace left — un-namespaced control always needs
    /// a home to resolve to (`RemoveWorkspaceError::LastWorkspace`).
    ///
    /// If the removed entry WAS the default, the survivor with the
    /// lexicographically lowest id is deterministically promoted in its
    /// place (`is_default = true`, `default_id()` updated) — deterministic
    /// because `workspaces` is a `HashMap` with no stable iteration order.
    /// The promoted entry keeps its own tree untouched: the old default's
    /// surfaces (including any static `TERMMESH_PEER_SURFACES` shells) are
    /// simply gone, not re-parented — a restart brings declared surfaces
    /// back via env, matching how a self-exited ephemeral pane is handled
    /// elsewhere in this file.
    ///
    /// Every connected client is told about the deletion via a
    /// `WorkspaceRemoved` broadcast regardless of whether a promotion also
    /// happened; the wire has no separate "default changed" push (see
    /// `WorkspaceLayoutChanged`'s fields), so a client that cares about
    /// `is_default` re-derives it from its next `ListWorkspaces` roster.
    pub fn remove_workspace(&self, workspace_id: &[u8]) -> Result<(), RemoveWorkspaceError> {
        let _persistence_guard = self.workspace_persistence.lock().unwrap();
        if workspace_id.is_empty() {
            return Err(RemoveWorkspaceError::NotFound);
        }
        let (removed_surfaces, promoted) = {
            let mut workspaces = self.workspaces.lock().unwrap();
            if !workspaces.contains_key(workspace_id) {
                return Err(RemoveWorkspaceError::NotFound);
            }
            if workspaces.len() == 1 {
                return Err(RemoveWorkspaceError::LastWorkspace);
            }
            let entry = workspaces
                .remove(workspace_id)
                .expect("checked present above");
            let removed_surfaces = entry.store.surface_ids();
            let promoted = if entry.is_default {
                // Deterministic pick among survivors: lowest workspace id.
                let new_default_id = workspaces
                    .keys()
                    .min()
                    .cloned()
                    .expect("collection has >1 entry before removal, so a survivor remains");
                if let Some(new_default) = workspaces.get_mut(&new_default_id) {
                    new_default.is_default = true;
                }
                *self.workspace_id.lock().unwrap() = new_default_id.clone();
                Some(new_default_id)
            } else {
                None
            };
            (removed_surfaces, promoted)
        };
        {
            let mut index = self.surface_workspace.lock().unwrap();
            for sid in &removed_surfaces {
                self.pty.remove(sid);
                index.remove(sid);
            }
        }
        self.persist_workspaces();
        // Audit line: a workspace delete kills real host processes, so
        // make the surface count (and any default promotion) visible in
        // the journal for monitoring
        // (journalctl --user -u term-meshd | grep 'peer workspace').
        match &promoted {
            Some(new_default_id) => tracing::info!(
                "peer workspace removed: id={} surfaces_killed={} promoted_default={}",
                hex_prefix(workspace_id),
                removed_surfaces.len(),
                hex_prefix(new_default_id)
            ),
            None => tracing::info!(
                "peer workspace removed: id={} surfaces_killed={}",
                hex_prefix(workspace_id),
                removed_surfaces.len()
            ),
        }
        self.clients
            .broadcast(&Payload::WorkspaceUpdate(WorkspaceUpdate {
                kind: Some(workspace_update::Kind::WorkspaceRemoved(WorkspaceRemoved {
                    workspace_id: workspace_id.to_vec(),
                })),
            }));
        self.broadcast_workspace_roster();
        Ok(())
    }

    /// Create a new, initially pane-less workspace with a random 16-byte
    /// id and persist it immediately. `title` is used verbatim (an empty
    /// title is accepted as-is, matching `RenameWorkspaceRequest`'s
    /// contract of never second-guessing the caller). Schedules a
    /// (debounced, empty-layout) `WorkspaceLayoutChanged` push under the
    /// new id so already-connected bystanders learn a new workspace_id
    /// exists — the "roster 반영 push" this RPC's contract calls for.
    #[cfg(test)]
    pub fn create_workspace(self: &Arc<Self>, title: String) -> Vec<u8> {
        self.create_workspace_with_lifetime(title, false)
    }

    pub fn create_workspace_with_lifetime(
        self: &Arc<Self>,
        title: String,
        durable: bool,
    ) -> Vec<u8> {
        let _persistence_guard = self.workspace_persistence.lock().unwrap();
        let id = super::connection::random_peer_bytes(16);
        {
            let mut workspaces = self.workspaces.lock().unwrap();
            workspaces.insert(
                id.clone(),
                WorkspaceEntry {
                    id: id.clone(),
                    name: title,
                    is_default: false,
                    allows_empty: false,
                    project_ids: BTreeSet::new(),
                    store: LayoutStore {
                        root: None,
                        next_split_id: 1,
                    },
                },
            );
        }
        self.persist_workspaces();
        // Seed the first pane so a freshly created workspace is usable
        // immediately — an empty tree is un-attachable, which raced the
        // client's open ("no panes"). Best-effort: on spawn failure the
        // workspace stays empty and the client's open-time seed retries.
        // Gated by the same MAX_PEER_SURFACES cap as split/new_tab: without
        // this check, CreateWorkspaceRequest was an uncapped PTY spawn —
        // looping it bypassed the cap entirely. At-cap, the workspace is
        // still created (empty); `new_tab`'s open-time seed fallback also
        // checks the cap, so it won't silently backfill one either.
        if self.pty.list().len() >= Self::MAX_PEER_SURFACES {
            tracing::info!(
                "peer workspace created empty: id={} reason=max_peer_surfaces cap={}",
                hex_prefix(&id),
                Self::MAX_PEER_SURFACES
            );
        } else if let Some(sid) = self.spawn_ephemeral(&[], &id, durable) {
            self.with_store(&id, |store| store.seed_first_pane(sid));
        }
        tracing::info!(
            "peer workspace created: id={} total={}",
            hex_prefix(&id),
            self.workspaces.lock().unwrap().len()
        );
        self.schedule_layout_push(id.clone());
        id
    }

    /// Record that `project_id` lives in the workspace its leader pane is in,
    /// when that workspace holds nothing but the manifest's own panes.
    ///
    /// The app gives a Project a workspace of its own and uses the pane it
    /// was seeded with as the leader, so at publication that workspace holds
    /// only what the manifest names. A leader placed anywhere else shares
    /// its workspace with panes the manifest does not name, and that
    /// workspace stays unclaimed: the default one, or one a person arranged.
    ///
    /// Called with no surface lifecycle lock held. Creating a workspace holds
    /// `workspace_persistence` while it takes surface admission, and an
    /// ensure holds admission while it takes a lifecycle lock, so taking
    /// `workspace_persistence` under a lifecycle lock closes that ring. A
    /// claim that lands after the publish is safe: until it does the
    /// workspace is not a candidate for anything.
    fn claim_project_workspace(
        &self,
        project_id: &str,
        leader_surface_id: &[u8],
        manifest_surfaces: &HashSet<Vec<u8>>,
    ) {
        let _persistence_guard = self.workspace_persistence.lock().unwrap();
        let Some(workspace_id) = self.workspace_id_for_surface(leader_surface_id) else {
            return;
        };
        let claimed = self
            .workspaces
            .lock()
            .unwrap()
            .get_mut(&workspace_id)
            .is_some_and(|entry| {
                !entry.is_default
                    && entry
                        .store
                        .surface_ids()
                        .iter()
                        .all(|surface_id| manifest_surfaces.contains(surface_id))
                    && entry.project_ids.insert(project_id.to_string())
            });
        if claimed {
            self.persist_workspaces();
        }
    }

    /// The project ids that still have a manifest, and every surface those
    /// manifests name.
    fn presentation_claims<'a>(
        records: impl Iterator<Item = &'a super::persist::PersistedProjectPresentation>,
    ) -> (HashSet<String>, HashSet<Vec<u8>>) {
        let mut live_projects = HashSet::new();
        let mut referenced = HashSet::new();
        for record in records {
            live_projects.insert(record.project_id.clone());
            referenced.extend(Self::presentation_surface_ids(record));
        }
        (live_projects, referenced)
    }

    /// Whether no viewer has looked at this pane or typed into it and no job
    /// runs in it: the state of the shell a workspace is seeded with until
    /// someone opens that workspace.
    ///
    /// The viewer and input times cross a handoff with the surface, so an
    /// image that took over from another reads the same answer. One case does
    /// not cross it: a viewer attached at the moment of the handoff that had
    /// never typed leaves no time behind, and its pane reads as unused until
    /// it attaches again.
    ///
    /// Text and keys the mobile page sends count as input here: see
    /// `PtySurface::note_sent_input`.
    fn is_unused_shell(&self, surface: &PtySurface) -> bool {
        self.pty.attacher_count(&surface.surface_id) == 0
            && self.pty.detached_at_ms(&surface.surface_id).is_none()
            && surface.last_input_unix_ms().is_none()
            // Unknown is not idle: a pane whose foreground cannot be read is
            // kept.
            && (!surface.is_live() || surface.foreground_workload_active() == Some(false))
    }

    /// Workspaces that outlived every Project that claimed them and hold
    /// nothing anyone used, each with the count of shells its removal ends.
    ///
    /// `leaving` names surfaces a removal in progress is about to take, so a
    /// dry run reads the layout as it will be. `only` narrows the answer to
    /// workspaces one of those projects claimed.
    fn orphaned_project_workspaces(
        &self,
        live_projects: &HashSet<String>,
        referenced: &HashSet<Vec<u8>>,
        leaving: &HashSet<Vec<u8>>,
        only: Option<&HashSet<String>>,
    ) -> Vec<(Vec<u8>, WorkspaceResetEntry)> {
        let candidates: Vec<(Vec<u8>, String, Vec<SurfaceId>)> = self
            .workspaces
            .lock()
            .unwrap()
            .values()
            .filter(|entry| {
                !entry.is_default
                    && !entry.project_ids.is_empty()
                    && entry
                        .project_ids
                        .iter()
                        .all(|project_id| !live_projects.contains(project_id))
                    && only.is_none_or(|only| {
                        entry
                            .project_ids
                            .iter()
                            .any(|project_id| only.contains(project_id))
                    })
            })
            .map(|entry| {
                (
                    entry.id.clone(),
                    entry.name.clone(),
                    entry.store.surface_ids(),
                )
            })
            .collect();
        if candidates.is_empty() {
            return Vec::new();
        }
        let surfaces: HashMap<Vec<u8>, Arc<PtySurface>> = self
            .pty
            .list()
            .into_iter()
            .map(|surface| (surface.surface_id.clone(), surface))
            .collect();
        let mut orphaned: Vec<(Vec<u8>, WorkspaceResetEntry)> = candidates
            .into_iter()
            .filter_map(|(id, name, panes)| {
                let mut ended = 0;
                for pane in panes.iter().filter(|pane| !leaving.contains(*pane)) {
                    if referenced.contains(pane) {
                        return None;
                    }
                    if let Some(surface) = surfaces.get(pane) {
                        if !self.is_unused_shell(surface) {
                            return None;
                        }
                        ended += 1;
                    }
                }
                let entry = WorkspaceResetEntry {
                    workspace_id: hex::encode(&id),
                    name,
                    surfaces: ended,
                };
                Some((id, entry))
            })
            .collect();
        orphaned.sort_by(|a, b| (&a.1.name, &a.0).cmp(&(&b.1.name, &b.0)));
        orphaned
    }

    /// Remove every workspace that outlived the Projects that claimed it.
    ///
    /// A manifest names surfaces and no workspace, so removing one leaves its
    /// workspace behind unless the viewer that made it comes back with the
    /// id. One that adopted the Project, or lost its state, never does. The
    /// name then stayed in `peer-workspaces.json`, and every start seeded a
    /// shell into it: one host carried 25 of them, from Projects that had
    /// been gone for weeks.
    ///
    /// A start reaches this through `start_with_persisted_state`, which
    /// keeps it between loading the manifests and seeding.
    ///
    /// Only a claimed workspace is ever a candidate, which leaves the
    /// default one and every one a person made alone. A candidate still
    /// stays if any pane in it was looked at, typed into or is running
    /// something, or is named by a manifest that remains.
    pub fn reclaim_orphaned_project_workspaces(&self) -> Vec<WorkspaceResetEntry> {
        self.reclaim_project_workspaces(None)
    }

    fn reclaim_project_workspaces(
        &self,
        only: Option<&HashSet<String>>,
    ) -> Vec<WorkspaceResetEntry> {
        // Held from the decision to the removal: a publish takes it first,
        // so no manifest can claim a workspace that is on its way out. An
        // attach is not excluded, for the reason `prune_project_presentations`
        // gives for liveness: a viewer that attaches in between loses a shell
        // nothing had ever been typed into.
        let _persist_guard = self.project_presentations_persistence.lock().unwrap();
        let (live_projects, referenced) = {
            let records = self.project_presentations.lock().unwrap();
            Self::presentation_claims(records.values())
        };
        let mut removed = Vec::new();
        for (workspace_id, entry) in
            self.orphaned_project_workspaces(&live_projects, &referenced, &HashSet::new(), only)
        {
            if self.remove_workspace(&workspace_id).is_ok() {
                tracing::info!(
                    "peer workspace reclaimed: id={} surfaces_killed={} reason=project_gone",
                    hex_prefix(&workspace_id),
                    entry.surfaces
                );
                removed.push(entry);
            }
        }
        removed
    }

    /// The rest of a start, once the workspaces are known and any layout a
    /// previous image handed over is adopted: load what was persisted beside
    /// `path`, remove the workspaces whose Projects are gone, and seed what
    /// is left empty.
    ///
    /// One call because the order is the contract. The manifests have to be
    /// loaded before anything is reclaimed, or every claimed workspace reads
    /// as orphaned. Reclaiming has to come before seeding, or the seed brings
    /// back the very shell this exists to stop.
    pub fn start_with_persisted_state(self: &Arc<Self>, path: PathBuf) {
        self.set_persist_path(path);
        self.reclaim_orphaned_project_workspaces();
        self.seed_empty_workspaces();
    }

    /// Restored identities contain no layout. Keep legacy behavior at boot;
    /// only a negotiated durable close may intentionally leave one empty.
    ///
    /// The seed is the shell the user goes on to work in, so it lives for the
    /// session. As a temporary shell it was reclaimed once a split gave it a
    /// sibling and every viewer stayed away past the abandoned-surface grace:
    /// the user lost the first shell and kept the one split from it.
    pub fn seed_empty_workspaces(self: &Arc<Self>) {
        let empty_ids: Vec<Vec<u8>> = self
            .workspaces
            .lock()
            .unwrap()
            .values()
            .filter(|entry| entry.store.is_empty() && !entry.allows_empty)
            .map(|entry| entry.id.clone())
            .collect();
        for id in empty_ids {
            if let Some(surface_id) = self.spawn_ephemeral(&[], &id, true) {
                self.with_store(&id, |store| store.seed_first_pane(surface_id));
            }
        }
    }

    /// Rename an existing workspace's display name in place; its id
    /// never changes. Returns `false` (no-op, nothing persisted) for an
    /// empty or unknown `workspace_id` — connection.rs logs the warning,
    /// this method itself stays silent so it composes cleanly with any
    /// future non-RPC caller.
    pub fn rename_workspace(&self, workspace_id: &[u8], title: String) -> bool {
        let _persistence_guard = self.workspace_persistence.lock().unwrap();
        if workspace_id.is_empty() {
            return false;
        }
        let renamed = {
            let mut workspaces = self.workspaces.lock().unwrap();
            match workspaces.get_mut(workspace_id) {
                Some(entry) => {
                    entry.name = title;
                    true
                }
                None => false,
            }
        };
        if renamed {
            self.persist_workspaces();
            self.broadcast_workspace_roster();
        }
        renamed
    }

    /// Every workspace this host currently serves, as roster entries
    /// ready for `WorkspaceList` — the N-workspace successor to the
    /// single hardcoded entry `ListWorkspaces` used to build before M2.
    /// Sorted by title for a stable, deterministic wire order (`HashMap`
    /// iteration itself is not).
    pub fn list_workspaces(&self) -> Vec<WorkspaceRosterEntry> {
        let _timing = time_section("roster_build", WORKER_LIMIT);
        self.reseed_empty_default();
        let captured: Vec<_> = {
            let workspaces = self.workspaces.lock().unwrap();
            let held = time_section("workspaces_lock_hold", LOCK_LIMIT);
            let default_id = self.default_id();
            let captured = workspaces
                .values()
                .map(|entry| {
                    (
                        entry.id.clone(),
                        entry.name.clone(),
                        entry.id == default_id,
                        entry.store.capture(&self.pty),
                    )
                })
                .collect();
            // Released first, so the timer never logs under the lock.
            drop(workspaces);
            drop(held);
            captured
        };
        let mut out: Vec<WorkspaceRosterEntry> = captured
            .into_iter()
            .map(|(id, title, is_default, layout)| WorkspaceRosterEntry {
                id,
                title,
                layout: layout.into_proto(),
                is_default,
            })
            .collect();
        out.sort_by(|a, b| a.title.cmp(&b.title));
        out
    }

    /// Whether `surface_id` is the last leaf of its workspace whose surface the
    /// manager still holds. `remove_surface` refuses to empty a tree, so once
    /// the last live surface is gone the tree keeps naming it.
    ///
    /// Leaves are counted by their surfaces, not by the tree: a reaped sibling
    /// stays in the tree until the ephemeral watcher sees its process exit,
    /// and counting it would let a second reap take the last live shell.
    pub(crate) fn surface_is_last_pane(&self, surface_id: &[u8]) -> bool {
        self.workspace_id_for_surface(surface_id)
            .and_then(|workspace_id| {
                self.with_store(&workspace_id, |store| {
                    let leaves = store.surface_ids();
                    leaves.iter().any(|leaf| leaf == surface_id)
                        && leaves.iter().filter(|leaf| self.pty.contains(leaf)).count() <= 1
                })
            })
            .unwrap_or(false)
    }

    /// Workspace id currently hosting `surface_id`, if any.
    fn workspace_id_for_surface(&self, surface_id: &[u8]) -> Option<Vec<u8>> {
        self.surface_workspace
            .lock()
            .unwrap()
            .get(surface_id)
            .cloned()
    }

    /// Run `f` against the named workspace's store, if that workspace
    /// still exists. `None` means the workspace vanished between lookup
    /// and this call (never happens today — workspaces are never removed
    /// — but callers treat it the same as "target not found").
    fn with_store<T>(
        &self,
        workspace_id: &[u8],
        f: impl FnOnce(&mut LayoutStore) -> T,
    ) -> Option<T> {
        let mut workspaces = self.workspaces.lock().unwrap();
        workspaces
            .get_mut(workspace_id)
            .map(|entry| f(&mut entry.store))
    }

    /// Apply one WorkspaceControl command. Fire-and-forget end to end:
    /// nothing is ever sent back to the requester specifically — a
    /// mutation that changed the tree schedules a push to everyone, and
    /// anything invalid (unknown ids, bad orientation, last-pane close,
    /// F1–F8 adversarial shapes) drops silently, exactly like the Swift
    /// host's `perform*` guards.
    #[cfg(test)]
    pub fn apply_control(self: &Arc<Self>, ctl: WorkspaceControl) {
        self.apply_control_with_lifetime(ctl, false);
    }

    pub fn apply_control_with_lifetime(self: &Arc<Self>, ctl: WorkspaceControl, durable: bool) {
        use workspace_control::Kind;
        // `Some(ws_id)` means the tree of workspace `ws_id` changed and
        // must be pushed; `None` covers both "nothing changed" and
        // "invalid/unresolvable request" — both are silent no-ops.
        let changed_workspace = match ctl.kind {
            // F8: a kind this build predates. Ignore, don't disconnect.
            None => None,
            // R10: the daemon has no keyboard focus to move, and the Swift
            // host deliberately no-ops this too.
            Some(Kind::FocusPane(_)) => None,
            Some(Kind::MovePane(req)) => {
                Orientation::parse(&req.orientation).and_then(|orientation| {
                    let ws = self.workspace_id_for_surface(&req.surface_id)?;
                    self.with_store(&ws, |store| {
                        store.move_pane(
                            &req.surface_id,
                            &req.target_surface_id,
                            orientation,
                            req.insert_first,
                        )
                    })?
                    .then_some(ws)
                })
            }
            Some(Kind::SplitPane(req)) => self.split_pane(&req.pane_id, &req.orientation, durable),
            Some(Kind::ClosePane(req)) => self.close_pane(&req.pane_id, durable),
            Some(Kind::SetDivider(req)) => {
                self.set_divider(&req.workspace_id, &req.split_id, req.ratio)
            }
            Some(Kind::NewTab(req)) => self.new_tab(&req.pane_id, &req.workspace_id, durable),
            Some(Kind::ActivateTab(req)) => self.activate_tab(&req.pane_id, &req.surface_id),
        };
        if let Some(ws_id) = changed_workspace {
            self.schedule_layout_push(ws_id);
        }
    }

    /// Ceiling on total registered `PtyManager` surfaces (declared +
    /// ephemeral) a `SplitPane`/`NewTab` may push past. `HandshakeState::Ready`
    /// requires only the ssh-passthrough handshake — the entire trust model
    /// documented for a daemon host — so without this, any peer that can
    /// open the socket could loop split requests to exhaust the daemon
    /// uid's PIDs/fds/PTYs. Counting `self.pty.list()` rather than the
    /// layout tree matters: it is only a faithful, un-inflatable count
    /// because closing an ephemeral surface now also drops its spec (see
    /// `PtyManager::remove`) — before that fix, a closed-then-directly-
    /// reattached surface would respawn outside the tree and bypass a
    /// tree-based cap entirely.
    const MAX_PEER_SURFACES: usize = 64;

    /// Returns the workspace id whose tree changed, or `None` for any
    /// invalid/unresolvable/no-op request (F4 garbage orientation, unknown
    /// pane, or the source pane's workspace vanishing between probe and
    /// insert).
    fn split_pane(
        self: &Arc<Self>,
        pane_id: &[u8],
        orientation: &str,
        durable: bool,
    ) -> Option<Vec<u8>> {
        let orientation = Orientation::parse(orientation)?; // F4
        if self.pty.list().len() >= Self::MAX_PEER_SURFACES {
            return None;
        }
        // Cheap existence probe before paying for a fork. The tree can
        // still change before the insert below — that race is resolved by
        // rolling the spawn back.
        let ws_id = self.workspace_id_for_surface(pane_id)?;
        if !self
            .with_store(&ws_id, |store| {
                store.surface_ids().iter().any(|s| s == pane_id)
            })
            .unwrap_or(false)
        {
            return None;
        }
        self.with_open_surface_admission(|| {
            // A dead source pane revives first, same as attach would do — the
            // user is clearly working in it. No-op when it is alive.
            self.pty.get_or_respawn(pane_id);
            let new_id = self.spawn_ephemeral_unlocked(pane_id, &ws_id, durable)?;
            match self.with_store(&ws_id, |store| {
                store.split_pane(pane_id, orientation, new_id.clone())
            }) {
                Some(Ok(true)) => Some(ws_id),
                Some(Ok(false)) => None,
                _ => {
                    self.pty.remove(&new_id);
                    self.surface_workspace.lock().unwrap().remove(&new_id);
                    None
                }
            }
        })
        .flatten()
    }

    /// `pane_id` resolving to an existing pane always wins (matches every
    /// other `WorkspaceControl` kind); `workspace_id` is only consulted as
    /// the "first pane of an empty workspace" fallback the proto
    /// documents for right after `CreateWorkspaceRequest`, when there is
    /// no pane_id to reference yet. Returns the workspace id whose tree
    /// changed, or `None` for a no-op/invalid request.
    fn new_tab(
        self: &Arc<Self>,
        pane_id: &[u8],
        workspace_id: &[u8],
        durable: bool,
    ) -> Option<Vec<u8>> {
        if self.pty.list().len() >= Self::MAX_PEER_SURFACES {
            return None;
        }
        if let Some(ws_id) = self.workspace_id_for_surface(pane_id) {
            if self
                .with_store(&ws_id, |store| {
                    store.surface_ids().iter().any(|s| s == pane_id)
                })
                .unwrap_or(false)
            {
                return self
                    .with_open_surface_admission(|| {
                        self.pty.get_or_respawn(pane_id);
                        let new_id = self.spawn_ephemeral_unlocked(pane_id, &ws_id, durable)?;
                        match self
                            .with_store(&ws_id, |store| store.add_tab(pane_id, new_id.clone()))
                        {
                            Some(Ok(true)) => Some(ws_id),
                            _ => {
                                self.pty.remove(&new_id);
                                self.surface_workspace.lock().unwrap().remove(&new_id);
                                None
                            }
                        }
                    })
                    .flatten();
            }
        }

        if workspace_id.is_empty() {
            return None;
        }
        let is_empty_target = self
            .workspaces
            .lock()
            .unwrap()
            .get(workspace_id)
            .map(|entry| entry.store.is_empty())
            .unwrap_or(false);
        if !is_empty_target {
            return None;
        }
        let new_id = self.spawn_ephemeral(&[], workspace_id, durable)?;
        match self.with_store(workspace_id, |store| store.seed_first_pane(new_id.clone())) {
            Some(true) => {
                if let Some(entry) = self.workspaces.lock().unwrap().get_mut(workspace_id) {
                    entry.allows_empty = false;
                }
                Some(workspace_id.to_vec())
            }
            _ => {
                self.pty.remove(&new_id);
                self.surface_workspace.lock().unwrap().remove(&new_id);
                None
            }
        }
    }

    fn close_pane(self: &Arc<Self>, pane_id: &[u8], durable: bool) -> Option<Vec<u8>> {
        let ws_id = self.workspace_id_for_surface(pane_id)?;
        let removed = {
            let mut workspaces = self.workspaces.lock().unwrap();
            let entry = workspaces.get_mut(&ws_id)?;
            let result = if durable {
                entry.store.close_pane_allow_empty(pane_id)
            } else {
                entry.store.close_pane(pane_id)
            };
            let removed = result.ok()?;
            if durable {
                entry.allows_empty = entry.store.is_empty();
            }
            removed
        };
        // PTYs die outside the layout lock. `PtyManager::remove` decides
        // spec fate: declared surfaces keep theirs (a restart brings them
        // back via TERMMESH_PEER_SURFACES anyway), ephemeral ones lose
        // theirs so a closed split/new-tab pane cannot respawn via a raw
        // AttachSurface for the same id.
        let mut index = self.surface_workspace.lock().unwrap();
        for sid in removed {
            self.pty.remove(&sid);
            index.remove(&sid);
        }
        drop(index);
        Some(ws_id)
    }

    /// `split_id` is unique only WITHIN one workspace's tree (each
    /// `LayoutStore` keeps its own counter) — two workspaces routinely
    /// share a split_id. `SetDividerPositionRequest.workspace_id` (proto
    /// field 3) disambiguates: when non-empty and it names a workspace
    /// this host currently serves, the resize is scoped to THAT
    /// workspace's store only — a hit or miss there never spills into any
    /// other tree. Empty `workspace_id` means a legacy client (pre field-3)
    /// or a caller that genuinely doesn't know it; degrade to the old
    /// behavior of matching whichever tree's split id hits first, which
    /// stays correct as long as there is exactly one workspace (the
    /// pre-M2 case this fallback exists for).
    fn set_divider(&self, workspace_id: &[u8], split_id: &[u8], ratio: f64) -> Option<Vec<u8>> {
        let mut workspaces = self.workspaces.lock().unwrap();
        if !workspace_id.is_empty() {
            return match workspaces.get_mut(workspace_id) {
                Some(entry) => match entry.store.set_divider(split_id, ratio) {
                    Ok(true) => Some(entry.id.clone()),
                    Ok(false) | Err(_) => None,
                },
                None => None,
            };
        }
        for entry in workspaces.values_mut() {
            match entry.store.set_divider(split_id, ratio) {
                Ok(true) => return Some(entry.id.clone()),
                Ok(false) => return None,
                Err(_) => continue,
            }
        }
        None
    }

    fn activate_tab(&self, pane_id: &[u8], surface_id: &[u8]) -> Option<Vec<u8>> {
        let ws_id = self.workspace_id_for_surface(pane_id)?;
        let changed = self
            .with_store(&ws_id, |store| store.activate_tab(pane_id, surface_id))
            .and_then(|r| r.ok())
            .unwrap_or(false);
        changed.then_some(ws_id)
    }

    /// Fork a login shell for a split/new-tab pane, inheriting the source
    /// pane's cwd. Registered *ephemeral* — the pane revives on attach
    /// while it's still dead-but-present in the tree (same as declared
    /// surfaces), but the respawn spec is dropped the moment it's
    /// actually removed (explicit close, or the dead-watcher below), so
    /// closing it is permanent for this daemon lifetime and a raw
    /// `AttachSurface` for the same id can't resurrect it.
    fn spawn_ephemeral(
        self: &Arc<Self>,
        source_pane: &[u8],
        workspace_id: &[u8],
        durable: bool,
    ) -> Option<SurfaceId> {
        self.with_open_surface_admission(|| {
            self.spawn_ephemeral_unlocked(source_pane, workspace_id, durable)
        })
        .flatten()
    }

    fn spawn_ephemeral_unlocked(
        self: &Arc<Self>,
        source_pane: &[u8],
        workspace_id: &[u8],
        durable: bool,
    ) -> Option<SurfaceId> {
        let cwd = self
            .pty
            .list()
            .into_iter()
            .find(|s| s.surface_id == source_pane)
            .map(|s| s.cwd.clone())
            .filter(|c| !c.is_empty());
        let n = self.ephemeral_counter.fetch_add(1, Ordering::Relaxed);
        // `\0`-prefixed: surface_id_from_name is a deterministic hash, and
        // a plain "split-{n}" could collide with an operator's own
        // TERMMESH_PEER_SURFACES entry of the same name (register_and_spawn
        // would then overwrite that declared surface's live PTY). An
        // environment variable's value cannot contain an embedded NUL on
        // any POSIX system, so parse_surfaces_env can never hand back a
        // name that produces this prefix -- the collision is structurally
        // impossible, not just unlikely.
        //
        // The nonce covers the other direction: without it the counter
        // restarts at 1 with the daemon and replays the same ids over panes
        // and manifests that survived the restart.
        let surface_id = surface_id_from_name(&format!("\0split-{}-{n}", self.ephemeral_nonce));
        let spec = SpawnSpec {
            title: format!("shell {n}"),
            command: "/bin/sh".into(),
            args: vec!["-c".into(), super::surface::login_shell_cmd()],
            cols: 80,
            rows: 24,
            cwd,
            kind: super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        self.pty.register_and_spawn_managed(
            surface_id.clone(),
            spec,
            if durable {
                SurfaceLifetime::Session
            } else {
                SurfaceLifetime::Temporary
            },
        );
        // register_and_spawn_ephemeral logs-and-continues on failure; only
        // report a surface that actually exists.
        let surface = self
            .pty
            .list()
            .into_iter()
            .find(|s| s.surface_id == surface_id)?;
        self.surface_workspace
            .lock()
            .unwrap()
            .insert(surface_id.clone(), workspace_id.to_vec());
        self.watch_ephemeral(surface);
        Some(surface_id)
    }

    /// Remove an ephemeral pane from the tree when its shell exits on its
    /// own (typed `exit`, crashed, got HUP'd from inside). Declared
    /// surfaces deliberately have no watcher — their dead pane stays
    /// visible and revives on the next attach.
    ///
    /// A user-initiated ClosePane races this: close removes the pane and
    /// hangs the shell up, then the watcher fires and finds nothing —
    /// remove_surface returns false and no second push goes out.
    fn watch_ephemeral(self: &Arc<Self>, surface: Arc<PtySurface>) {
        let host = Arc::downgrade(self);
        let sid = surface.surface_id.clone();
        self.ephemeral_watched.lock().unwrap().insert(sid.clone());
        tokio::spawn(async move {
            // Register interest before checking the flag: notify_waiters
            // only wakes CURRENT waiters, so the reverse order would miss
            // a death landing between check and await.
            let notified = surface.dead_notify.notified();
            if !surface.dead.load(Ordering::Acquire) {
                notified.await;
            }
            let Some(host) = host.upgrade() else { return };
            host.ephemeral_watched.lock().unwrap().remove(&sid);
            // Route the removal to whichever workspace's tree currently
            // holds this surface (the reverse index), not always the
            // default — a dead ephemeral pane can belong to any workspace.
            let Some(ws_id) = host.workspace_id_for_surface(&sid) else {
                return;
            };
            let removed = host
                .with_store(&ws_id, |store| store.remove_surface(&sid))
                .unwrap_or(false);
            if removed {
                // Out of the tree → out of the roster (it is already dead;
                // remove only drops the map entry and re-signals a corpse)
                // and out of the reverse index.
                host.pty.remove(&sid);
                host.surface_workspace.lock().unwrap().remove(&sid);
                host.schedule_layout_push(ws_id);
            }
        });
    }

    /// Push the layout of each workspace whose pane titles changed, so the
    /// sidebar of every viewer shows what the programs named their windows
    /// instead of the names the panes were spawned under. Titles arriving
    /// within [`TITLE_PUSH_INTERVAL`] share one push.
    pub fn watch_title_changes(self: &Arc<Self>) {
        use tokio::sync::broadcast::error::{RecvError, TryRecvError};
        let mut changes = super::surface::subscribe_title_changes();
        // A surface that titled itself before this subscription kept its
        // unseen mark with no one to clear it. Its title is already in every
        // snapshot, so clear the mark and let the next change announce.
        for surface in self.pty.list() {
            surface.mark_title_seen();
        }
        let host = Arc::downgrade(self);
        tokio::spawn(async move {
            loop {
                let mut changed = HashSet::new();
                let mut lagged = false;
                match changes.recv().await {
                    Ok(surface_id) => {
                        changed.insert(surface_id);
                    }
                    Err(RecvError::Lagged(_)) => lagged = true,
                    Err(RecvError::Closed) => return,
                }
                tokio::time::sleep(TITLE_PUSH_INTERVAL).await;
                loop {
                    match changes.try_recv() {
                        Ok(surface_id) => {
                            changed.insert(surface_id);
                        }
                        Err(TryRecvError::Lagged(_)) => lagged = true,
                        Err(_) => break,
                    }
                }
                let Some(host) = host.upgrade() else { return };
                for surface in host.pty.list() {
                    if lagged || changed.contains(&surface.surface_id) {
                        surface.mark_title_seen();
                    }
                }
                // A lagged receiver does not know which surfaces it missed.
                let workspaces: HashSet<Vec<u8>> = if lagged {
                    host.workspaces.lock().unwrap().keys().cloned().collect()
                } else {
                    changed
                        .iter()
                        .filter_map(|surface_id| host.workspace_id_for_surface(surface_id))
                        .collect()
                };
                for workspace_id in workspaces {
                    host.schedule_layout_push(workspace_id);
                }
            }
        });
    }

    /// Debounced fan-out of `workspace_id`'s current tree to every
    /// connection. The snapshot is taken when the timer fires, so a burst
    /// of mutations against the SAME workspace yields one push carrying
    /// the final state. Per-workspace debounce (`pending_pushes`) means a
    /// concurrent burst against a DIFFERENT workspace schedules and fires
    /// its own push independently instead of being swallowed by this one.
    pub fn schedule_layout_push(self: &Arc<Self>, workspace_id: Vec<u8>) {
        {
            let mut pending = self.pending_pushes.lock().unwrap();
            if !pending.insert(workspace_id.clone()) {
                return;
            }
        }
        let host = Arc::clone(self);
        tokio::spawn(async move {
            tokio::time::sleep(PUSH_DEBOUNCE).await;
            host.pending_pushes.lock().unwrap().remove(&workspace_id);
            let layout = {
                let _timing = time_section("layout_push_snapshot", WORKER_LIMIT);
                host.layout_snapshot_for(&workspace_id)
            };
            let payload = Payload::WorkspaceUpdate(WorkspaceUpdate {
                kind: Some(workspace_update::Kind::WorkspaceLayout(
                    WorkspaceLayoutChanged {
                        workspace_id: workspace_id.clone(),
                        layout,
                    },
                )),
            });
            host.clients.broadcast(&payload);
            // Let the writers that broadcast woke run before the roster is
            // built. The last one woken sits in this worker's LIFO slot, which
            // no other worker can steal, until this task yields: without the
            // yield that one client's terminal output waited out the build.
            // Building the roster first is no way around it: nothing else is
            // awake yet, so every socket would wait out the build.
            tokio::task::yield_now().await;
            // A roster subscriber needs layout-derived pane metadata too;
            // publish the complete post-debounce roster alongside the focused
            // layout delta so it converges after reconnect or missed frames.
            host.broadcast_workspace_roster();
        });
    }

    /// Complete workspace roster for `SubscribeWorkspaceList` snapshots and
    /// change pushes. Reusing `list_workspaces` guarantees the same IDs,
    /// titles, default flag and layouts as the synchronous discovery RPC.
    pub fn workspace_roster(&self) -> Vec<Workspace> {
        #[cfg(test)]
        {
            let gate = self.roster_build_gate.lock().unwrap().clone();
            if let Some(gate) = gate {
                gate();
            }
        }
        self.list_workspaces()
            .into_iter()
            .map(|entry| Workspace {
                workspace_id: entry.id,
                title: entry.title,
                layout: entry.layout,
                window_id: Vec::new(),
                window_title: String::new(),
                is_default: entry.is_default,
            })
            .collect()
    }

    pub fn broadcast_workspace_roster(&self) {
        // `workspace_roster` rebuilds a layout snapshot for EVERY workspace,
        // each a recursive walk of its pane tree. With nobody subscribed that
        // is pure waste, and this runs on every debounced layout push — which
        // fires throughout a divider drag.
        if !self.clients.has_roster_subscriber() {
            return;
        }
        self.clients
            .broadcast_to_roster_subscribers(&Payload::WorkspaceListChanged(
                WorkspaceListChanged {
                    workspaces: self.workspace_roster(),
                },
            ));
    }

    /// Wire snapshot of any single workspace's tree by id. Scoped
    /// `WorkspaceLayoutChanged` pushes (`schedule_layout_push`) and
    /// `list_workspaces` both go through this so a mutation to — or a
    /// listing of — a non-default workspace is reported under ITS id
    /// instead of being misattributed to the default workspace.
    pub fn layout_snapshot_for(&self, workspace_id: &[u8]) -> Option<WorkspaceLayout> {
        if workspace_id == self.default_id() {
            return self.layout_snapshot();
        }
        self.stored_layout(workspace_id)
    }

    fn stored_layout(&self, workspace_id: &[u8]) -> Option<WorkspaceLayout> {
        let workspaces = self.workspaces.lock().unwrap();
        let held = time_section("workspaces_lock_hold", LOCK_LIMIT);
        let captured = workspaces
            .get(workspace_id)
            .map(|entry| entry.store.capture(&self.pty));
        // Released first, so the timer never logs under the lock.
        drop(workspaces);
        drop(held);
        captured.and_then(LayoutCapture::into_proto)
    }

    /// Wire snapshot of the default workspace's tree. Only a negotiated
    /// durable close may keep it empty; legacy and restored empty workspaces
    /// retain the historical reseed behavior.
    pub fn layout_snapshot(&self) -> Option<WorkspaceLayout> {
        self.reseed_empty_default();
        self.stored_layout(&self.default_id())
    }

    /// Tile the current surfaces into a default workspace that has no pane.
    fn reseed_empty_default(&self) {
        let default_id = self.default_id();
        let needs_reseed = self
            .workspaces
            .lock()
            .unwrap()
            .get(&default_id)
            .is_some_and(|entry| entry.store.is_empty() && !entry.allows_empty);
        if needs_reseed {
            let surfaces: Vec<Arc<PtySurface>> = self
                .pty
                .list()
                .into_iter()
                .filter(|surface| surface.kind() == SurfaceKind::Pty)
                .collect();
            if !surfaces.is_empty() {
                let mut workspaces = self.workspaces.lock().unwrap();
                if let Some(entry) = workspaces.get_mut(&default_id) {
                    if entry.store.is_empty() && !entry.allows_empty {
                        entry.store = LayoutStore::balanced_from_surfaces(&surfaces);
                    }
                }
                drop(workspaces);
                let mut index = self.surface_workspace.lock().unwrap();
                for surface in surfaces {
                    index
                        .entry(surface.surface_id.clone())
                        .or_insert_with(|| default_id.clone());
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::peer::surface::surface_id_from_name;

    fn sid(name: &str) -> SurfaceId {
        surface_id_from_name(name)
    }

    #[tokio::test]
    async fn leader_reverse_route_fans_out_and_first_exact_response_wins() {
        let router = Arc::new(Broadcaster::new());
        let (older_tx, mut older_rx) = mpsc::channel(4);
        let (newest_tx, mut newest_rx) = mpsc::channel(4);
        let (attacker_tx, mut attacker_rx) = mpsc::channel(4);
        let older = router.register(older_tx, Arc::new(AtomicU64::new(10)), vec![0xA1; 16]);
        let newest = router.register(newest_tx, Arc::new(AtomicU64::new(20)), vec![0xA1; 16]);
        let attacker = router.register(attacker_tx, Arc::new(AtomicU64::new(20)), vec![0xB1; 16]);
        let request = TeamLeaderCommandRequest {
            request_id: vec![0x41; peer_proto::team_leader::REQUEST_ID_BYTES],
            method: "team.delegate".into(),
            params_json: r#"{"submit_return":true}"#.into(),
            ..Default::default()
        };

        let pending_router = Arc::clone(&router);
        let pending_request = request.clone();
        let call = tokio::spawn(async move {
            pending_router
                .call_team_leader(pending_request, &[0xA1; 16])
                .await
        });

        let older_envelope = older_rx.recv().await.expect("older connection request");
        let newest_envelope = newest_rx.recv().await.expect("newest connection request");
        assert!(
            attacker_rx.try_recv().is_err(),
            "non-target peer must not receive the scoped grant"
        );
        let response = TeamLeaderCommandResponse {
            request_id: request.request_id,
            ok: true,
            result_json: r#"{"return_submitted":true}"#.into(),
            ..Default::default()
        };

        assert!(
            !router.resolve_team_leader(
                attacker.connection_id(),
                older_envelope.seq,
                response.clone()
            ),
            "another connection cannot win the response race"
        );
        assert!(
            !router.resolve_team_leader(
                older.connection_id(),
                older_envelope.seq + 1,
                response.clone()
            ),
            "the target must echo the exact request correlation"
        );
        assert!(router.resolve_team_leader(
            older.connection_id(),
            older_envelope.seq,
            response.clone()
        ));
        assert!(
            !router.resolve_team_leader(
                newest.connection_id(),
                newest_envelope.seq,
                response.clone()
            ),
            "a later response from another fanned-out route is stale"
        );
        assert!(
            !router.resolve_team_leader(older.connection_id(), older_envelope.seq, response),
            "a duplicate response cannot complete the request again"
        );
        assert!(call.await.unwrap().unwrap().ok);
    }

    #[tokio::test(start_paused = true)]
    async fn leader_reverse_route_waits_for_authorized_viewer_reconnect() {
        let router = Arc::new(Broadcaster::new());
        let peer_id = vec![0xA1; 16];
        let request = TeamLeaderCommandRequest {
            request_id: vec![0x45; peer_proto::team_leader::REQUEST_ID_BYTES],
            method: "team.delegate".into(),
            params_json: r#"{"submit_return":true}"#.into(),
            ..Default::default()
        };

        let pending_router = Arc::clone(&router);
        let pending_request = request.clone();
        let pending_peer_id = peer_id.clone();
        let call = tokio::spawn(async move {
            pending_router
                .call_team_leader(pending_request, &pending_peer_id)
                .await
        });
        tokio::task::yield_now().await;
        assert!(
            !call.is_finished(),
            "a transient viewer gap must not reject delegation before reconnect"
        );

        tokio::time::advance(Duration::from_secs(5)).await;
        let (attacker_tx, _attacker_rx) = mpsc::channel(4);
        let _attacker = router.register(attacker_tx, Arc::new(AtomicU64::new(10)), vec![0xB1; 16]);
        tokio::task::yield_now().await;
        assert!(
            !call.is_finished(),
            "an unrelated viewer must not satisfy the scoped reconnect wait"
        );
        let (viewer_tx, mut viewer_rx) = mpsc::channel(4);
        let viewer = router.register(viewer_tx, Arc::new(AtomicU64::new(10)), peer_id);
        let envelope = viewer_rx.recv().await.expect("reconnected viewer request");
        let response = TeamLeaderCommandResponse {
            request_id: request.request_id,
            ok: true,
            result_json: r#"{"task":{"id":"task-1"}}"#.into(),
            ..Default::default()
        };
        assert!(router.resolve_team_leader(viewer.connection_id(), envelope.seq, response,));
        assert!(call.await.unwrap().unwrap().ok);
    }

    #[tokio::test(start_paused = true)]
    async fn leader_reverse_route_bounds_the_viewer_reconnect_wait() {
        let router = Arc::new(Broadcaster::new());
        let request = TeamLeaderCommandRequest {
            request_id: vec![0x44; peer_proto::team_leader::REQUEST_ID_BYTES],
            method: "team.status".into(),
            params_json: "{}".into(),
            ..Default::default()
        };

        let pending_router = Arc::clone(&router);
        let call =
            tokio::spawn(
                async move { pending_router.call_team_leader(request, &[0xA1; 16]).await },
            );
        tokio::task::yield_now().await;
        tokio::time::advance(Duration::from_secs(
            peer_proto::team_leader::COMMAND_PENDING_TIMEOUT_SECS + 1,
        ))
        .await;

        assert_eq!(
            call.await.unwrap().unwrap_err(),
            "authorized peer viewer did not reconnect"
        );
    }

    #[tokio::test]
    async fn leader_reverse_route_survives_one_connection_drop() {
        let router = Arc::new(Broadcaster::new());
        let peer_id = vec![0xA1; 16];
        let (first_tx, mut first_rx) = mpsc::channel(4);
        let (second_tx, mut second_rx) = mpsc::channel(4);
        let first = router.register(first_tx, Arc::new(AtomicU64::new(10)), peer_id.clone());
        let second = router.register(second_tx, Arc::new(AtomicU64::new(20)), peer_id.clone());
        let request = TeamLeaderCommandRequest {
            request_id: vec![0x46; peer_proto::team_leader::REQUEST_ID_BYTES],
            method: "team.status".into(),
            params_json: "{}".into(),
            ..Default::default()
        };

        let pending_router = Arc::clone(&router);
        let pending_request = request.clone();
        let call = tokio::spawn(async move {
            pending_router
                .call_team_leader(pending_request, &[0xA1; 16])
                .await
        });
        let first_envelope = first_rx.recv().await.expect("first route");
        let second_envelope = second_rx.recv().await.expect("second route");
        let second_connection_id = second.connection_id();
        drop(second);

        let response = TeamLeaderCommandResponse {
            request_id: request.request_id,
            ok: true,
            result_json: "{}".into(),
            ..Default::default()
        };
        assert!(
            !router.resolve_team_leader(
                second_connection_id,
                second_envelope.seq,
                response.clone()
            ),
            "a disconnected route cannot answer while another route remains"
        );
        assert!(router.resolve_team_leader(first.connection_id(), first_envelope.seq, response));
        assert!(call.await.unwrap().unwrap().ok);
    }

    #[tokio::test]
    async fn leader_reverse_route_fails_immediately_when_all_connections_drop() {
        let router = Arc::new(Broadcaster::new());
        let peer_id = vec![0xA1; 16];
        let (first_tx, mut first_rx) = mpsc::channel(4);
        let (second_tx, mut second_rx) = mpsc::channel(4);
        let first = router.register(first_tx, Arc::new(AtomicU64::new(10)), peer_id.clone());
        let second = router.register(second_tx, Arc::new(AtomicU64::new(20)), peer_id.clone());
        let request = TeamLeaderCommandRequest {
            request_id: vec![0x47; peer_proto::team_leader::REQUEST_ID_BYTES],
            method: "team.status".into(),
            params_json: "{}".into(),
            ..Default::default()
        };

        let pending_router = Arc::clone(&router);
        let call =
            tokio::spawn(
                async move { pending_router.call_team_leader(request, &[0xA1; 16]).await },
            );
        first_rx.recv().await.expect("first route");
        second_rx.recv().await.expect("second route");
        drop(first);
        assert!(
            !call.is_finished(),
            "one live route must keep the call pending"
        );
        drop(second);

        let result = tokio::time::timeout(Duration::from_secs(1), call)
            .await
            .expect("all-route disconnect should not wait for command timeout")
            .unwrap();
        assert_eq!(result.unwrap_err(), "authorized peer viewer is unavailable");
    }

    #[tokio::test]
    async fn leader_reverse_route_ignores_backpressured_connection() {
        let router = Arc::new(Broadcaster::new());
        let peer_id = vec![0xA1; 16];
        let (blocked_tx, _blocked_rx) = mpsc::channel(1);
        blocked_tx
            .try_send(Envelope::default())
            .expect("fill blocked connection channel");
        let _blocked = router.register(blocked_tx, Arc::new(AtomicU64::new(10)), peer_id.clone());
        let (healthy_tx, mut healthy_rx) = mpsc::channel(4);
        let healthy = router.register(healthy_tx, Arc::new(AtomicU64::new(20)), peer_id.clone());
        let request = TeamLeaderCommandRequest {
            request_id: vec![0x48; peer_proto::team_leader::REQUEST_ID_BYTES],
            method: "team.status".into(),
            params_json: "{}".into(),
            ..Default::default()
        };

        let pending_router = Arc::clone(&router);
        let pending_request = request.clone();
        let call = tokio::spawn(async move {
            pending_router
                .call_team_leader(pending_request, &[0xA1; 16])
                .await
        });
        let envelope = healthy_rx.recv().await.expect("healthy route request");
        let response = TeamLeaderCommandResponse {
            request_id: request.request_id,
            ok: true,
            result_json: "{}".into(),
            ..Default::default()
        };
        assert!(router.resolve_team_leader(healthy.connection_id(), envelope.seq, response));
        assert!(call.await.unwrap().unwrap().ok);
    }

    #[tokio::test]
    async fn duplicate_leader_request_joins_the_inflight_result() {
        let router = Arc::new(Broadcaster::new());
        let (viewer_tx, mut viewer_rx) = mpsc::channel(4);
        let viewer = router.register(viewer_tx, Arc::new(AtomicU64::new(10)), vec![0xA1; 16]);
        let request = TeamLeaderCommandRequest {
            request_id: vec![0x44; peer_proto::team_leader::REQUEST_ID_BYTES],
            method: "team.delegate".into(),
            params_json: r#"{"submit_return":true}"#.into(),
            ..Default::default()
        };

        let first_router = Arc::clone(&router);
        let first_request = request.clone();
        let first = tokio::spawn(async move {
            first_router
                .call_team_leader(first_request, &[0xA1; 16])
                .await
        });
        let envelope = viewer_rx.recv().await.expect("one viewer request");

        let retry_router = Arc::clone(&router);
        let retry_request = request.clone();
        let retry = tokio::spawn(async move {
            retry_router
                .call_team_leader(retry_request, &[0xA1; 16])
                .await
        });
        tokio::task::yield_now().await;
        assert!(
            viewer_rx.try_recv().is_err(),
            "retry must not execute twice"
        );

        let response = TeamLeaderCommandResponse {
            request_id: request.request_id,
            ok: true,
            result_json: r#"{"return_submitted":true}"#.into(),
            ..Default::default()
        };
        assert!(router.resolve_team_leader(viewer.connection_id(), envelope.seq, response,));
        assert!(first.await.unwrap().unwrap().ok);
        assert!(retry.await.unwrap().unwrap().ok);
    }

    #[tokio::test]
    async fn duplicate_request_id_rejects_a_different_command() {
        let router = Arc::new(Broadcaster::new());
        let (viewer_tx, mut viewer_rx) = mpsc::channel(4);
        let _viewer = router.register(viewer_tx, Arc::new(AtomicU64::new(10)), vec![0xA1; 16]);
        let request = TeamLeaderCommandRequest {
            request_id: vec![0x45; peer_proto::team_leader::REQUEST_ID_BYTES],
            method: "team.status".into(),
            params_json: "{}".into(),
            ..Default::default()
        };
        let first_router = Arc::clone(&router);
        let first_request = request.clone();
        let first = tokio::spawn(async move {
            first_router
                .call_team_leader(first_request, &[0xA1; 16])
                .await
        });
        viewer_rx.recv().await.expect("first request");

        let mut conflicting = request;
        conflicting.method = "team.delegate".into();
        let error = router
            .call_team_leader(conflicting, &[0xA1; 16])
            .await
            .expect_err("different command must not join");
        assert_eq!(error, "request_id conflicts with an in-flight request");
        first.abort();
    }

    #[tokio::test]
    async fn dropping_leader_connection_releases_request_id_for_retry() {
        let router = Arc::new(Broadcaster::new());
        let peer_id = vec![0xA1; 16];
        let request = TeamLeaderCommandRequest {
            request_id: vec![0x42; peer_proto::team_leader::REQUEST_ID_BYTES],
            method: "team.read".into(),
            params_json: "{}".into(),
            ..Default::default()
        };

        let (first_tx, mut first_rx) = mpsc::channel(4);
        let first_guard = router.register(first_tx, Arc::new(AtomicU64::new(10)), peer_id.clone());
        let first_router = Arc::clone(&router);
        let first_request = request.clone();
        let first_call =
            tokio::spawn(
                async move { first_router.call_team_leader(first_request, &peer_id).await },
            );
        first_rx.recv().await.expect("first targeted request");
        let joined_router = Arc::clone(&router);
        let joined_request = request.clone();
        let joined_call = tokio::spawn(async move {
            joined_router
                .call_team_leader(joined_request, &[0xA1; 16])
                .await
        });
        tokio::task::yield_now().await;
        assert!(first_rx.try_recv().is_err(), "joined call must not resend");
        drop(first_guard);
        assert_eq!(
            first_call.await.unwrap().unwrap_err(),
            "authorized peer viewer is unavailable"
        );
        assert_eq!(
            joined_call.await.unwrap().unwrap_err(),
            "authorized peer viewer is unavailable"
        );

        let retry_peer_id = vec![0xA1; 16];
        let (retry_tx, mut retry_rx) = mpsc::channel(4);
        let retry_guard = router.register(
            retry_tx,
            Arc::new(AtomicU64::new(20)),
            retry_peer_id.clone(),
        );
        let retry_router = Arc::clone(&router);
        let retry_request = request.clone();
        let retry = tokio::spawn(async move {
            retry_router
                .call_team_leader(retry_request, &retry_peer_id)
                .await
        });
        let envelope = retry_rx.recv().await.expect("retried request");
        let response = TeamLeaderCommandResponse {
            request_id: request.request_id,
            ok: true,
            result_json: "{}".into(),
            ..Default::default()
        };
        assert!(router.resolve_team_leader(retry_guard.connection_id(), envelope.seq, response,));
        assert!(retry.await.unwrap().unwrap().ok);
    }

    #[test]
    fn stale_cleanup_cannot_remove_new_retry_with_same_request_id() {
        use std::sync::Barrier;
        use std::thread;

        let router = Arc::new(Broadcaster::new());
        let request_id = vec![0x43; peer_proto::team_leader::REQUEST_ID_BYTES];
        let (old_tx, _old_rx) = oneshot::channel();
        router.leader_pending.lock().unwrap().insert(
            request_id.clone(),
            PendingLeaderResponse {
                generation: 1,
                routes: vec![PendingLeaderRoute {
                    connection_id: 10,
                    correlation_id: 11,
                }],
                target_peer_id: vec![0xA1; 16],
                request: TeamLeaderCommandRequest {
                    request_id: request_id.clone(),
                    ..Default::default()
                },
                senders: vec![old_tx],
            },
        );
        router.leader_pending.lock().unwrap().remove(&request_id);

        // Model the exact failing order: the disconnected call has already
        // lost its route, but its later error/timeout cleanup is paused while
        // a retry registers the same request_id on a replacement connection.
        let retry_registered = Arc::new(Barrier::new(2));
        let allow_stale_cleanup = Arc::new(Barrier::new(2));
        let cleanup_router = Arc::clone(&router);
        let cleanup_request_id = request_id.clone();
        let cleanup_retry_registered = Arc::clone(&retry_registered);
        let cleanup_allowed = Arc::clone(&allow_stale_cleanup);
        let stale_cleanup = thread::spawn(move || {
            cleanup_retry_registered.wait();
            cleanup_allowed.wait();
            cleanup_router.fail_pending_leader_generation_if_matches(
                &cleanup_request_id,
                1,
                "stale cleanup",
            )
        });

        let (retry_tx, _retry_rx) = oneshot::channel();
        router.leader_pending.lock().unwrap().insert(
            request_id.clone(),
            PendingLeaderResponse {
                generation: 2,
                routes: vec![PendingLeaderRoute {
                    connection_id: 20,
                    correlation_id: 21,
                }],
                target_peer_id: vec![0xA1; 16],
                request: TeamLeaderCommandRequest {
                    request_id: request_id.clone(),
                    ..Default::default()
                },
                senders: vec![retry_tx],
            },
        );

        retry_registered.wait();
        allow_stale_cleanup.wait();
        assert!(!stale_cleanup.join().unwrap());
        let pending = router.leader_pending.lock().unwrap();
        let retry = pending
            .get(&request_id)
            .expect("retry must survive stale cleanup");
        assert_eq!(retry.generation, 2);
        assert_eq!(
            retry.routes,
            vec![PendingLeaderRoute {
                connection_id: 20,
                correlation_id: 21,
            }]
        );
    }

    #[test]
    fn project_root_walks_up_to_the_repo() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let repo = tmp.path().join("myproject");
        let nested = repo.join("daemon").join("src");
        std::fs::create_dir_all(&nested).expect("mkdir");
        std::fs::create_dir(repo.join(".git")).expect("mkdir .git");

        assert_eq!(
            walk_to_git_root(nested.to_str().unwrap()),
            repo.to_string_lossy()
        );
        assert_eq!(
            walk_to_git_root(repo.to_str().unwrap()),
            repo.to_string_lossy()
        );
    }

    #[test]
    fn project_root_accepts_a_git_file_for_worktrees() {
        // A `.git` FILE whose pointer is not a recognisable linked-worktree
        // gitdir still marks a repo root of its own.
        let tmp = tempfile::tempdir().expect("tempdir");
        let worktree = tmp.path().join("feature-branch");
        std::fs::create_dir_all(worktree.join("Sources")).expect("mkdir");
        std::fs::write(worktree.join(".git"), "gitdir: /elsewhere\n").expect("write");

        assert_eq!(
            walk_to_git_root(worktree.join("Sources").to_str().unwrap()),
            worktree.to_string_lossy()
        );
    }

    #[test]
    fn project_root_resolves_a_linked_worktree_to_its_primary() {
        // An agent's instance-tagged worktree is a temporary station of the
        // primary project — it must group under `demo`, not appear as a
        // ghost project called `demo-executor-260728-a3f2`.
        let tmp = tempfile::tempdir().expect("tempdir");
        let primary = tmp.path().join("demo");
        let worktree = tmp.path().join("demo-executor-260728-a3f2");
        std::fs::create_dir_all(worktree.join("src")).expect("mkdir");
        std::fs::write(
            worktree.join(".git"),
            format!(
                "gitdir: {}\n",
                primary.join(".git/worktrees/demo-executor").display()
            ),
        )
        .expect("write");

        assert_eq!(
            walk_to_git_root(worktree.join("src").to_str().unwrap()),
            primary.to_string_lossy()
        );
    }

    #[test]
    fn project_root_keeps_a_submodule_as_its_own_project() {
        // A submodule's `.git` file points into `.git/modules/…` — it is a
        // repository in its own right (ghostty inside term-mesh), so panes
        // working in it stay grouped under the submodule, never absorbed
        // into the superproject.
        let tmp = tempfile::tempdir().expect("tempdir");
        let superproject = tmp.path().join("term-mesh");
        let submodule = superproject.join("ghostty");
        std::fs::create_dir_all(submodule.join("src")).expect("mkdir");
        std::fs::write(
            submodule.join(".git"),
            format!(
                "gitdir: {}\n",
                superproject.join(".git/modules/ghostty").display()
            ),
        )
        .expect("write");

        assert_eq!(
            walk_to_git_root(submodule.join("src").to_str().unwrap()),
            submodule.to_string_lossy()
        );
    }

    #[test]
    fn project_root_is_empty_outside_a_repo_and_for_bad_input() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let plain = tmp.path().join("no-repo-here");
        std::fs::create_dir_all(&plain).expect("mkdir");

        // tempdir lives under /tmp (or /var/folders); neither is a repo.
        assert_eq!(walk_to_git_root(plain.to_str().unwrap()), "");
        assert_eq!(walk_to_git_root("relative/path"), "");
        assert_eq!(project_root_for(""), "");
    }

    /// Build a store with N single-tab panes without spawning PTYs.
    fn store_with(names: &[&str]) -> LayoutStore {
        let mut store = LayoutStore {
            root: None,
            next_split_id: 1,
        };
        let ids: Vec<SurfaceId> = names.iter().map(|n| sid(n)).collect();
        store.root = store.build_balanced(&ids, 0);
        store
    }

    /// Surface ids currently in `host`'s default workspace tree.
    fn default_surface_ids(host: &PeerHost) -> Vec<SurfaceId> {
        host.workspaces
            .lock()
            .unwrap()
            .get(&host.default_id())
            .unwrap()
            .store
            .surface_ids()
    }

    fn split_ids(store: &LayoutStore) -> Vec<Vec<u8>> {
        fn walk(node: &LayoutNode, out: &mut Vec<Vec<u8>>) {
            if let LayoutNode::Split {
                id, first, second, ..
            } = node
            {
                out.push(split_id_bytes(*id));
                walk(first, out);
                walk(second, out);
            }
        }
        let mut out = Vec::new();
        if let Some(root) = &store.root {
            walk(root, &mut out);
        }
        out
    }

    /// Current divider ratio for `split_id` in `store`, or `None` if no
    /// split with that id exists in the tree.
    fn divider_ratio(store: &LayoutStore, split_id: &[u8]) -> Option<f64> {
        fn walk(node: &LayoutNode, target: &[u8]) -> Option<f64> {
            if let LayoutNode::Split {
                id,
                divider,
                first,
                second,
                ..
            } = node
            {
                if split_id_bytes(*id) == target {
                    return Some(*divider);
                }
                return walk(first, target).or_else(|| walk(second, target));
            }
            None
        }
        store.root.as_ref().and_then(|root| walk(root, split_id))
    }

    #[test]
    fn balanced_seed_shapes() {
        assert!(store_with(&[]).is_empty());
        assert_eq!(store_with(&["a"]).surface_ids().len(), 1);
        let four = store_with(&["a", "b", "c", "d"]);
        assert_eq!(four.surface_ids().len(), 4);
        // 4 panes need 3 splits (2x2).
        assert_eq!(split_ids(&four).len(), 3);
    }

    #[test]
    fn split_adds_pane_and_changes_tree() {
        let mut store = store_with(&["a"]);
        let changed = store
            .split_pane(&sid("a"), Orientation::Horizontal, sid("b"))
            .unwrap();
        assert!(changed);
        assert_eq!(store.surface_ids(), vec![sid("a"), sid("b")]);
        assert_eq!(split_ids(&store).len(), 1);
    }

    #[test]
    fn split_unknown_pane_is_notfound_and_tree_unchanged() {
        let mut store = store_with(&["a"]);
        let before = store.surface_ids();
        assert_eq!(
            store
                .split_pane(&sid("ghost"), Orientation::Vertical, sid("b"))
                .unwrap_err(),
            LayoutError::NotFound
        );
        assert_eq!(store.surface_ids(), before);
    }

    #[test]
    fn close_promotes_sibling() {
        let mut store = store_with(&["a", "b"]);
        let removed = store.close_pane(&sid("a")).unwrap();
        assert_eq!(removed, vec![sid("a")]);
        assert_eq!(store.surface_ids(), vec![sid("b")]);
        // Split collapsed away.
        assert!(split_ids(&store).is_empty());
    }

    #[test]
    fn close_last_pane_is_refused() {
        let mut store = store_with(&["a"]);
        assert_eq!(
            store.close_pane(&sid("a")).unwrap_err(),
            LayoutError::LastPane
        );
        assert_eq!(store.surface_ids(), vec![sid("a")]);
    }

    #[test]
    fn durable_close_allows_an_empty_workspace_only_for_the_last_pane() {
        let mut store = store_with(&["a"]);
        assert_eq!(
            store.close_pane_allow_empty(&sid("a")).unwrap(),
            vec![sid("a")]
        );
        assert!(store.is_empty());

        let mut split = store_with(&["a", "b"]);
        assert_eq!(
            split.close_pane_allow_empty(&sid("a")).unwrap(),
            vec![sid("a")]
        );
        assert_eq!(split.surface_ids(), vec![sid("b")]);
    }

    /// F1 regression: a single-pane workspace (root is a bare Pane, the
    /// common default — one declared surface, never split) grown to
    /// multiple tabs via add_tab must let non-last tabs close normally.
    /// The pre-fix code refused every close as LastPane the moment root
    /// was a Pane, regardless of tabs.len().
    #[test]
    fn close_tab_in_single_pane_workspace_when_not_last() {
        let mut store = store_with(&["a"]);
        store.add_tab(&sid("a"), sid("b")).unwrap();
        // root is still a bare Pane (no split ever happened), now with 2 tabs.
        let removed = store.close_pane(&sid("a")).unwrap();
        assert_eq!(removed, vec![sid("a")]);
        assert_eq!(store.surface_ids(), vec![sid("b")]);
        // Only the true last tab is refused.
        assert_eq!(
            store.close_pane(&sid("b")).unwrap_err(),
            LayoutError::LastPane
        );
        assert_eq!(store.surface_ids(), vec![sid("b")]);
    }

    #[test]
    fn double_close_second_is_notfound() {
        let mut store = store_with(&["a", "b", "c"]);
        store.close_pane(&sid("a")).unwrap();
        assert_eq!(
            store.close_pane(&sid("a")).unwrap_err(),
            LayoutError::NotFound
        );
        assert_eq!(store.surface_ids(), vec![sid("b"), sid("c")]);
    }

    #[test]
    fn move_pane_keeps_surfaces_and_rejects_stale_targets() {
        let mut store = store_with(&["a", "b", "c"]);
        let before = store.surface_ids();
        assert!(!store.move_pane(&sid("c"), &sid("gone"), Orientation::Vertical, true));
        assert_eq!(store.surface_ids(), before);
        assert!(store.move_pane(&sid("c"), &sid("a"), Orientation::Vertical, true));
        assert_eq!(store.surface_ids(), vec![sid("c"), sid("a"), sid("b")]);
    }

    #[test]
    fn split_ids_stable_across_unrelated_mutations() {
        let mut store = store_with(&["a", "b"]);
        let before = split_ids(&store);
        store
            .split_pane(&sid("b"), Orientation::Vertical, sid("c"))
            .unwrap();
        let after = split_ids(&store);
        // The original split's id survives; one new id appended.
        assert!(after.contains(&before[0]));
        assert_eq!(after.len(), 2);
        // New id is distinct.
        assert_ne!(after[0], after[1]);
    }

    #[test]
    fn divider_clamps_and_reports_change() {
        let mut store = store_with(&["a", "b"]);
        let split = split_ids(&store)[0].clone();
        assert!(store.set_divider(&split, 0.3).unwrap());
        // Same value again: valid but unchanged → no push.
        assert!(!store.set_divider(&split, 0.3).unwrap());
        // Out-of-range finite values clamp (F3).
        assert!(store.set_divider(&split, -1.0).unwrap());
        assert!(!store.set_divider(&split, 0.0).unwrap()); // clamps to 0.05 again
        assert!(store.set_divider(&split, 2.0).unwrap()); // clamps to 0.95
    }

    #[test]
    fn divider_rejects_nan_inf_and_unknown_id() {
        let mut store = store_with(&["a", "b"]);
        let split = split_ids(&store)[0].clone();
        assert_eq!(
            store.set_divider(&split, f64::NAN).unwrap_err(),
            LayoutError::NotFound
        );
        assert_eq!(
            store.set_divider(&split, f64::INFINITY).unwrap_err(),
            LayoutError::NotFound
        );
        assert_eq!(
            store.set_divider(&[1, 2, 3], 0.5).unwrap_err(),
            LayoutError::NotFound
        );
        // F1: absurd id lengths.
        assert_eq!(
            store.set_divider(&[], 0.5).unwrap_err(),
            LayoutError::NotFound
        );
        assert_eq!(
            store.set_divider(&vec![0u8; 1024], 0.5).unwrap_err(),
            LayoutError::NotFound
        );
    }

    #[test]
    fn tabs_add_activate_and_close_within_pane() {
        let mut store = store_with(&["a", "b"]);
        assert!(store.add_tab(&sid("a"), sid("t2")).unwrap());
        // New tab became active; pane now has 2 tabs.
        assert_eq!(store.surface_ids(), vec![sid("a"), sid("t2"), sid("b")]);

        // Activate back to "a".
        assert!(store.activate_tab(&sid("t2"), &sid("a")).unwrap());
        // Same activation again: no change → no push.
        assert!(!store.activate_tab(&sid("t2"), &sid("a")).unwrap());

        // F5: activating a surface that is not one of this pane's tabs.
        assert_eq!(
            store.activate_tab(&sid("a"), &sid("b")).unwrap_err(),
            LayoutError::NotFound
        );

        // Closing one tab keeps the pane (and the other tab).
        let removed = store.close_pane(&sid("t2")).unwrap();
        assert_eq!(removed, vec![sid("t2")]);
        assert_eq!(store.surface_ids(), vec![sid("a"), sid("b")]);
    }

    #[test]
    fn close_active_tab_moves_active_to_neighbor() {
        let mut store = store_with(&["a", "b"]);
        store.add_tab(&sid("a"), sid("t2")).unwrap();
        // t2 is active; closing it must hand active back to "a".
        store.close_pane(&sid("t2")).unwrap();
        assert!(store.activate_tab(&sid("a"), &sid("a")).is_ok());
    }

    #[test]
    fn remove_surface_may_not_empty_tree_but_reports() {
        let mut store = store_with(&["a", "b"]);
        assert!(store.remove_surface(&sid("a")));
        // Sole survivor: self-exit of the last pane is kept (dead pane
        // stays visible; respawn revives it on next attach).
        assert!(!store.remove_surface(&sid("b")));
        assert_eq!(store.surface_ids(), vec![sid("b")]);
        // Unknown surface: no-op.
        assert!(!store.remove_surface(&sid("ghost")));
    }

    #[test]
    fn deep_tree_proto_roundtrip_no_overflow() {
        // F7: a pathologically deep tree must serialize without blowing
        // the stack. 512 successive splits of the same pane produce a
        // maximally unbalanced tree.
        let mut store = store_with(&["p0"]);
        for i in 1..=512 {
            store
                .split_pane(&sid("p0"), Orientation::Horizontal, sid(&format!("p{i}")))
                .unwrap();
        }
        let manager = PtyManager::new();
        let proto = store.snapshot_proto(&manager).expect("tree present");
        // Depth check: walk down the first chain counting splits.
        let mut depth = 0usize;
        let mut cursor = &proto;
        while let Some(workspace_layout::Node::Split(split)) = &cursor.node {
            depth += 1;
            cursor = split.first.as_ref().expect("first child");
        }
        assert_eq!(depth, 512);
    }

    /// F5 regression: an ephemeral split's id must never collide with a
    /// declared `TERMMESH_PEER_SURFACES` name, even one deliberately
    /// chosen to match the ephemeral naming scheme. Structural, not
    /// probabilistic: a `\0` can never appear in an env var's value, so
    /// hashing it into the ephemeral name makes the collision impossible
    /// regardless of what an operator names their declared surfaces.
    #[test]
    fn ephemeral_ids_cannot_collide_with_declared_names() {
        for guess in ["split-1", "split-2", "split-0", "split-100"] {
            assert_ne!(
                surface_id_from_name(guess),
                surface_id_from_name(&format!("\0{guess}")),
                "a declared surface literally named {guess:?} would collide with an ephemeral id"
            );
        }
    }

    /// The counter behind an ephemeral id restarts at 1 with the daemon,
    /// so before the per-process nonce the first split pane of every run
    /// hashed to the same surface id. That is not academic: a leader pane
    /// spawned two minutes after a daemon restart took the id of a
    /// six-day-old orphan that was still running, and the viewer holding
    /// that id in a project manifest reached the wrong surface.
    ///
    /// Two hosts here stand in for two daemon runs, exactly as
    /// `default_workspace_id_is_random_across_hosts` does for the
    /// workspace id this same fix already reached.
    #[tokio::test]
    async fn ephemeral_ids_do_not_repeat_across_daemon_runs() {
        async fn first_split_id(host: Arc<PeerHost>) -> Vec<u8> {
            host.apply_control(WorkspaceControl {
                kind: Some(workspace_control::Kind::SplitPane(
                    peer_proto::v1::SplitPaneRequest {
                        pane_id: sid("base"),
                        orientation: "horizontal".into(),
                    },
                )),
            });
            let ids = default_surface_ids(&host);
            ids.into_iter()
                .find(|id| id != &sid("base"))
                .expect("split added a pane")
        }

        async fn booted_host() -> Arc<PeerHost> {
            let manager = Arc::new(PtyManager::new());
            let base = PtySurface::spawn(sid("base"), "cat".into(), "/bin/cat", &[], 80, 24, None)
                .expect("spawn /bin/cat");
            manager.insert_surface(base);
            Arc::new(PeerHost::new(manager))
        }

        let host_a = booted_host().await;
        let host_b = booted_host().await;
        assert_ne!(
            host_a.ephemeral_nonce, host_b.ephemeral_nonce,
            "each daemon process must name its ephemeral surfaces in its own space"
        );
        assert_ne!(
            first_split_id(host_a).await,
            first_split_id(host_b).await,
            "the first split of two daemon runs must not share a surface id"
        );
    }

    /// F4 regression: SplitPane must stop forking shells once the
    /// registered-surface ceiling is hit, rather than letting any peer
    /// that can reach Ready (ssh-passthrough is the entire trust model)
    /// exhaust the daemon uid's PIDs/PTYs. Splits the same base pane far
    /// past the cap and confirms the surface count halts exactly there.
    #[tokio::test]
    async fn split_pane_stops_at_surface_cap() {
        let manager = Arc::new(PtyManager::new());
        let base = PtySurface::spawn(sid("base"), "cat".into(), "/bin/cat", &[], 80, 24, None)
            .expect("spawn /bin/cat");
        manager.insert_surface(base);
        let host = Arc::new(PeerHost::new(manager));

        for _ in 0..(PeerHost::MAX_PEER_SURFACES + 20) {
            host.apply_control(WorkspaceControl {
                kind: Some(workspace_control::Kind::SplitPane(
                    peer_proto::v1::SplitPaneRequest {
                        pane_id: sid("base"),
                        orientation: "horizontal".into(),
                    },
                )),
            });
        }

        assert_eq!(host.pty.list().len(), PeerHost::MAX_PEER_SURFACES);
    }

    /// Under the common macOS soft limit of 256 open files the daemon still
    /// opens every surface the cap allows: it raises its own limit before
    /// the first PTY. Each named test runs in a child started with that limit.
    #[test]
    fn the_surface_cap_fits_under_a_soft_open_file_limit_of_256() {
        for name in [
            "peer::layout::tests::split_pane_stops_at_surface_cap",
            "peer::layout::tests::create_workspace_at_max_peer_surfaces_skips_seed_and_stays_empty",
        ] {
            let out = crate::peer::fd_limit::run_test_with_soft_limit(name, 256, &[]);
            let stdout = String::from_utf8_lossy(&out.stdout);
            assert!(
                out.status.success() && stdout.contains("1 passed"),
                "{name} under a soft limit of 256:\n{stdout}\n{}",
                String::from_utf8_lossy(&out.stderr)
            );
        }
    }

    /// R8 end to end inside the daemon: split spawns a real login shell,
    /// hanging that shell up (as if the user typed `exit`) must remove
    /// its pane from the tree and schedule a push — without touching the
    /// surviving pane.
    #[tokio::test]
    async fn ephemeral_self_exit_removes_pane() {
        let manager = Arc::new(PtyManager::new());
        let base = PtySurface::spawn(sid("base"), "cat".into(), "/bin/cat", &[], 80, 24, None)
            .expect("spawn /bin/cat");
        manager.insert_surface(base);
        let host = Arc::new(PeerHost::new(manager));
        assert_eq!(default_surface_ids(&host).len(), 1);

        host.apply_control(WorkspaceControl {
            kind: Some(workspace_control::Kind::SplitPane(
                peer_proto::v1::SplitPaneRequest {
                    pane_id: sid("base"),
                    orientation: "horizontal".into(),
                },
            )),
        });
        assert_eq!(default_surface_ids(&host).len(), 2, "split landed");

        // The ephemeral shell "exits": SIGHUP → PTY reader EOF →
        // dead_notify → watcher prunes the pane.
        let ephemeral = host
            .pty
            .list()
            .into_iter()
            .find(|s| s.surface_id != sid("base"))
            .expect("ephemeral surface exists");
        ephemeral.hangup();

        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        loop {
            if default_surface_ids(&host) == vec![sid("base")] {
                break;
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "watcher never pruned the dead ephemeral pane; tree = {:?}",
                default_surface_ids(&host)
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        // Roster pruned too.
        assert!(host.pty.list().iter().all(|s| s.surface_id == sid("base")));
    }

    fn temporary_surface_ids(host: &PeerHost) -> Vec<SurfaceId> {
        host.pty
            .list()
            .into_iter()
            .map(|surface| surface.surface_id.clone())
            .filter(|id| host.pty.is_temporary(id))
            .collect()
    }

    /// A workspace a legacy client created has one temporary shell as its
    /// only pane. Reaping it once its viewer left used to leave the tree
    /// naming a surface with no process and no respawn spec, so every later
    /// attach to that workspace was refused with "surface not found".
    #[tokio::test]
    async fn abandoned_last_pane_of_a_workspace_is_not_reaped() {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::with_workspaces(
            Arc::clone(&manager),
            vec![persisted("term-meshd", true)],
        ));
        host.seed_empty_workspaces();
        let dev = host.create_workspace("dev".into());
        let dev_shell = workspace_surface_ids(&host, &dev);
        assert_eq!(dev_shell.len(), 1);
        assert_eq!(temporary_surface_ids(&host), dev_shell);
        assert!(host.surface_is_last_pane(&dev_shell[0]));

        crate::peer::connection::reap_if_abandoned_after(
            &host,
            &dev_shell[0],
            Duration::from_millis(20),
        );
        tokio::time::sleep(Duration::from_millis(300)).await;

        let surface = host
            .pty
            .list()
            .into_iter()
            .find(|surface| surface.surface_id == dev_shell[0])
            .expect("the workspace's only pane must keep its surface");
        assert!(surface.info().attachable);
    }

    /// The guard is narrow: a temporary pane with a sibling is still
    /// reclaimed, and its pane leaves the tree.
    #[tokio::test]
    async fn abandoned_pane_with_a_sibling_is_still_reaped() {
        let manager = Arc::new(PtyManager::new());
        let base = PtySurface::spawn(sid("base"), "cat".into(), "/bin/cat", &[], 80, 24, None)
            .expect("spawn /bin/cat");
        manager.insert_surface(base);
        let host = Arc::new(PeerHost::new(manager));
        host.apply_control(WorkspaceControl {
            kind: Some(workspace_control::Kind::SplitPane(
                peer_proto::v1::SplitPaneRequest {
                    pane_id: sid("base"),
                    orientation: "horizontal".into(),
                },
            )),
        });
        let ephemeral = temporary_surface_ids(&host);
        assert_eq!(ephemeral.len(), 1, "split landed");
        assert!(!host.surface_is_last_pane(&ephemeral[0]));

        crate::peer::connection::reap_if_abandoned_after(
            &host,
            &ephemeral[0],
            Duration::from_millis(20),
        );

        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while default_surface_ids(&host) != vec![sid("base")] {
            assert!(
                tokio::time::Instant::now() < deadline,
                "abandoned sibling pane was never reaped; tree = {:?}",
                default_surface_ids(&host)
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert!(host.pty.get_or_respawn(&ephemeral[0]).is_none());
    }

    /// `tm-agent gc sweep --category peer_surfaces --apply` against a real
    /// host: of four idle shells, it ends only the one nothing holds. The one
    /// a viewer watches, the one running a command and the one a Project
    /// manifest names keep running.
    // Multi-threaded: the waits below block their thread, and the shells'
    // readers must keep running meanwhile.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_gc_sweep_ends_only_the_idle_shell_nothing_holds() {
        let _shell = crate::peer::surface::TestShellCmd::set("exec /bin/sh");
        let manager = Arc::new(PtyManager::new());
        let base = PtySurface::spawn(sid("base"), "cat".into(), "/bin/cat", &[], 80, 24, None)
            .expect("spawn /bin/cat");
        manager.insert_surface(base);
        let host = Arc::new(PeerHost::new(manager));
        for _ in 0..4 {
            host.apply_control(WorkspaceControl {
                kind: Some(workspace_control::Kind::SplitPane(
                    peer_proto::v1::SplitPaneRequest {
                        pane_id: sid("base"),
                        orientation: "horizontal".into(),
                    },
                )),
            });
        }
        let shells = temporary_surface_ids(&host);
        assert_eq!(shells.len(), 4, "four splits landed");
        let surface = |id: &SurfaceId| {
            host.pty
                .list()
                .into_iter()
                .find(|surface| &surface.surface_id == id)
                .expect("surface")
        };
        let wait_for = |what: &str, done: &dyn Fn() -> bool| {
            let deadline = std::time::Instant::now() + Duration::from_secs(10);
            while !done() {
                assert!(std::time::Instant::now() < deadline, "timed out: {what}");
                std::thread::sleep(Duration::from_millis(50));
            }
        };
        wait_for("every shell at its prompt", &|| {
            shells
                .iter()
                .all(|id| surface(id).foreground_workload_active() == Some(false))
        });
        let (idle, watched, busy, published) = (&shells[0], &shells[1], &shells[2], &shells[3]);

        host.pty.note_attached(watched);
        surface(busy)
            .write_all(b"sleep 30\n")
            .expect("type into the busy shell");
        wait_for("the busy shell's command", &|| {
            surface(busy).foreground_workload_active() == Some(true)
        });
        host.project_presentations.lock().unwrap().insert(
            "project".into(),
            super::super::persist::PersistedProjectPresentation {
                owner_peer_id: "owner".into(),
                project_id: "project".into(),
                team_name: "team".into(),
                team_uuid: "uuid".into(),
                working_directory: "/tmp".into(),
                project_root: "/tmp".into(),
                created_at_unix_secs: 0,
                leader_surface_id: hex::encode(published),
                leader_cli: String::new(),
                leader_model: String::new(),
                delegation_configured: String::new(),
                delegation_effective: String::new(),
                delegation_pending: String::new(),
                members: Vec::new(),
                revision: 1,
            },
        );

        let refs = || crate::gc::GcRefs {
            peer_surfaces: Some(host.surface_activity()),
            peer_host: Some(Arc::downgrade(&host)),
            ..Default::default()
        };
        // Zero idle days: what the test checks is everything but the clock.
        let opts = crate::gc::GcOptions {
            categories: Some(vec![crate::gc::CATEGORY_PEER_SURFACES.into()]),
            peer_idle_days: Some(0),
            ..Default::default()
        };
        let idle_shell = surface(idle);
        let idle_pid = idle_shell.pid();
        assert!(idle_pid > 0);
        let home = tempfile::tempdir().unwrap();
        let paths = crate::gc::GcPaths::from_home(home.path());
        let plan = crate::gc::build_plan(&paths, &opts, &refs());
        let summary = crate::gc::execute_sweep(&paths, &plan, true, false, &refs()).unwrap();

        let outcome = |id: &SurfaceId| {
            summary
                .outcomes
                .iter()
                .find(|outcome| outcome.path == format!("peer-surface:{}", hex::encode(id)))
                .unwrap_or_else(|| panic!("no outcome for {id:?}: {:?}", summary.outcomes))
                .clone()
        };
        assert_eq!(outcome(idle).action, "ended", "{:?}", summary.outcomes);
        assert_eq!(summary.removed, 1, "{:?}", summary.outcomes);
        for (id, reason) in [
            (watched, "attached"),
            (busy, "foreground_busy"),
            (published, "project_manifest"),
        ] {
            let kept = outcome(id);
            assert_eq!(kept.action, "skipped", "{reason}");
            assert!(kept.reason.contains(reason), "{reason}: {}", kept.reason);
        }

        wait_for("the idle shell's pane leaving the tree", &|| {
            !default_surface_ids(&host).contains(idle)
        });
        // Leaving the tree is the watcher's bookkeeping; the sweep's job is
        // the shell itself.
        wait_for("the idle shell's process to end", &|| {
            !idle_shell.is_live() && unsafe { libc::kill(idle_pid, 0) } != 0
        });
        for id in [watched, busy, published] {
            assert!(surface(id).is_live(), "a held shell keeps running");
        }
        for id in [watched, busy, published] {
            host.pty.remove(id);
        }
    }

    fn workspace_surface_ids(host: &PeerHost, workspace_id: &[u8]) -> Vec<SurfaceId> {
        host.workspaces
            .lock()
            .unwrap()
            .get(workspace_id)
            .unwrap()
            .store
            .surface_ids()
    }

    /// Every pane of a workspace is temporary and its viewer leaves, so all
    /// their reaps fire together. Killing a process does not take its leaf
    /// out of the tree; the watcher does that later. A second reap that ran
    /// in between saw a sibling that was already dying, removed the last
    /// live shell, and left the workspace naming a surface that is gone.
    #[tokio::test]
    async fn sibling_panes_reaped_together_keep_one_live_pane() {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::with_workspaces(
            Arc::clone(&manager),
            vec![persisted("term-meshd", true)],
        ));
        host.seed_empty_workspaces();
        let dev = host.create_workspace("dev".into());
        let dev_surface_ids = |host: &PeerHost| workspace_surface_ids(host, &dev);
        let first = dev_surface_ids(&host);
        assert_eq!(first.len(), 1);
        host.apply_control(WorkspaceControl {
            kind: Some(workspace_control::Kind::SplitPane(
                peer_proto::v1::SplitPaneRequest {
                    pane_id: first[0].clone(),
                    orientation: "horizontal".into(),
                },
            )),
        });
        let panes = dev_surface_ids(&host);
        assert_eq!(panes.len(), 2, "split landed in dev");
        assert!(panes.iter().all(|id| host.pty.is_temporary(id)));

        for pane in &panes {
            crate::peer::connection::reap_if_abandoned_after(
                &host,
                pane,
                Duration::from_millis(20),
            );
        }

        // Wait for the tree to settle: every leaf left must name a surface
        // the manager still has.
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        loop {
            let leaves = dev_surface_ids(&host);
            let live: Vec<_> = leaves
                .iter()
                .filter(|id| host.pty.contains(id))
                .cloned()
                .collect();
            if leaves.len() == 1 && live.len() == 1 {
                break;
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "dev never settled on one live pane; leaves = {leaves:?}, live = {live:?}"
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let survivor = dev_surface_ids(&host);
        assert!(host.pty.get_or_respawn(&survivor[0]).is_some());
    }

    /// The shell boot seeds into an empty workspace is the one the user works
    /// in. Once a split gives it a sibling it is no longer the last pane, and
    /// as a temporary shell it was reclaimed when every viewer stayed away
    /// past the grace; it now lives for the session like the split beside it.
    #[tokio::test]
    async fn a_boot_seed_with_a_sibling_outlives_its_viewer() {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::with_workspaces(
            Arc::clone(&manager),
            vec![persisted("term-meshd", true), persisted("dev", false)],
        ));
        host.seed_empty_workspaces();
        assert!(
            temporary_surface_ids(&host).is_empty(),
            "boot seeds no temporary shell"
        );
        let seed = workspace_surface_ids(&host, &sid("dev"));
        assert_eq!(seed.len(), 1);
        assert_eq!(manager.lifetime(&seed[0]), Some(SurfaceLifetime::Session));

        host.apply_control_with_lifetime(
            WorkspaceControl {
                kind: Some(workspace_control::Kind::SplitPane(
                    peer_proto::v1::SplitPaneRequest {
                        pane_id: seed[0].clone(),
                        orientation: "horizontal".into(),
                    },
                )),
            },
            true,
        );
        assert_eq!(
            workspace_surface_ids(&host, &sid("dev")).len(),
            2,
            "split landed"
        );
        assert!(!host.surface_is_last_pane(&seed[0]));

        crate::peer::connection::reap_if_abandoned_after(
            &host,
            &seed[0],
            Duration::from_millis(20),
        );
        tokio::time::sleep(Duration::from_millis(300)).await;

        assert!(workspace_surface_ids(&host, &sid("dev")).contains(&seed[0]));
        let shell = host
            .pty
            .list()
            .into_iter()
            .find(|surface| surface.surface_id == seed[0])
            .expect("the seed keeps its surface");
        assert!(shell.is_live(), "the seed's shell keeps running");
    }

    #[test]
    fn snapshot_survives_manager_without_surfaces() {
        // Surfaces absent from the manager still serialize with empty
        // metadata — shape must never diverge from the tree.
        let store = store_with(&["a", "b"]);
        let manager = PtyManager::new();
        let proto = store.snapshot_proto(&manager).unwrap();
        match proto.node.unwrap() {
            workspace_layout::Node::Split(split) => {
                assert_eq!(split.orientation, "horizontal");
                assert!(!split.split_id.is_empty());
            }
            other => panic!("expected split root, got {other:?}"),
        }
    }

    // ---- M1: workspace collection ----------------------------------

    /// A freshly booted host always has exactly one workspace — the
    /// default (`DAEMON_WORKSPACE`) — matching the pre-M1 single-workspace
    /// behavior, just expressed through the collection now. M1 dropped the
    /// deterministic `surface_id_from_name(DAEMON_WORKSPACE)` id
    /// derivation in favor of a random 16-byte id assigned at creation
    /// (see the `layout::DAEMON_WORKSPACE` doc comment), so this only
    /// checks the id's shape and the entry/host agreement, not a fixed
    /// value.
    #[test]
    fn default_workspace_exists_after_boot() {
        let manager = Arc::new(PtyManager::new());
        let host = PeerHost::new(manager);

        let default_id = host.default_id();
        let workspaces = host.workspaces.lock().unwrap();
        assert_eq!(workspaces.len(), 1);
        let entry = workspaces
            .get(&default_id)
            .expect("default workspace present");
        assert_eq!(entry.id, default_id);
        assert_eq!(entry.name, DAEMON_WORKSPACE);
        assert!(entry.is_default);
        assert_eq!(default_id.len(), 16, "id must be a random 16-byte value");
        assert_ne!(
            default_id,
            surface_id_from_name(DAEMON_WORKSPACE),
            "id must no longer be derivable from the workspace name"
        );
    }

    /// Two hosts constructed via `new` must not collide on workspace id —
    /// the whole point of moving off a deterministic name-derived id.
    #[test]
    fn default_workspace_id_is_random_across_hosts() {
        let host_a = PeerHost::new(Arc::new(PtyManager::new()));
        let host_b = PeerHost::new(Arc::new(PtyManager::new()));
        assert_ne!(host_a.default_id(), host_b.default_id());
    }

    /// Booting with surfaces already registered seeds the default
    /// workspace's tree AND the surface→workspace reverse index for every
    /// one of them — the index is not an afterthought populated lazily.
    #[tokio::test]
    async fn boot_seeds_reverse_index_for_declared_surfaces() {
        let manager = Arc::new(PtyManager::new());
        let base = PtySurface::spawn(sid("base"), "cat".into(), "/bin/cat", &[], 80, 24, None)
            .expect("spawn /bin/cat");
        manager.insert_surface(base);
        let host = PeerHost::new(Arc::clone(&manager));

        assert_eq!(
            host.workspace_id_for_surface(&sid("base")),
            Some(host.default_id())
        );
        assert_eq!(host.workspace_id_for_surface(&sid("ghost")), None);
    }

    /// With multiple workspace entries present, the reverse index must
    /// resolve each surface to the workspace that actually owns it, not
    /// always the default — this is the routing primitive `apply_control`
    /// and `watch_ephemeral` depend on.
    #[test]
    fn reverse_index_resolves_correct_workspace_across_entries() {
        let manager = Arc::new(PtyManager::new());
        let host = PeerHost::new(manager);

        // Manually add a second workspace and wire the reverse index for a
        // surface homed there. Production only ever creates the default
        // workspace at boot (Create-workspace RPCs are a later task); this
        // simulates the resulting shape directly.
        let ws2_id = surface_id_from_name("second");
        {
            let mut workspaces = host.workspaces.lock().unwrap();
            let store2 = store_with(&["x"]);
            workspaces.insert(
                ws2_id.clone(),
                WorkspaceEntry {
                    id: ws2_id.clone(),
                    name: "second".into(),
                    is_default: false,
                    allows_empty: false,
                    project_ids: BTreeSet::new(),
                    store: store2,
                },
            );
        }
        host.surface_workspace
            .lock()
            .unwrap()
            .insert(sid("x"), ws2_id.clone());

        assert_eq!(host.workspaces.lock().unwrap().len(), 2);
        assert_eq!(
            host.workspace_id_for_surface(&sid("x")),
            Some(ws2_id.clone())
        );
        assert_eq!(host.workspace_id_for_surface(&sid("nowhere")), None);
        assert_ne!(ws2_id, host.default_id());
    }

    /// P1-1 regression: `split_id` is only unique WITHIN one workspace's
    /// tree, so two independently-built workspaces routinely mint the same
    /// id (each `LayoutStore`'s counter starts at 1). Passing a non-empty
    /// `workspace_id` to `PeerHost::set_divider` must scope the resize to
    /// that workspace's store only — the other workspace's divider, which
    /// shares the same split_id, must stay exactly as it was.
    #[test]
    fn set_divider_scoped_to_workspace_id_leaves_other_workspace_untouched() {
        let manager = Arc::new(PtyManager::new());
        let host = PeerHost::new(manager);
        let default_id = host.default_id();

        {
            let mut workspaces = host.workspaces.lock().unwrap();
            workspaces.get_mut(&default_id).unwrap().store = store_with(&["a", "b"]);
        }
        let ws2_id = surface_id_from_name("second");
        {
            let mut workspaces = host.workspaces.lock().unwrap();
            workspaces.insert(
                ws2_id.clone(),
                WorkspaceEntry {
                    id: ws2_id.clone(),
                    name: "second".into(),
                    is_default: false,
                    allows_empty: false,
                    project_ids: BTreeSet::new(),
                    store: store_with(&["x", "y"]),
                },
            );
        }

        let (default_split, ws2_split) = {
            let workspaces = host.workspaces.lock().unwrap();
            (
                split_ids(&workspaces.get(&default_id).unwrap().store)[0].clone(),
                split_ids(&workspaces.get(&ws2_id).unwrap().store)[0].clone(),
            )
        };
        assert_eq!(
            default_split, ws2_split,
            "test setup requires colliding split ids across workspaces — each \
             LayoutStore's counter independently starts at 1"
        );
        let split_id = default_split;

        // Scoped to ws2: only ws2's divider moves.
        let changed = host.set_divider(&ws2_id, &split_id, 0.3);
        assert_eq!(changed, Some(ws2_id.clone()));

        let workspaces = host.workspaces.lock().unwrap();
        assert_eq!(
            divider_ratio(&workspaces.get(&ws2_id).unwrap().store, &split_id),
            Some(0.3)
        );
        assert_ne!(
            divider_ratio(&workspaces.get(&default_id).unwrap().store, &split_id),
            Some(0.3),
            "default workspace's divider (same split_id, different workspace) must be untouched"
        );
        // An unknown workspace_id (that still names no store) resolves to
        // nothing rather than silently falling back to first-match.
        drop(workspaces);
        assert_eq!(
            host.set_divider(&sid("ghost-workspace"), &split_id, 0.7),
            None
        );
    }

    /// Legacy-client fallback: an empty `workspace_id` (pre field-3 clients)
    /// still degrades to matching whichever tree's split_id hits first —
    /// the single-workspace-compatible behavior this path exists for.
    #[test]
    fn set_divider_empty_workspace_id_falls_back_to_first_match() {
        let manager = Arc::new(PtyManager::new());
        let host = PeerHost::new(manager);
        let default_id = host.default_id();
        {
            let mut workspaces = host.workspaces.lock().unwrap();
            workspaces.get_mut(&default_id).unwrap().store = store_with(&["a", "b"]);
        }
        let split_id = {
            let workspaces = host.workspaces.lock().unwrap();
            split_ids(&workspaces.get(&default_id).unwrap().store)[0].clone()
        };

        let changed = host.set_divider(&[], &split_id, 0.3);
        assert_eq!(changed, Some(default_id.clone()));
        let workspaces = host.workspaces.lock().unwrap();
        assert_eq!(
            divider_ratio(&workspaces.get(&default_id).unwrap().store, &split_id),
            Some(0.3)
        );
    }

    /// Multi-workspace regression: `watch_ephemeral` must prune the dead
    /// pane from the workspace that actually owns it (via the reverse
    /// index), not always the default — and must leave every other
    /// workspace's tree, and the reverse index entries for its own
    /// surfaces, untouched.
    #[tokio::test]
    async fn watch_ephemeral_prunes_only_the_owning_workspace() {
        let manager = Arc::new(PtyManager::new());
        let base_a = PtySurface::spawn(sid("base-a"), "cat".into(), "/bin/cat", &[], 80, 24, None)
            .expect("spawn base-a");
        manager.insert_surface(base_a);
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        // Default workspace was seeded from the manager's contents at
        // construction time — base-a only.

        let base_b = PtySurface::spawn(sid("base-b"), "cat".into(), "/bin/cat", &[], 80, 24, None)
            .expect("spawn base-b");
        manager.insert_surface(base_b);

        // Second workspace, manually populated with base-b — stands in for
        // a future Create/attach-workspace RPC not built in this task.
        let ws2_id = surface_id_from_name("second");
        {
            let mut workspaces = host.workspaces.lock().unwrap();
            let surfaces_b: Vec<_> = manager
                .list()
                .into_iter()
                .filter(|s| s.surface_id == sid("base-b"))
                .collect();
            let store2 = LayoutStore::balanced_from_surfaces(&surfaces_b);
            workspaces.insert(
                ws2_id.clone(),
                WorkspaceEntry {
                    id: ws2_id.clone(),
                    name: "second".into(),
                    is_default: false,
                    allows_empty: false,
                    project_ids: BTreeSet::new(),
                    store: store2,
                },
            );
        }
        host.surface_workspace
            .lock()
            .unwrap()
            .insert(sid("base-b"), ws2_id.clone());

        let ephemeral_id = host
            .spawn_ephemeral(&sid("base-b"), &ws2_id, false)
            .expect("spawn ephemeral in ws2");
        {
            let mut workspaces = host.workspaces.lock().unwrap();
            workspaces
                .get_mut(&ws2_id)
                .unwrap()
                .store
                .split_pane(
                    &sid("base-b"),
                    Orientation::Horizontal,
                    ephemeral_id.clone(),
                )
                .unwrap();
        }

        let ephemeral_surface = manager
            .list()
            .into_iter()
            .find(|s| s.surface_id == ephemeral_id)
            .expect("ephemeral surface exists");
        ephemeral_surface.hangup();

        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        loop {
            let ws2_ids = host
                .workspaces
                .lock()
                .unwrap()
                .get(&ws2_id)
                .unwrap()
                .store
                .surface_ids();
            if ws2_ids == vec![sid("base-b")] {
                break;
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "watcher never pruned ws2's ephemeral pane; ws2 tree = {ws2_ids:?}"
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        }

        // Default workspace's tree (base-a only) is untouched.
        assert_eq!(default_surface_ids(&host), vec![sid("base-a")]);
        // Reverse index entry for the pruned surface is gone; base-a's and
        // base-b's own entries are untouched.
        let index = host.surface_workspace.lock().unwrap();
        assert!(!index.contains_key(&ephemeral_id));
        assert_eq!(index.get(&sid("base-a")), Some(&host.default_id()));
        assert_eq!(index.get(&sid("base-b")), Some(&ws2_id));
    }

    // ---- M1: with_workspaces / persistence-driven boot --------------

    fn persisted(name: &str, is_default: bool) -> PersistedWorkspace {
        PersistedWorkspace {
            id: sid(name),
            name: name.to_string(),
            is_default,
            project_ids: Vec::new(),
        }
    }

    /// `with_workspaces` seeds the default entry's tree from the
    /// manager's current surfaces (matching `new`'s behavior) but leaves
    /// every non-default entry an empty workspace — M1's boot-from-env
    /// contract creates named workspaces empty, not pre-tiled.
    #[tokio::test]
    async fn with_workspaces_seeds_default_only() {
        let manager = Arc::new(PtyManager::new());
        let base = PtySurface::spawn(sid("base"), "cat".into(), "/bin/cat", &[], 80, 24, None)
            .expect("spawn /bin/cat");
        manager.insert_surface(base);

        let host = PeerHost::with_workspaces(
            Arc::clone(&manager),
            vec![persisted("term-meshd", true), persisted("dev", false)],
        );

        let workspaces = host.workspaces.lock().unwrap();
        assert_eq!(workspaces.len(), 2);
        assert_eq!(host.default_id(), sid("term-meshd"));

        let default_entry = workspaces.get(&sid("term-meshd")).unwrap();
        assert!(default_entry.is_default);
        assert_eq!(default_entry.store.surface_ids(), vec![sid("base")]);

        let dev_entry = workspaces.get(&sid("dev")).unwrap();
        assert!(!dev_entry.is_default);
        assert!(dev_entry.store.is_empty(), "non-default entries boot empty");

        // Reverse index only covers the default workspace's surfaces.
        assert_eq!(
            host.workspace_id_for_surface(&sid("base")),
            Some(sid("term-meshd"))
        );
    }

    /// A collection with no entry marked `is_default` (a hand-built `Vec`
    /// bypassing `persist::boot`'s own guard) must still produce a usable
    /// host: the first entry is promoted rather than leaving
    /// `workspace_id` unset.
    #[test]
    fn with_workspaces_promotes_first_entry_when_none_marked_default() {
        let manager = Arc::new(PtyManager::new());
        let host = PeerHost::with_workspaces(manager, vec![persisted("orphan", false)]);

        assert_eq!(host.default_id(), sid("orphan"));
        let workspaces = host.workspaces.lock().unwrap();
        assert!(workspaces.get(&sid("orphan")).unwrap().is_default);
    }

    /// `default_workspace_title` surfaces whatever name the default entry
    /// currently carries — the mechanism `TERMMESH_PEER_WORKSPACE_TITLE`
    /// and a future rename RPC both flow through, and what
    /// `connection.rs`'s `ListWorkspaces` handler now reads directly
    /// instead of always calling `hostname_or`.
    #[test]
    fn default_workspace_title_reflects_persisted_name() {
        let manager = Arc::new(PtyManager::new());
        let host = PeerHost::with_workspaces(manager, vec![persisted("my-custom-title", true)]);
        assert_eq!(host.default_workspace_title(), "my-custom-title");
    }

    /// M3: an unknown id is still refused as `NotFound`, and removing a
    /// non-default workspace still works exactly as before. Once only one
    /// workspace is left, removing THAT one (even though it happens to be
    /// the default) is refused as `LastWorkspace` — the collection-level
    /// invariant is now "never zero workspaces", not "never touch default".
    #[test]
    fn remove_workspace_refuses_unknown_and_last_but_removes_non_default() {
        let manager = Arc::new(PtyManager::new());
        let host = PeerHost::with_workspaces(
            manager,
            vec![persisted("term-meshd", true), persisted("dev", false)],
        );

        assert_eq!(
            host.remove_workspace(&sid("ghost")),
            Err(RemoveWorkspaceError::NotFound)
        );
        assert_eq!(host.remove_workspace(&sid("dev")), Ok(()));
        assert_eq!(
            host.workspaces.lock().unwrap().len(),
            1,
            "default survives, dev is gone"
        );
        // Removing it again is now NotFound, not a second success.
        assert_eq!(
            host.remove_workspace(&sid("dev")),
            Err(RemoveWorkspaceError::NotFound)
        );
        // Only the default is left now — refused as the LAST workspace,
        // not because it is the default.
        assert_eq!(
            host.remove_workspace(&sid("term-meshd")),
            Err(RemoveWorkspaceError::LastWorkspace)
        );
    }

    /// M3(b): the very last remaining workspace can never be removed,
    /// regardless of `is_default` — un-namespaced control and
    /// `default_id()` always need a home to resolve to.
    #[test]
    fn remove_last_workspace_is_refused() {
        let manager = Arc::new(PtyManager::new());
        let host = PeerHost::new(manager);
        let default_id = host.default_id();

        assert_eq!(
            host.remove_workspace(&default_id),
            Err(RemoveWorkspaceError::LastWorkspace)
        );
        assert_eq!(
            host.workspaces.lock().unwrap().len(),
            1,
            "the last workspace survives"
        );
    }

    /// M3(a): deleting the DEFAULT workspace is now allowed once another
    /// workspace exists to take over. The old default's own surfaces
    /// (standing in for static `TERMMESH_PEER_SURFACES` shells) are torn
    /// down exactly like any other workspace delete rather than re-homed,
    /// and the sole survivor is promoted (`is_default = true`,
    /// `default_id()` updated) with its own tree left untouched.
    #[tokio::test]
    async fn remove_default_workspace_promotes_survivor_and_tears_down_old_default_surfaces() {
        let manager = Arc::new(PtyManager::new());
        let base = PtySurface::spawn(sid("base"), "cat".into(), "/bin/cat", &[], 80, 24, None)
            .expect("spawn /bin/cat");
        manager.insert_surface(base);
        // `PeerHost::new` seeds the sole (default) workspace's tree from
        // the manager's current surfaces — "base" stands in for a
        // declared TERMMESH_PEER_SURFACES shell owned by the default.
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        let old_default_id = host.default_id();
        assert_eq!(default_surface_ids(&host), vec![sid("base")]);

        let dev_id = host.create_workspace("dev".into());

        assert_eq!(host.remove_workspace(&old_default_id), Ok(()));

        // Old default's surface was torn down, not re-homed into "dev".
        assert!(!manager.list().iter().any(|s| s.surface_id == sid("base")));
        assert!(!host
            .surface_workspace
            .lock()
            .unwrap()
            .contains_key(&sid("base")));

        // "dev" is the only survivor, so it is unambiguously promoted.
        assert_eq!(host.default_id(), dev_id);
        let workspaces = host.workspaces.lock().unwrap();
        assert_eq!(workspaces.len(), 1);
        let dev_entry = workspaces.get(&dev_id).unwrap();
        assert!(dev_entry.is_default);
        assert!(
            !dev_entry.store.is_empty(),
            "promoted default keeps its own tree (its create-seeded pane), no re-parenting of the old default's panes"
        );
    }

    /// M3: when more than one survivor remains after the default is
    /// removed, promotion is deterministic — the lowest workspace id wins,
    /// matching `HashMap`'s unstable iteration order being unusable here.
    #[test]
    fn remove_default_workspace_promotes_lowest_id_survivor_deterministically() {
        let manager = Arc::new(PtyManager::new());
        let host = PeerHost::with_workspaces(
            manager,
            vec![
                persisted("term-meshd", true),
                persisted("alpha", false),
                persisted("bravo", false),
            ],
        );
        let default_id = host.default_id();
        let expected_new_default = [sid("alpha"), sid("bravo")].into_iter().min().unwrap();

        assert_eq!(host.remove_workspace(&default_id), Ok(()));

        assert_eq!(host.default_id(), expected_new_default);
        let workspaces = host.workspaces.lock().unwrap();
        assert_eq!(workspaces.len(), 2);
        assert!(workspaces.get(&expected_new_default).unwrap().is_default);
    }

    // ---- M2: create/rename/delete workspace lifecycle -----------------

    /// `create_workspace` assigns a random 16-byte id, adds an empty
    /// entry `list_workspaces` immediately reflects (title verbatim,
    /// `layout: None`), and never touches the default workspace.
    // `create_workspace` schedules a debounced layout push (`tokio::spawn`
    // under the hood), so this needs a live Tokio runtime even though
    // nothing in the test body itself awaits.
    #[tokio::test]
    async fn create_workspace_adds_empty_entry_without_disturbing_default() {
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        let default_id = host.default_id();

        let new_id = host.create_workspace("scratch".into());
        assert_eq!(new_id.len(), 16, "id must be a random 16-byte value");
        assert_ne!(new_id, default_id);

        let roster = host.list_workspaces();
        assert_eq!(roster.len(), 2);
        let created = roster
            .iter()
            .find(|e| e.id == new_id)
            .expect("new entry present");
        assert_eq!(created.title, "scratch");
        assert!(
            created.layout.is_some(),
            "a created workspace is seeded with its first pane so it is usable immediately"
        );
        let default_entry = roster
            .iter()
            .find(|e| e.id == default_id)
            .expect("default untouched");
        assert_eq!(default_entry.title, DAEMON_WORKSPACE);
    }

    /// P1-2 regression: `create_workspace`'s "seed a first pane" step was
    /// an unconditional `spawn_ephemeral` — unlike `split_pane`/`new_tab`,
    /// it never checked `MAX_PEER_SURFACES`, so looping `CreateWorkspace`
    /// bypassed the registered-surface cap entirely (uncapped PTY spawn).
    /// At the cap, the workspace must still be created — just left empty,
    /// exactly like a non-default workspace restored from
    /// `peer-workspaces.json` — and no additional PTY may be spawned.
    #[tokio::test]
    async fn create_workspace_at_max_peer_surfaces_skips_seed_and_stays_empty() {
        let manager = Arc::new(PtyManager::new());
        let base = PtySurface::spawn(sid("base"), "cat".into(), "/bin/cat", &[], 80, 24, None)
            .expect("spawn /bin/cat");
        manager.insert_surface(base);
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));

        // Drive the surface count up to the cap via the same mechanism
        // `split_pane_stops_at_surface_cap` uses — real spawns halt exactly
        // at MAX_PEER_SURFACES because split_pane's own cap check runs
        // before spawn_ephemeral.
        for _ in 0..(PeerHost::MAX_PEER_SURFACES + 20) {
            host.apply_control(WorkspaceControl {
                kind: Some(workspace_control::Kind::SplitPane(
                    peer_proto::v1::SplitPaneRequest {
                        pane_id: sid("base"),
                        orientation: "horizontal".into(),
                    },
                )),
            });
        }
        assert_eq!(
            host.pty.list().len(),
            PeerHost::MAX_PEER_SURFACES,
            "test setup requires the cap already hit"
        );

        let new_id = host.create_workspace("overflow".into());

        assert_eq!(
            host.pty.list().len(),
            PeerHost::MAX_PEER_SURFACES,
            "create_workspace must not spawn past the cap"
        );
        let roster = host.list_workspaces();
        let created = roster
            .iter()
            .find(|e| e.id == new_id)
            .expect("workspace still created");
        assert!(
            created.layout.is_none(),
            "seed must be skipped (not merely failed) once the cap is already hit"
        );
    }

    /// `rename_workspace` changes only the name, leaving the id (and
    /// every other entry) untouched; an unknown or empty id is a no-op.
    #[test]
    fn rename_workspace_changes_title_not_id() {
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        let default_id = host.default_id();

        assert!(host.rename_workspace(&default_id, "renamed".into()));
        assert_eq!(host.default_workspace_title(), "renamed");
        assert_eq!(
            host.default_id(),
            default_id,
            "id must survive a rename unchanged"
        );

        assert!(
            !host.rename_workspace(&sid("ghost"), "hijack".into()),
            "unknown id is a no-op"
        );
        assert!(
            !host.rename_workspace(&[], "hijack".into()),
            "empty id is a no-op"
        );
        assert_eq!(
            host.default_workspace_title(),
            "renamed",
            "no-op must not have applied"
        );
    }

    /// A client that never subscribed to the roster is not sent one, and
    /// with no subscriber at all the roster is never even assembled.
    ///
    /// Building it walks every workspace's pane tree, and this runs on every
    /// debounced layout push — which fires repeatedly throughout a divider
    /// drag. A viewer watching a single pane was receiving the whole roster
    /// each time, right after the scoped delta it actually asked for.
    #[tokio::test]
    async fn workspace_roster_reaches_only_subscribers() {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));

        let (plain_tx, mut plain_rx) = mpsc::channel(8);
        let _plain = host
            .clients
            .register(plain_tx, Arc::new(AtomicU64::new(0)), vec![0xC1; 16]);
        assert!(
            !host.clients.has_roster_subscriber(),
            "registering alone must not imply a subscription"
        );

        host.broadcast_workspace_roster();
        assert!(
            plain_rx.try_recv().is_err(),
            "a non-subscriber must receive nothing"
        );

        let (sub_tx, mut sub_rx) = mpsc::channel(8);
        let wants = Arc::new(AtomicBool::new(false));
        let _sub = host.clients.register_with_roster_flag(
            sub_tx,
            Arc::new(AtomicU64::new(0)),
            vec![0xD1; 16],
            Arc::clone(&wants),
            false,
        );
        wants.store(true, Ordering::Relaxed);
        assert!(host.clients.has_roster_subscriber());

        host.broadcast_workspace_roster();
        assert!(
            matches!(
                sub_rx.try_recv().ok().and_then(|env| env.payload),
                Some(Payload::WorkspaceListChanged(_))
            ),
            "the subscriber must get the roster"
        );
        assert!(
            plain_rx.try_recv().is_err(),
            "the non-subscriber must still receive nothing"
        );
    }

    /// A layout snapshot looks up no git branch. `PtySurface::info` discovers
    /// the repository of a surface's directory for its branch, which a layout
    /// does not carry. A roster takes one snapshot per workspace and each one
    /// reads every surface, so a retitling pane had the daemon run that
    /// discovery workspaces x surfaces times a push.
    #[tokio::test]
    async fn workspace_roster_looks_up_no_git_branch() {
        use crate::peer::surface::git_branch_lookups;

        let manager = Arc::new(PtyManager::new());
        let surface = PtySurface::spawn(
            sid("in-repository"),
            "shell".into(),
            "/bin/sh",
            &["-c", "sleep 5"],
            80,
            24,
            None,
        )
        .expect("spawn /bin/sh");
        manager.insert_surface(Arc::clone(&surface));
        let host = Arc::new(PeerHost::new(manager));

        let before = git_branch_lookups();
        let roster = host.workspace_roster();
        assert_eq!(
            git_branch_lookups(),
            before,
            "building the roster must not look up a git branch"
        );
        assert!(
            roster.iter().any(|workspace| workspace.layout.is_some()),
            "the roster must still carry the surface's layout"
        );

        surface.info();
        assert_eq!(
            git_branch_lookups(),
            before + 1,
            "the counter must see the lookup `info` runs"
        );
    }

    /// The system-call reads of a snapshot, as `(surface, field)`, and whether every read
    /// ran with the `workspaces` lock free.
    fn metadata_reads(
        host: &Arc<PeerHost>,
        snapshot: impl FnOnce(&PeerHost),
    ) -> (Vec<(SurfaceId, &'static str)>, bool) {
        use crate::peer::surface::set_metadata_probe;

        let reads = std::rc::Rc::new(std::cell::RefCell::new((Vec::new(), true)));
        let seen = std::rc::Rc::clone(&reads);
        let probed = Arc::clone(host);
        set_metadata_probe(Some(Box::new(move |surface_id, field| {
            let mut seen = seen.borrow_mut();
            if field != "title" {
                seen.0.push((surface_id.to_vec(), field));
            }
            seen.1 &= probed.workspaces.try_lock().is_ok();
        })));
        snapshot(host);
        set_metadata_probe(None);
        let mut result = reads.take();
        result.0.sort();
        result
    }

    /// Three workspaces of two panes each. The second pane of the last one
    /// has an extra tab in the background. Returns each workspace's active
    /// surfaces and the background tab.
    fn host_with_three_workspaces() -> (Arc<PeerHost>, Vec<(Vec<u8>, Vec<SurfaceId>)>, SurfaceId) {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        let spawn = |name: &str| {
            let surface = PtySurface::spawn(
                sid(name),
                name.into(),
                "/bin/sh",
                &["-c", "sleep 5"],
                80,
                24,
                None,
            )
            .expect("spawn /bin/sh");
            manager.insert_surface(Arc::clone(&surface));
            surface
        };
        let mut layouts = Vec::new();
        let mut workspaces = host.workspaces.lock().unwrap();
        for index in 0..3 {
            let id = if index == 0 {
                host.default_id()
            } else {
                vec![index as u8; 16]
            };
            let panes = [
                spawn(&format!("pane {index}a")),
                spawn(&format!("pane {index}b")),
            ];
            let entry = WorkspaceEntry {
                id: id.clone(),
                name: format!("ws {index}"),
                is_default: index == 0,
                allows_empty: false,
                project_ids: BTreeSet::new(),
                store: LayoutStore::balanced_from_surfaces(&panes),
            };
            workspaces.insert(id.clone(), entry);
            let active = panes.iter().map(|s| s.surface_id.clone()).collect();
            layouts.push((id, active));
        }
        let background = spawn("background tab").surface_id.clone();
        let last = workspaces.get_mut(&layouts[2].0).unwrap();
        let Some(LayoutNode::Split { second, .. }) = &mut last.store.root else {
            panic!("two panes tile into a split");
        };
        let LayoutNode::Pane { tabs, .. } = second.as_mut() else {
            panic!("the second child is a pane");
        };
        tabs.push(background.clone());
        drop(workspaces);
        (host, layouts, background)
    }

    fn cwd_and_busy(
        surfaces: impl IntoIterator<Item = SurfaceId>,
    ) -> Vec<(SurfaceId, &'static str)> {
        let mut reads: Vec<_> = surfaces
            .into_iter()
            .flat_map(|id| [(id.clone(), "cwd"), (id, "busy")])
            .collect();
        reads.sort();
        reads
    }

    /// One pane's change costs what its own workspace holds, not what the
    /// daemon holds.
    #[tokio::test]
    async fn layout_snapshot_reads_only_its_workspace() {
        let (host, layouts, _) = host_with_three_workspaces();
        for (workspace_id, active) in layouts {
            let (reads, _) = metadata_reads(&host, |host| {
                host.layout_snapshot_for(&workspace_id).expect("a layout");
            });
            assert_eq!(reads, cwd_and_busy(active));
        }
    }

    /// The roster reads each pane's active surface once, however many
    /// workspaces there are, and a background tab only for its title.
    #[tokio::test]
    async fn roster_reads_each_active_surface_once() {
        let (host, layouts, background) = host_with_three_workspaces();
        let mut roster = Vec::new();
        let (reads, _) = metadata_reads(&host, |host| roster = host.workspace_roster());
        assert_eq!(
            reads,
            cwd_and_busy(layouts.into_iter().flat_map(|(_, active)| active))
        );

        let last = roster.last().expect("three workspaces");
        let Some(workspace_layout::Node::Split(split)) =
            last.layout.as_ref().and_then(|layout| layout.node.as_ref())
        else {
            panic!("two panes serialize as a split");
        };
        let Some(workspace_layout::Node::Pane(pane)) =
            split.second.as_ref().and_then(|child| child.node.as_ref())
        else {
            panic!("the second child is a pane");
        };
        assert_eq!(pane.tabs[1].surface_id, background);
        assert_eq!(pane.tabs[1].title, "background tab");
    }

    /// A pane and its active tab name the same surface, so they carry one
    /// title even when the surface is retitled while the snapshot reads it.
    #[tokio::test]
    async fn a_retitle_during_a_snapshot_does_not_split_the_pane_and_tab_title() {
        use crate::peer::surface::set_metadata_probe;

        let (host, layouts, _) = host_with_three_workspaces();
        let surfaces = host.pty.list();
        let titles = std::cell::Cell::new(0);
        set_metadata_probe(Some(Box::new(move |surface_id, field| {
            if field == "title" {
                titles.set(titles.get() + 1);
                let surface = surfaces.iter().find(|s| s.surface_id == surface_id);
                surface
                    .expect("a known surface")
                    .set_live_title(format!("title {}", titles.get()));
            }
        })));
        let layout = host.layout_snapshot_for(&layouts[0].0);
        set_metadata_probe(None);

        let Some(workspace_layout::Node::Split(split)) = layout.and_then(|layout| layout.node)
        else {
            panic!("two panes serialize as a split");
        };
        for child in [split.first, split.second] {
            let Some(workspace_layout::Node::Pane(pane)) = child.and_then(|child| child.node)
            else {
                panic!("each child is a pane");
            };
            assert_eq!(pane.title, pane.tabs[0].title);
        }
    }

    /// Reading a surface makes system calls and takes its child lock. Nothing
    /// that needs `workspaces` may wait for that.
    #[tokio::test]
    async fn surface_metadata_is_read_without_the_workspaces_lock() {
        let (host, layouts, _) = host_with_three_workspaces();
        for (workspace_id, _) in &layouts {
            let (reads, unlocked) = metadata_reads(&host, |host| {
                host.layout_snapshot_for(workspace_id);
            });
            assert!(!reads.is_empty() && unlocked, "a layout snapshot");
        }
        let (reads, unlocked) = metadata_reads(&host, |host| {
            host.workspace_roster();
        });
        assert!(!reads.is_empty() && unlocked, "the roster");
    }

    /// A rename holds the persistence lock while it sends the roster, so the
    /// roster build must not take that lock.
    #[test]
    fn rename_with_a_roster_subscriber_sends_the_new_name() {
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        let (tx, mut rx) = mpsc::channel(8);
        let _client = host.clients.register_with_roster_flag(
            tx,
            Arc::new(AtomicU64::new(0)),
            vec![0xE1; 16],
            Arc::new(AtomicBool::new(true)),
            false,
        );
        let (done_tx, done_rx) = std::sync::mpsc::channel();
        let renaming = Arc::clone(&host);
        std::thread::spawn(move || {
            let renamed = renaming.rename_workspace(&renaming.default_id(), "renamed".into());
            let _ = done_tx.send(renamed);
        });
        assert_eq!(done_rx.recv_timeout(Duration::from_secs(5)), Ok(true));
        let Some(Payload::WorkspaceListChanged(roster)) =
            rx.try_recv().ok().and_then(|env| env.payload)
        else {
            panic!("the subscriber must get the roster");
        };
        assert_eq!(roster.workspaces[0].title, "renamed");
    }

    /// Asking which surfaces live looks up no git branch. The app reads
    /// `daemon.status` every 3 s, and the runtime owner check runs every
    /// 500 ms; each asked `PtySurface::info`, which discovers a repository
    /// for a branch neither one uses.
    #[tokio::test]
    async fn liveness_checks_look_up_no_git_branch() {
        use crate::peer::surface::git_branch_lookups;

        let manager = Arc::new(PtyManager::new());
        let surface = PtySurface::spawn(
            sid("live"),
            "shell".into(),
            "/bin/sh",
            &["-c", "sleep 5"],
            80,
            24,
            None,
        )
        .expect("spawn /bin/sh");
        manager.insert_surface(Arc::clone(&surface));
        let host = Arc::new(PeerHost::new(manager));

        let before = git_branch_lookups();
        assert!(host.has_live_attachable_surfaces());
        assert_eq!(host.live_surface_ids().len(), 1);
        assert!(host.live_user_shells().is_empty());
        host.live_user_shell_count();
        host.live_project_surface_count();
        host.live_surfaces_a_stop_ends();
        host.diagnose();
        assert_eq!(
            git_branch_lookups(),
            before,
            "a liveness check must not look up a git branch"
        );

        surface.info();
        assert_eq!(
            git_branch_lookups(),
            before + 1,
            "the counter must see the lookup `info` runs"
        );
    }

    /// Every client gets a layout push while the roster that follows it is
    /// still being built. The push task wakes each client's writer and then
    /// builds the roster; the last writer it woke sits in that worker's LIFO
    /// slot, which no other worker can steal, so without a yield in between
    /// that one client's writer, and the terminal output it carries, waited
    /// out the build.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn layout_push_reaches_every_client_before_the_roster_is_built() {
        const CLIENTS: usize = 10;
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(manager));
        let (arrived_tx, arrived_rx) = std::sync::mpsc::channel::<usize>();
        let mut guards = Vec::new();
        for client in 0..CLIENTS {
            let (tx, mut rx) = mpsc::channel::<Envelope>(64);
            guards.push(host.clients.register_with_roster_flag(
                tx,
                Arc::new(AtomicU64::new(0)),
                vec![client as u8; 16],
                // One subscriber, so the push builds a roster at all.
                Arc::new(AtomicBool::new(client == 0)),
                false,
            ));
            let arrived_tx = arrived_tx.clone();
            tokio::spawn(async move {
                while let Some(env) = rx.recv().await {
                    if matches!(env.payload, Some(Payload::WorkspaceUpdate(_))) {
                        let _ = arrived_tx.send(client);
                    }
                }
            });
        }

        // Hold the roster build open until every client has the layout push,
        // or until the wait below gives up.
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let release_rx = Mutex::new(release_rx);
        *host.roster_build_gate.lock().unwrap() = Some(Arc::new(move || {
            let _ = release_rx.lock().unwrap().recv();
        }));

        host.schedule_layout_push(host.default_id());
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        let mut arrived = HashSet::new();
        while arrived.len() < CLIENTS {
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            match arrived_rx.recv_timeout(left) {
                Ok(client) => {
                    arrived.insert(client);
                }
                Err(_) => break,
            }
        }
        drop(release_tx);

        assert_eq!(
            arrived.len(),
            CLIENTS,
            "a client's writer waited for the roster build"
        );
    }

    /// A window title set by a pane's program reaches connected viewers in
    /// a layout push, without any change to the tree.
    #[tokio::test]
    async fn window_title_change_pushes_the_layout() {
        let manager = Arc::new(PtyManager::new());
        let titled = PtySurface::spawn(
            sid("titled"),
            "shell 3".into(),
            "/bin/sh",
            &[
                "-c",
                "read go; printf '\\033]0;agent at work\\007'; sleep 5",
            ],
            80,
            24,
            None,
        )
        .expect("spawn /bin/sh");
        manager.insert_surface(Arc::clone(&titled));
        let host = Arc::new(PeerHost::new(manager));
        assert!(host.workspace_id_for_surface(&sid("titled")).is_some());
        host.watch_title_changes();
        let (tx, mut rx) = mpsc::channel(64);
        // The sidebar reads the roster push, not the layout push.
        let _client = host.clients.register_with_roster_flag(
            tx,
            Arc::new(AtomicU64::new(0)),
            vec![0xE1; 16],
            Arc::new(AtomicBool::new(true)),
            false,
        );

        titled.write_all(b"\n").expect("release the shell");
        let (mut in_layout, mut in_roster) = (false, false);
        let _ = tokio::time::timeout(Duration::from_secs(5), async {
            while let Some(env) = rx.recv().await {
                match env.payload {
                    Some(Payload::WorkspaceUpdate(WorkspaceUpdate {
                        kind: Some(workspace_update::Kind::WorkspaceLayout(changed)),
                    })) => {
                        in_layout |= format!("{:?}", changed.layout).contains("\"agent at work\"")
                    }
                    Some(Payload::WorkspaceListChanged(roster)) => {
                        in_roster |=
                            format!("{:?}", roster.workspaces).contains("\"agent at work\"")
                    }
                    _ => {}
                }
                if in_layout && in_roster {
                    return;
                }
            }
        })
        .await;
        titled.hangup();
        assert!(
            in_layout,
            "the new title must reach viewers in a layout push"
        );
        assert!(
            in_roster,
            "the new title must reach the sidebar in a roster push"
        );
    }

    /// A surface that the daemon adopted at start can title itself before the
    /// watcher listens. Its later titles must still reach the sidebar.
    #[tokio::test]
    async fn a_title_set_before_the_watcher_starts_does_not_silence_later_ones() {
        let manager = Arc::new(PtyManager::new());
        let early = PtySurface::spawn(
            sid("early"),
            "shell 5".into(),
            "/bin/sh",
            &[
                "-c",
                "printf '\\033]0;early title\\007'; read go; \\
                 printf '\\033]0;later title\\007'; sleep 5",
            ],
            80,
            24,
            None,
        )
        .expect("spawn /bin/sh");
        manager.insert_surface(Arc::clone(&early));
        let host = Arc::new(PeerHost::new(manager));
        let mut titled = false;
        for _ in 0..100 {
            if early.display_title() == "early title" {
                titled = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert!(
            titled,
            "the shell must title itself before the watcher starts"
        );

        host.watch_title_changes();
        let (tx, mut rx) = mpsc::channel(64);
        let _client = host.clients.register_with_roster_flag(
            tx,
            Arc::new(AtomicU64::new(0)),
            vec![0xE2; 16],
            Arc::new(AtomicBool::new(true)),
            false,
        );
        early.write_all(b"\n").expect("release the shell");
        let in_roster = tokio::time::timeout(Duration::from_secs(5), async {
            while let Some(env) = rx.recv().await {
                if let Some(Payload::WorkspaceListChanged(roster)) = env.payload {
                    if format!("{:?}", roster.workspaces).contains("\"later title\"") {
                        return true;
                    }
                }
            }
            false
        })
        .await
        .unwrap_or(false);
        early.hangup();
        assert!(
            in_roster,
            "a title change after the watcher starts must reach the sidebar"
        );
    }

    /// A spinner that retitles ten times a second costs about one push a
    /// second, not one per title.
    #[tokio::test]
    async fn window_title_pushes_are_throttled() {
        let manager = Arc::new(PtyManager::new());
        let spinner = PtySurface::spawn(
            sid("spinner"),
            "shell 4".into(),
            "/bin/sh",
            &[
                "-c",
                "read go; i=0; while [ $i -lt 30 ]; do \\
                 printf '\\033]2;spin %d\\007' $i; i=$((i+1)); sleep 0.1; done; sleep 5",
            ],
            80,
            24,
            None,
        )
        .expect("spawn /bin/sh");
        manager.insert_surface(Arc::clone(&spinner));
        let host = Arc::new(PeerHost::new(manager));
        host.watch_title_changes();
        let (tx, mut rx) = mpsc::channel(256);
        let _client = host
            .clients
            .register(tx, Arc::new(AtomicU64::new(0)), vec![0xE2; 16]);

        spinner.write_all(b"\n").expect("start the spinner");
        let mut pushes = 0;
        let mut last_title_seen = false;
        let window = tokio::time::sleep(Duration::from_millis(4500));
        tokio::pin!(window);
        loop {
            tokio::select! {
                _ = &mut window => break,
                env = rx.recv() => {
                    let Some(env) = env else { break };
                    if let Some(Payload::WorkspaceUpdate(WorkspaceUpdate {
                        kind: Some(workspace_update::Kind::WorkspaceLayout(changed)),
                    })) = env.payload
                    {
                        pushes += 1;
                        last_title_seen |= format!("{:?}", changed.layout).contains("\"spin 29\"");
                    }
                }
            }
        }
        spinner.hangup();
        assert!(last_title_seen, "the last title must still reach viewers");
        assert!(
            (2..=6).contains(&pushes),
            "30 titles over 3 s must cost a few pushes, got {pushes}"
        );
    }

    /// `remove_workspace` on a non-default workspace with live surfaces
    /// must drop every one of them from `pty`, drop their reverse-index
    /// entries, and broadcast a `WorkspaceRemoved` push to every
    /// registered connection.
    #[tokio::test]
    async fn remove_workspace_tears_down_surfaces_and_broadcasts_removal() {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));

        // Second workspace built directly (not via `create_workspace`, which
        // would itself schedule a debounced push and race the assertions
        // below) — the same manual-construction pattern used by
        // `reverse_index_resolves_correct_workspace_across_entries`.
        let ws2_id = sid("second");
        let extra = PtySurface::spawn(sid("extra"), "cat".into(), "/bin/cat", &[], 80, 24, None)
            .expect("spawn /bin/cat");
        manager.insert_surface(extra);
        {
            let mut workspaces = host.workspaces.lock().unwrap();
            let mut store2 = LayoutStore {
                root: None,
                next_split_id: 1,
            };
            store2.seed_first_pane(sid("extra"));
            workspaces.insert(
                ws2_id.clone(),
                WorkspaceEntry {
                    id: ws2_id.clone(),
                    name: "second".into(),
                    is_default: false,
                    allows_empty: false,
                    project_ids: BTreeSet::new(),
                    store: store2,
                },
            );
        }
        host.surface_workspace
            .lock()
            .unwrap()
            .insert(sid("extra"), ws2_id.clone());

        let (tx, mut rx) = mpsc::channel(8);
        let guard = host
            .clients
            .register(tx, Arc::new(AtomicU64::new(0)), vec![0x11; 16]);

        assert_eq!(host.remove_workspace(&ws2_id), Ok(()));

        assert!(
            !manager.list().iter().any(|s| s.surface_id == sid("extra")),
            "the deleted workspace's surface must be torn down from pty"
        );
        assert!(!host
            .surface_workspace
            .lock()
            .unwrap()
            .contains_key(&sid("extra")));
        assert!(!host.workspaces.lock().unwrap().contains_key(&ws2_id));

        let env = rx.recv().await.expect("WorkspaceRemoved broadcast");
        match env.payload {
            Some(Payload::WorkspaceUpdate(WorkspaceUpdate {
                kind:
                    Some(workspace_update::Kind::WorkspaceRemoved(WorkspaceRemoved { workspace_id })),
            })) => assert_eq!(workspace_id, ws2_id),
            other => panic!("expected WorkspaceUpdate.workspace_removed, got {other:?}"),
        }
        drop(guard);
    }

    #[tokio::test]
    async fn an_ensure_after_admission_closes_reports_closing() {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        host.evaluate_surface_admission(|| true);
        let key = format!("{USER_SHELL_KEY_PREFIX}closing");
        assert!(matches!(
            host.ensure_surface(&key, &spec),
            Err(EnsureError::Closing)
        ));
        assert!(matches!(
            host.ensure_surface_with_env(&key, &spec, &[("A".into(), "B".into())]),
            Err(EnsureError::Closing)
        ));
        assert_eq!(host.live_user_shell_count(), 0);
    }

    /// `live_surfaces`, which Settings shows before a restart: each row is
    /// one way a live surface comes to exist here, and a stop ends all of
    /// them, so each must raise the count. The origin count it replaces took
    /// in only Project shells and `local-pane-` ensures; an update that read
    /// that 0 stopped a daemon whose 27 shells came from seeds and splits.
    #[tokio::test]
    async fn every_surface_a_stop_ends_counts_whatever_made_it() {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        use super::super::surface::EnsureRestartPolicy;
        let shell = |restart_policy| SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy,
            kind: SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let declared = |title: &str| SpawnSpec {
            title: title.into(),
            command: "/bin/cat".into(),
            args: Vec::new(),
            cols: 80,
            rows: 24,
            cwd: Some("/tmp".into()),
            kind: SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let seed = surface_id_from_name("boot-seed");
        manager.register_and_spawn(seed.clone(), declared("shell"));
        assert_eq!(
            host.live_surfaces_a_stop_ends(),
            0,
            "a declared shell nobody used is declared again by the next start"
        );

        let durable = host.create_workspace_with_lifetime("durable".into(), true);
        let first = host
            .with_store(&durable, |store| store.surface_ids())
            .and_then(|ids| ids.first().cloned())
            .expect("a durable workspace starts with a pane");
        let mut expected = 0;
        let mut counts = |row: &str, surface: Option<Vec<u8>>| {
            assert!(surface.is_some(), "{row}: no surface was made");
            expected += 1;
            assert_eq!(
                host.live_surfaces_a_stop_ends(),
                expected,
                "{row} did not count"
            );
        };
        counts("durable workspace seed", Some(first.clone()));
        let temporary = host.create_workspace("temporary".into());
        counts(
            "temporary workspace seed",
            host.with_store(&temporary, |store| store.surface_ids().first().cloned())
                .flatten(),
        );
        counts("durable split", host.split_pane(&first, "horizontal", true));
        counts(
            "temporary split",
            host.split_pane(&first, "vertical", false),
        );
        counts("new tab", host.new_tab(&first, &durable, true));
        counts(
            "ensure under the app's user-shell key",
            host.ensure_surface(
                &format!("{USER_SHELL_KEY_PREFIX}one"),
                &shell(EnsureRestartPolicy::Never),
            )
            .ok()
            .map(|outcome| outcome.surface_id),
        );
        counts(
            "ensure under another key",
            host.ensure_surface(
                "workspace-runner",
                &shell(EnsureRestartPolicy::OnDaemonRestart),
            )
            .ok()
            .map(|outcome| outcome.surface_id),
        );
        counts(
            "agent",
            host.ensure_surface("agent-one", &agent_spec("codex"))
                .ok()
                .map(|outcome| outcome.surface_id),
        );
        let live = manager.list().into_iter().filter(|s| s.is_live()).count();
        assert_eq!(
            expected,
            live - 1,
            "every live surface but the unused seed counts"
        );
        assert!(
            host.live_project_surface_count() + host.live_user_shell_count() < expected,
            "the origin count this replaces misses the splits and seeds"
        );

        manager.note_attached(&seed);
        assert_eq!(
            host.live_surfaces_a_stop_ends(),
            expected + 1,
            "a viewer on the seed counts it"
        );
        manager.note_detached(&seed);
        assert_eq!(
            host.live_surfaces_a_stop_ends(),
            expected + 1,
            "a seed a viewer opened and left still counts"
        );

        let typed = surface_id_from_name("typed-seed");
        manager.register_and_spawn(typed.clone(), declared("typed"));
        assert_eq!(
            host.live_surfaces_a_stop_ends(),
            expected + 1,
            "a second unused declared shell is left out too"
        );
        manager
            .list()
            .into_iter()
            .find(|s| s.surface_id == typed)
            .expect("typed seed")
            .note_interactive_input();
        assert_eq!(
            host.live_surfaces_a_stop_ends(),
            expected + 2,
            "a declared shell someone typed into counts without ever a viewer"
        );
    }

    #[tokio::test]
    async fn only_shells_the_user_opened_count_as_user_shells() {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        assert_eq!(host.live_user_shell_count(), 0);
        host.ensure_surface("workspace-runner", &spec)
            .expect("ensure");
        assert_eq!(host.live_user_shell_count(), 0);
        let shell = host
            .ensure_surface(&format!("{USER_SHELL_KEY_PREFIX}one"), &spec)
            .expect("ensure");
        assert_eq!(host.live_user_shell_count(), 1);
        assert!(host.terminate_surface(&shell.surface_id).unwrap());
        assert_eq!(host.live_user_shell_count(), 0);
    }

    #[tokio::test]
    async fn a_user_shell_takes_env_and_a_later_session_reattaches_with_other_env() {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let key = format!("{USER_SHELL_KEY_PREFIX}env");
        let env =
            |workspace: &str| vec![("TERMMESH_WORKSPACE_ID".to_string(), workspace.to_string())];
        let first = host
            .ensure_surface_with_env(&key, &spec, &env("a"))
            .expect("ensure with env");
        let again = host
            .ensure_surface_with_env(&key, &spec, &env("b"))
            .expect("a later session's env is not a conflict");
        assert_eq!(first.pid, again.pid);
        let bare = host
            .ensure_surface(&key, &spec)
            .expect("a shell saved before env was sent reattaches too");
        assert_eq!(first.pid, bare.pid);
        assert!(host.terminate_surface(&first.surface_id).unwrap());
    }

    #[tokio::test]
    async fn a_user_shell_is_listed_and_found_again_by_its_key_alone() {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        let spec = |cwd: &str| SurfaceSpec {
            cwd: cwd.into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let key = format!("{USER_SHELL_KEY_PREFIX}lost");
        let shell = host.ensure_surface(&key, &spec("/tmp")).expect("ensure");
        host.ensure_surface("workspace-runner", &spec("/tmp"))
            .expect("ensure");
        let listed: Vec<String> = host
            .live_user_shells()
            .into_iter()
            .map(|(k, _)| k)
            .collect();
        assert_eq!(listed, vec![key.clone()]);
        let found = host
            .ensure_surface(&key, &spec("/"))
            .expect("the key alone finds the shell");
        assert_eq!(found.pid, shell.pid);
        assert!(host.terminate_surface(&shell.surface_id).unwrap());
        assert!(host.live_user_shells().is_empty());
        assert!(matches!(
            host.ensure_surface("workspace-runner", &spec("/")),
            Err(EnsureError::SpecConflict { .. })
        ));
    }

    /// A restore asks for a user's shell with the command that would reopen
    /// the Claude session it ran. A shell that still runs is handed back as
    /// it is; spawning the command would start a second Claude.
    #[tokio::test]
    async fn a_running_user_shell_is_reused_whatever_command_the_spec_names() {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        let spec = |executable: &str, args: &[&str]| SurfaceSpec {
            cwd: "/tmp".into(),
            executable: executable.into(),
            args: args.iter().map(|arg| arg.to_string()).collect(),
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let key = format!("{USER_SHELL_KEY_PREFIX}resume");
        let shell = host
            .ensure_surface(&key, &spec("/bin/cat", &[]))
            .expect("ensure");
        let again = host
            .ensure_surface(&key, &spec("/bin/sh", &["-c", "exit 7"]))
            .expect("the running shell is found by its key");
        assert_eq!(
            again.disposition,
            super::super::surface::EnsureDisposition::Reused
        );
        assert_eq!(again.pid, shell.pid);
        assert!(again.surface.is_live());
        assert!(host.terminate_surface(&shell.surface_id).unwrap());
    }

    /// The recovery list names what a lost shell runs, so a pane with an
    /// agent in it can be told from an idle prompt.
    #[tokio::test]
    async fn a_listed_user_shell_names_its_foreground_job() {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let key = format!("{USER_SHELL_KEY_PREFIX}busy");
        let shell = host.ensure_surface(&key, &spec).expect("ensure");
        let (_, surface) = host
            .live_user_shells()
            .into_iter()
            .find(|(k, _)| *k == key)
            .expect("listed");
        let mut foreground = None;
        for _ in 0..50 {
            foreground = surface.foreground_command();
            if foreground.is_some() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(foreground.as_deref(), Some("cat"));
        assert!(host.terminate_surface(&shell.surface_id).unwrap());
    }

    #[tokio::test]
    async fn ensured_surface_is_visible_in_workspace_and_termination_cleans_it() {
        let dir = tempfile::tempdir().unwrap();
        let workspace_path = dir.path().join("peer-workspaces.json");
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        host.set_persist_path(workspace_path.clone());
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::OnDaemonRestart,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };

        let created = host
            .ensure_surface("workspace-runner", &spec)
            .expect("ensure");
        let workspace_id = host.default_id();
        assert_eq!(
            host.with_store(&workspace_id, |store| store.surface_ids())
                .unwrap(),
            vec![created.surface_id.clone()]
        );
        assert_eq!(
            host.workspace_id_for_surface(&created.surface_id),
            Some(workspace_id.clone())
        );
        assert!(host.layout_snapshot_for(&workspace_id).is_some());

        assert!(host.terminate_surface(&created.surface_id).unwrap());
        assert!(!host.terminate_surface(&created.surface_id).unwrap());
        assert!(host
            .with_store(&workspace_id, |store| store.surface_ids())
            .unwrap()
            .is_empty());
        assert!(crate::peer::persist::load_ensured_surfaces(
            &crate::peer::persist::ensured_surfaces_path(&workspace_path)
        )
        .is_empty());
    }

    #[tokio::test]
    async fn explicit_termination_removes_an_unensured_last_pane() {
        let manager = Arc::new(PtyManager::new());
        let surface = PtySurface::spawn(sid("plain"), "cat".into(), "/bin/cat", &[], 80, 24, None)
            .expect("spawn /bin/cat");
        manager.insert_surface(surface);
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        let workspace_id = host.default_id();

        assert!(host.terminate_surface(&sid("plain")).unwrap());
        assert!(manager.list().is_empty());
        assert!(host
            .with_store(&workspace_id, |store| store.surface_ids())
            .unwrap()
            .is_empty());
        assert!(!host.terminate_surface(&sid("plain")).unwrap());
    }

    /// An ensured agent spec: `/bin/cat` stands in for the bridge — pipes
    /// only, no PTY, stays alive until stdin closes.
    fn agent_spec(cli: &str) -> SurfaceSpec {
        SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::OnDaemonRestart,
            kind: SurfaceKind::Agent,
            agent_cli: cli.into(),
        }
    }

    /// Every surface id `ListWorkspaces` would put on the wire for this
    /// layout: pane actives, their tabs, both split halves — recursively.
    fn collect_wire_surface_ids(layout: Option<&WorkspaceLayout>, out: &mut Vec<SurfaceId>) {
        let Some(node) = layout.and_then(|l| l.node.as_ref()) else {
            return;
        };
        match node {
            workspace_layout::Node::Pane(pane) => {
                out.push(pane.surface_id.clone());
                out.extend(pane.tabs.iter().map(|t| t.surface_id.clone()));
            }
            workspace_layout::Node::Split(split) => {
                collect_wire_surface_ids(split.first.as_deref(), out);
                collect_wire_surface_ids(split.second.as_deref(), out);
            }
        }
    }

    /// Phase 1 non-exposure contract: an ensured agent surface exists in
    /// the runtime (SurfaceList/attach reach it) but never appears in any
    /// workspace tree — `WorkspacePane` has no surface_type, so a viewer
    /// reading the layout could only open it as a terminal pane.
    #[tokio::test]
    async fn agent_surface_is_ensured_but_never_exposed_in_workspaces() {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));

        let agent = host
            .ensure_surface("agent-hidden", &agent_spec("codex"))
            .expect("ensure agent");
        let terminal_spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::OnDaemonRestart,
            kind: SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let terminal = host
            .ensure_surface("terminal-visible", &terminal_spec)
            .expect("ensure terminal");

        // The runtime knows both…
        assert!(manager
            .list()
            .iter()
            .any(|s| s.surface_id == agent.surface_id));
        // …the workspace tree and reverse index know only the terminal.
        let workspace_id = host.default_id();
        assert_eq!(
            host.with_store(&workspace_id, |store| store.surface_ids())
                .unwrap(),
            vec![terminal.surface_id.clone()]
        );
        assert_eq!(host.workspace_id_for_surface(&agent.surface_id), None);
        assert_eq!(
            host.workspace_id_for_surface(&terminal.surface_id),
            Some(workspace_id)
        );

        // What ListWorkspaces serializes, across every workspace.
        let mut wire_ids = Vec::new();
        for entry in host.list_workspaces() {
            collect_wire_surface_ids(entry.layout.as_ref(), &mut wire_ids);
        }
        assert!(wire_ids.contains(&terminal.surface_id));
        assert!(
            !wire_ids.contains(&agent.surface_id),
            "agent surface leaked into the ListWorkspaces wire"
        );

        assert!(host.terminate_surface(&agent.surface_id).unwrap());
        assert!(host.terminate_surface(&terminal.surface_id).unwrap());
    }

    /// `terminate_surface` on an agent surface: no layout entry exists (by
    /// contract), so the runtime teardown alone must carry the result —
    /// true once, false on repeat, roster and logical persistence cleaned.
    #[tokio::test]
    async fn agent_surface_terminates_cleanly_without_a_layout_entry() {
        let dir = tempfile::tempdir().unwrap();
        let workspace_path = dir.path().join("peer-workspaces.json");
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        host.set_persist_path(workspace_path.clone());

        let created = host
            .ensure_surface("agent-terminate", &agent_spec("codex"))
            .expect("ensure agent");
        assert!(host.terminate_surface(&created.surface_id).unwrap());
        assert!(!host.terminate_surface(&created.surface_id).unwrap());
        assert!(!manager
            .list()
            .iter()
            .any(|s| s.surface_id == created.surface_id));
        assert!(crate::peer::persist::load_ensured_surfaces(
            &crate::peer::persist::ensured_surfaces_path(&workspace_path)
        )
        .is_empty());
    }

    /// An empty workspace is a real durable state. Snapshotting it must not
    /// reseed from unrelated PTY surfaces.
    #[tokio::test]
    async fn empty_default_snapshot_does_not_reseed_from_pty_surfaces() {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        host.workspaces
            .lock()
            .unwrap()
            .get_mut(&host.default_id())
            .expect("default workspace")
            .allows_empty = true;
        let agent = host
            .ensure_surface("agent-reseed", &agent_spec("codex"))
            .expect("ensure agent");

        // Agent-only roster: the reseed finds nothing tileable.
        assert!(host.layout_snapshot().is_none());
        assert_eq!(host.workspace_id_for_surface(&agent.surface_id), None);

        // A PTY appearing later must not repopulate the intentionally empty
        // workspace.
        let base = PtySurface::spawn(sid("base"), "cat".into(), "/bin/cat", &[], 80, 24, None)
            .expect("spawn /bin/cat");
        manager.insert_surface(base);
        assert!(host.layout_snapshot().is_none());
        assert_eq!(host.workspace_id_for_surface(&agent.surface_id), None);

        assert!(host.terminate_surface(&agent.surface_id).unwrap());
        manager.remove(&sid("base"));
    }

    /// Boot tiling (`with_workspaces`) obeys the same contract: a manager
    /// that already holds an agent surface tiles only its PTY surfaces
    /// into the default workspace.
    #[tokio::test]
    async fn boot_tiling_skips_agent_surfaces() {
        let manager = Arc::new(PtyManager::new());
        let agent = manager
            .ensure("agent-boot", &agent_spec("codex"))
            .expect("ensure agent");
        let base = PtySurface::spawn(sid("base"), "cat".into(), "/bin/cat", &[], 80, 24, None)
            .expect("spawn /bin/cat");
        manager.insert_surface(base);

        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        let workspace_id = host.default_id();
        assert_eq!(
            host.with_store(&workspace_id, |store| store.surface_ids())
                .unwrap(),
            vec![sid("base")]
        );
        assert_eq!(host.workspace_id_for_surface(&agent.surface_id), None);

        manager.remove(&agent.surface_id);
        manager.remove(&sid("base"));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn ensure_and_terminate_race_never_leaves_cross_registry_stale_state() {
        let dir = tempfile::tempdir().unwrap();
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(dir.path().join("peer-workspaces.json"));
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::OnDaemonRestart,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };

        // Keep the process count low: this module already has PTY-cap stress
        // tests running in parallel, and macOS returns ENXIO when the test
        // process exhausts its configured PTYs.
        for index in 0..2 {
            let key = format!("host-race-{index}");
            let initial = host.ensure_surface(&key, &spec).expect("initial ensure");
            let surface_id = initial.surface_id.clone();
            let barrier = Arc::new(std::sync::Barrier::new(2));
            let ensuring = {
                let host = Arc::clone(&host);
                let barrier = Arc::clone(&barrier);
                let key = key.clone();
                let spec = spec.clone();
                tokio::task::spawn_blocking(move || {
                    barrier.wait();
                    host.ensure_surface(&key, &spec)
                })
            };
            let terminating = {
                let host = Arc::clone(&host);
                let barrier = Arc::clone(&barrier);
                let surface_id = surface_id.clone();
                tokio::task::spawn_blocking(move || {
                    barrier.wait();
                    host.terminate_surface(&surface_id)
                })
            };
            ensuring.await.expect("ensure join").expect("ensure result");
            terminating
                .await
                .expect("terminate join")
                .expect("terminate result");

            let in_runtime = host.pty.list().iter().any(|surface| {
                surface.surface_id == surface_id && !surface.dead.load(Ordering::Acquire)
            });
            let in_layout = host
                .with_store(&host.default_id(), |store| {
                    store.surface_ids().contains(&surface_id)
                })
                .unwrap();
            let in_index = host
                .surface_workspace
                .lock()
                .unwrap()
                .contains_key(&surface_id);
            assert_eq!(in_runtime, in_layout, "runtime/layout diverged at {index}");
            assert_eq!(in_runtime, in_index, "runtime/index diverged at {index}");
            if in_runtime {
                host.terminate_surface(&surface_id).unwrap();
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    }

    #[tokio::test]
    async fn terminate_save_failure_is_reported_and_leaves_live_layout_intact() {
        let dir = tempfile::tempdir().unwrap();
        let workspace_path = dir.path().join("peer-workspaces.json");
        let ensured_path = crate::peer::persist::ensured_surfaces_path(&workspace_path);
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(workspace_path);
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::OnDaemonRestart,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let created = host
            .ensure_surface("save-failure-runner", &spec)
            .expect("ensure");
        std::fs::remove_file(&ensured_path).unwrap();
        std::fs::create_dir(&ensured_path).unwrap();

        assert!(matches!(
            host.terminate_surface(&created.surface_id),
            Err(EnsureError::Persistence(_))
        ));
        assert!(host
            .pty
            .list()
            .iter()
            .any(|surface| surface.surface_id == created.surface_id
                && !surface.dead.load(Ordering::Acquire)));
        assert!(host
            .with_store(&host.default_id(), |store| {
                store.surface_ids().contains(&created.surface_id)
            })
            .unwrap());

        std::fs::remove_dir(&ensured_path).unwrap();
        assert!(host.terminate_surface(&created.surface_id).unwrap());
        assert!(crate::peer::persist::load_ensured_surfaces(&ensured_path).is_empty());
    }

    /// Builds a host with one manifest whose leader and member surfaces are
    /// live, `created_at_unix_secs` set by the caller. Returns the host and
    /// the leader's surface id.
    async fn host_with_manifest(created_at_unix_secs: u64) -> (Arc<PeerHost>, Vec<u8>, Vec<u8>) {
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let leader = host.ensure_surface("doctor-leader", &spec).unwrap();
        let member = host.ensure_surface("doctor-member", &spec).unwrap();
        let project = peer_proto::v1::Team {
            name: "rca".into(),
            team_uuid: "team-uuid".into(),
            working_directory: "/tmp".into(),
            leader_surface_id: leader.surface_id.clone(),
            project_id: "team:team-uuid".into(),
            created_at_unix_secs,
            members: vec![peer_proto::v1::TeamMember {
                name: "executor".into(),
                agent_instance_id: "instance-1".into(),
                working_directory: "/tmp".into(),
                surface_id: member.surface_id.clone(),
                surface_type: "terminal".into(),
                ..Default::default()
            }],
            ..Default::default()
        };
        host.upsert_project_presentation(&[vec![1; 16]], &project)
            .expect("publish");
        (host, leader.surface_id, member.surface_id)
    }

    fn seconds_since_epoch() -> u64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs()
    }

    /// A manifest whose surfaces are live and were spawned for it is clean —
    /// the doctor must not invent work.
    #[tokio::test]
    async fn diagnose_is_quiet_when_a_manifest_owns_its_surfaces() {
        let (host, _, _) = host_with_manifest(seconds_since_epoch() - 60).await;
        assert_eq!(host.diagnose(), Vec::new());
    }

    /// The manifest names a surface nothing holds. `live_surfaces` already
    /// counts this, but only as a number an operator has to interpret; the
    /// doctor has to say which surface and what to run.
    #[tokio::test]
    async fn diagnose_reports_a_surface_no_live_pane_holds() {
        let (host, leader_id, _) = host_with_manifest(seconds_since_epoch() - 60).await;
        host.terminate_surface(&leader_id).unwrap();

        let findings = host.diagnose();
        assert_eq!(findings.len(), 1, "{findings:#?}");
        assert_eq!(findings[0].code, "surface_missing");
        assert_eq!(findings[0].role, "leader");
        assert_eq!(findings[0].surface_id, hex::encode(&leader_id));
        assert_eq!(
            findings[0].remedy,
            "'tm-agent' 'daemon' 'project-presentations' 'list'"
        );
        assert_eq!(
            findings[0].repair_argv,
            vec!["tm-agent", "daemon", "project-presentations", "list"]
        );
        assert!(findings[0].detail.contains("prune would refuse"));
    }

    #[tokio::test]
    async fn diagnose_offers_applied_prune_when_every_surface_is_dead() {
        let (host, leader_id, member_id) = host_with_manifest(seconds_since_epoch() - 60).await;
        host.terminate_surface(&leader_id).unwrap();
        host.terminate_surface(&member_id).unwrap();

        let findings = host.diagnose();
        assert_eq!(findings.len(), 2, "{findings:#?}");
        assert!(findings
            .iter()
            .all(|finding| finding.repair_argv[4] == "--project-id"));
        assert!(findings
            .iter()
            .all(|finding| { finding.repair_argv.last().map(String::as_str) == Some("--apply") }));
        assert!(findings
            .iter()
            .all(|finding| !finding.detail.contains("prune would refuse")));
    }

    /// The incident this whole command exists for: every referenced surface
    /// resolves, so the manifest reads as healthy, but the leader id was
    /// re-minted over a pane that had been alive since a previous daemon run.
    ///
    /// The surface here spawns at "now" and the record claims to have been
    /// written an hour later, which is the same comparison as a manifest
    /// written days after the pane it inherited.
    #[tokio::test]
    async fn diagnose_reports_a_surface_older_than_the_manifest_claiming_it() {
        let (host, leader_id, _) = host_with_manifest(seconds_since_epoch() + 3600).await;

        // The count an operator would have checked still looks perfect.
        let status = host
            .project_presentation_status("team:team-uuid")
            .expect("record present");
        assert_eq!(status.live_surfaces, status.referenced_surfaces);

        let findings = host.diagnose();
        assert_eq!(
            findings.len(),
            2,
            "leader and member are both inherited: {findings:#?}"
        );
        assert!(findings
            .iter()
            .all(|finding| finding.code == "surface_predates_record"));
        assert!(findings.iter().all(|finding| finding.severity == "warning"));
        assert!(findings
            .iter()
            .all(|finding| !finding.remedy.contains("--apply")));
        assert!(findings
            .iter()
            .all(|finding| finding.detail.contains("different wall clocks")));
        let leader = findings
            .iter()
            .find(|finding| finding.role == "leader")
            .expect("leader finding");
        assert_eq!(leader.surface_id, hex::encode(&leader_id));
        assert_eq!(leader.team_name, "rca");
        assert!(leader.remedy.contains("project-presentations"));
        assert_eq!(
            leader.remedy,
            "'tm-agent' 'daemon' 'project-presentations' 'list'"
        );
        assert_eq!(
            leader.repair_argv,
            vec!["tm-agent", "daemon", "project-presentations", "list"]
        );
    }

    #[test]
    fn repair_command_quotes_one_project_id_and_uses_real_flag() {
        let project_id = "team:it's $(still one); argument";
        let (command, argv) = PeerHostFinding::repair(project_id, true);
        assert_eq!(argv[4], "--project-id");
        assert_eq!(argv[5], project_id);
        assert_eq!(argv[6], "--apply");
        assert!(command.contains("'team:it'\\''s $(still one); argument'"));
        assert!(!command.contains("--project-ids"));
    }

    #[test]
    fn inspect_command_exactly_matches_structured_argv() {
        let (command, argv) = PeerHostFinding::inspect();
        assert_eq!(
            command,
            "'tm-agent' 'daemon' 'project-presentations' 'list'"
        );
        assert_eq!(
            argv,
            vec!["tm-agent", "daemon", "project-presentations", "list"]
        );
    }

    /// A record written before `created_at_unix_secs` existed carries 0. That
    /// is missing data, not evidence of a stolen id, and must not be reported
    /// as one.
    #[tokio::test]
    async fn diagnose_does_not_judge_a_record_with_no_creation_time() {
        let (host, _, _) = host_with_manifest(0).await;
        assert_eq!(host.diagnose(), Vec::new());
    }

    #[tokio::test]
    async fn project_presentation_binds_owner_and_exact_live_surfaces() {
        let dir = tempfile::tempdir().unwrap();
        let workspace_path = dir.path().join("peer-workspaces.json");
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(workspace_path.clone());
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let leader = host.ensure_surface("manifest-leader", &spec).unwrap();
        let member = host.ensure_surface("manifest-member", &spec).unwrap();
        let project = peer_proto::v1::Team {
            name: "demo".into(),
            team_uuid: "team-uuid".into(),
            working_directory: "/tmp".into(),
            leader_surface_id: leader.surface_id.clone(),
            project_id: "team:team-uuid".into(),
            members: vec![peer_proto::v1::TeamMember {
                name: "executor".into(),
                agent_instance_id: "instance-1".into(),
                working_directory: "/tmp".into(),
                surface_id: member.surface_id.clone(),
                surface_type: "terminal".into(),
                ..Default::default()
            }],
            ..Default::default()
        };

        assert_eq!(
            host.upsert_project_presentation(&[vec![1; 16]], &project),
            Ok((1, true))
        );
        assert_eq!(
            host.upsert_project_presentation(&[vec![1; 16]], &project),
            Ok((1, false))
        );
        assert_eq!(
            host.upsert_project_presentation(&[vec![2; 16]], &project),
            Err("not_owner")
        );
        let persisted = crate::peer::persist::load_project_presentations(
            &crate::peer::persist::project_presentations_path(&workspace_path),
        );
        assert_eq!(persisted.len(), 1);
        assert_eq!(persisted[0].revision, 1);

        let mut changed = project.clone();
        changed.name = "renamed".into();
        assert_eq!(
            host.upsert_project_presentation(&[vec![1; 16]], &changed),
            Ok((2, true))
        );

        let mut missing = project;
        missing.members[0].surface_id = vec![9; 16];
        assert_eq!(
            host.upsert_project_presentation(&[vec![1; 16]], &missing),
            Err("member_surface_missing")
        );
        let leader_surface = host
            .pty
            .list()
            .into_iter()
            .find(|surface| surface.surface_id == leader.surface_id)
            .unwrap();
        let member_surface = host
            .pty
            .list()
            .into_iter()
            .find(|surface| surface.surface_id == member.surface_id)
            .unwrap();
        let restarted_manager = Arc::new(PtyManager::new());
        let restarted = Arc::new(PeerHost::new(Arc::clone(&restarted_manager)));
        restarted.set_persist_path(workspace_path.clone());
        restarted_manager.insert_surface(leader_surface);
        restarted_manager.insert_surface(member_surface);
        assert_eq!(
            restarted.upsert_project_presentation(&[vec![1; 16]], &changed),
            Ok((2, true))
        );
        let (tx, mut rx) = mpsc::channel(8);
        let _guard = restarted.clients.register_with_roster_flag(
            tx,
            Arc::new(AtomicU64::new(0)),
            vec![3; 16],
            Arc::new(AtomicBool::new(true)),
            false,
        );
        restarted.terminate_surface(&leader.surface_id).unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                let envelope = rx.recv().await.expect("restored watcher broadcast");
                if matches!(envelope.payload, Some(Payload::WorkspaceListChanged(_))) {
                    break;
                }
            }
        })
        .await
        .expect("restored watcher broadcast timeout");
        let replacement_leader = host.ensure_surface("manifest-leader-v2", &spec).unwrap();
        let mut takeover = changed.clone();
        takeover.leader_surface_id = replacement_leader.surface_id.clone();
        assert_eq!(
            host.upsert_project_presentation(&[vec![2; 16]], &takeover),
            Err("not_owner")
        );
        assert_eq!(
            host.delete_project_presentation(&[vec![2; 16]], "team:team-uuid"),
            Err("not_owner")
        );
        assert_eq!(
            host.upsert_project_presentation(&[vec![2; 16], vec![1; 16]], &takeover),
            Ok((3, true))
        );
        assert_eq!(
            host.delete_project_presentation(&[vec![2; 16], vec![1; 16]], "team:team-uuid"),
            Ok(true)
        );
        assert_eq!(
            host.delete_project_presentation(&[vec![1; 16]], "team:team-uuid"),
            Ok(false)
        );
        assert!(crate::peer::persist::load_project_presentations(
            &crate::peer::persist::project_presentations_path(&workspace_path),
        )
        .is_empty());
        host.terminate_surface(&replacement_leader.surface_id)
            .unwrap();
        host.terminate_surface(&member.surface_id).unwrap();
    }

    /// The gap `prune` leaves open: a leader that died still holds its Project
    /// name, because an implicit prune skips any record whose working
    /// directory exists — and a project folder does not disappear when its
    /// leader does. Reset is the operator saying "take the name anyway", and
    /// it still has to refuse a Project someone is looking at.
    #[tokio::test]
    async fn reset_clears_a_dead_leaders_name_that_prune_keeps_forever() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let workspaces_path = tmp.path().join("peer-workspaces.json");
        let presentations_path = crate::peer::persist::project_presentations_path(&workspaces_path);
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(workspaces_path.clone());
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let foreign_owner = vec![vec![9; 16]];
        let publish = |key: &str, project_id: &str| {
            let leader = host.ensure_surface(key, &spec).unwrap();
            let team = peer_proto::v1::Team {
                name: project_id.to_string(),
                team_uuid: format!("uuid-{project_id}"),
                // Both records point at a directory that exists — that is
                // exactly the shape an implicit prune refuses to touch.
                working_directory: "/tmp".to_string(),
                leader_surface_id: leader.surface_id.clone(),
                project_id: project_id.to_string(),
                ..Default::default()
            };
            assert_eq!(
                host.upsert_project_presentation(&foreign_owner, &team),
                Ok((1, true))
            );
            leader
        };
        let watched = publish("watched-leader", "watched");
        let abandoned = publish("abandoned-leader", "abandoned");
        host.terminate_surface(&abandoned.surface_id).unwrap();
        for _ in 0..50 {
            if !host.live_surface_ids().contains(&abandoned.surface_id) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }

        // Baseline: an implicit prune finds nothing, which is the bug.
        let prune = host.prune_stale_project_presentations(&[], true).unwrap();
        assert!(prune.removed.is_empty());
        assert!(prune
            .skipped
            .iter()
            .any(|skip| skip.project_id == "abandoned" && skip.reason == "directory_present"));

        // Dry run changes nothing on disk.
        let before = std::fs::read(&presentations_path).expect("persisted file");
        let preview = host
            .reset_peer_state(PeerStateResetScope::Projects, false)
            .unwrap();
        assert!(!preview.applied);
        let preview_projects = preview.projects.expect("projects scope reports");
        assert_eq!(
            preview_projects
                .removed
                .iter()
                .map(|status| status.project_id.as_str())
                .collect::<Vec<_>>(),
            vec!["abandoned"]
        );
        assert_eq!(std::fs::read(&presentations_path).unwrap(), before);

        let report = host
            .reset_peer_state(PeerStateResetScope::Projects, true)
            .unwrap();
        assert!(report.applied);
        let projects = report.projects.expect("projects scope reports");
        assert_eq!(
            projects
                .removed
                .iter()
                .map(|status| status.project_id.as_str())
                .collect::<Vec<_>>(),
            vec!["abandoned"]
        );
        // The one still being watched is refused, by liveness and nothing else.
        assert!(projects
            .skipped
            .iter()
            .any(|skip| skip.project_id == "watched" && skip.reason == "live"));
        assert!(projects.backup_path.is_some());

        let surviving: Vec<String> = host
            .project_presentation_statuses()
            .into_iter()
            .map(|status| status.project_id)
            .collect();
        assert_eq!(surviving, vec!["watched".to_string()]);
        // And the removal is durable, not just in memory.
        assert!(
            !String::from_utf8_lossy(&std::fs::read(&presentations_path).unwrap())
                .contains("abandoned")
        );
        drop(watched);
    }

    /// Clearing names must not leave the host without a workspace to resolve
    /// un-namespaced control to, so the default one is reported rather than
    /// removed. Everything else goes — and takes its shells with it, which is
    /// why the dry-run has to say how many first.
    #[tokio::test]
    async fn reset_removes_named_workspaces_but_never_the_default() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let workspaces_path = tmp.path().join("peer-workspaces.json");
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(workspaces_path.clone());
        let default_id = host.default_id();
        let named = host.create_workspace("Project · aic".to_string());
        let also_named = host.create_workspace("newnew".to_string());

        let preview = host
            .reset_peer_state(PeerStateResetScope::Workspaces, false)
            .unwrap();
        assert!(!preview.applied);
        assert!(preview.projects.is_none());
        let previewed: Vec<&str> = preview
            .workspaces_removed
            .iter()
            .map(|entry| entry.name.as_str())
            .collect();
        assert_eq!(previewed, vec!["Project · aic", "newnew"]);
        assert!(preview
            .workspaces_skipped
            .iter()
            .any(|skip| skip.reason == "default"));
        // Nothing removed yet.
        assert_eq!(host.list_workspaces().len(), 3);

        let report = host
            .reset_peer_state(PeerStateResetScope::Workspaces, true)
            .unwrap();
        assert!(report.applied);
        assert_eq!(report.workspaces_removed.len(), 2);
        assert!(report.workspaces_backup_path.is_some());

        let remaining = host.list_workspaces();
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].id, default_id);
        // Durable, and the removed names are gone from the file too.
        let persisted =
            String::from_utf8_lossy(&std::fs::read(&workspaces_path).unwrap()).to_string();
        assert!(!persisted.contains("newnew"));
        assert!(!persisted.contains("Project · aic"));
        drop((named, also_named));
    }

    const PROJECT_OWNER: [u8; 16] = [7; 16];

    fn project_team(project_id: &str, leader_surface_id: &[u8]) -> peer_proto::v1::Team {
        peer_proto::v1::Team {
            name: project_id.to_string(),
            team_uuid: format!("uuid-{project_id}"),
            working_directory: "/tmp".to_string(),
            leader_surface_id: leader_surface_id.to_vec(),
            project_id: project_id.to_string(),
            ..Default::default()
        }
    }

    /// A Project the way the app makes one: a workspace of its own, and the
    /// pane that workspace was seeded with as its leader.
    fn publish_project_in_its_own_workspace(
        host: &Arc<PeerHost>,
        project_id: &str,
    ) -> (Vec<u8>, Vec<u8>) {
        let workspace_id = host.create_workspace(format!("Project · {project_id}"));
        let leader = workspace_surface_ids(host, &workspace_id)
            .pop()
            .expect("the workspace's seed pane");
        assert_eq!(
            host.upsert_project_presentation(
                &[PROJECT_OWNER.to_vec()],
                &project_team(project_id, &leader)
            ),
            Ok((1, true))
        );
        (workspace_id, leader)
    }

    /// What `server::serve` does with the state a stopped daemon left behind.
    /// Read with `load`, not `boot`: `boot` also reads the process
    /// environment, which other tests change.
    fn cold_start(stopped: Arc<PeerHost>, workspaces_path: &Path) -> Arc<PeerHost> {
        for surface in stopped.pty.list() {
            stopped.pty.remove(&surface.surface_id);
        }
        drop(stopped);
        let host = Arc::new(PeerHost::with_workspaces(
            Arc::new(PtyManager::new()),
            crate::peer::persist::load(workspaces_path),
        ));
        host.start_with_persisted_state(workspaces_path.to_path_buf());
        host
    }

    fn workspace_titles(host: &PeerHost) -> Vec<String> {
        host.list_workspaces()
            .into_iter()
            .map(|workspace| workspace.title)
            .collect()
    }

    fn claimed_by(workspaces_path: &Path, title: &str) -> Option<Vec<String>> {
        crate::peer::persist::load(workspaces_path)
            .into_iter()
            .find(|workspace| workspace.name == title)
            .map(|workspace| workspace.project_ids)
    }

    fn removed_titles(entries: &[WorkspaceResetEntry]) -> Vec<&str> {
        entries.iter().map(|entry| entry.name.as_str()).collect()
    }

    /// Seeds are judged by what runs in their foreground, and a developer's
    /// login shell holds it for a moment at every prompt.
    fn plain_shell() -> crate::peer::surface::TestShellCmd {
        crate::peer::surface::TestShellCmd::set("exec /bin/sh")
    }

    /// The shell a workspace was seeded with, once it sits at its prompt.
    async fn seed_at_its_prompt(host: &PeerHost, workspace_id: &[u8]) -> Arc<PtySurface> {
        let seed_id = workspace_surface_ids(host, workspace_id)
            .pop()
            .expect("seed pane");
        let seed = host
            .pty
            .list()
            .into_iter()
            .find(|surface| surface.surface_id == seed_id)
            .expect("seed surface");
        for _ in 0..400 {
            if seed.foreground_workload_active() == Some(false) {
                return seed;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        panic!("the seed shell never reached its prompt");
    }

    async fn wait_until_dead(host: &PeerHost, surface_id: &[u8]) {
        for _ in 0..100 {
            if !host.live_surface_ids().contains(surface_id) {
                return;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
        panic!("the surface outlived its termination");
    }

    /// The manifest names surfaces and no workspace, so a prune that dropped
    /// the record had nothing to find the workspace by. It stayed, and every
    /// boot after that seeded a shell into it: 25 of them on one host by
    /// 2026-12-30, each from a Project that no longer existed.
    #[tokio::test]
    async fn prune_removes_the_workspace_a_stale_project_claimed() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let workspaces_path = tmp.path().join("peer-workspaces.json");
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(workspaces_path.clone());
        let mine = host.create_workspace("mine".to_string());
        let (workspace_id, leader) = publish_project_in_its_own_workspace(&host, "stale");
        assert_eq!(
            claimed_by(&workspaces_path, "Project · stale"),
            Some(vec!["stale".to_string()])
        );
        assert_eq!(claimed_by(&workspaces_path, "mine"), Some(Vec::new()));
        host.terminate_surface(&leader).unwrap();
        wait_until_dead(&host, &leader).await;

        let preview = host
            .prune_stale_project_presentations(&["stale".into()], false)
            .unwrap();
        assert_eq!(
            removed_titles(&preview.workspaces_removed),
            vec!["Project · stale"]
        );
        assert!(workspace_titles(&host).contains(&"Project · stale".to_string()));

        let report = host
            .prune_stale_project_presentations(&["stale".into()], true)
            .unwrap();
        assert!(report.applied);
        assert_eq!(
            report.workspaces_removed,
            vec![WorkspaceResetEntry {
                workspace_id: hex::encode(&workspace_id),
                name: "Project · stale".to_string(),
                surfaces: 0,
            }]
        );
        let titles = workspace_titles(&host);
        assert!(!titles.contains(&"Project · stale".to_string()));
        // A workspace no Project claimed is not the host's to remove.
        assert!(titles.contains(&"mine".to_string()));
        assert_eq!(workspace_surface_ids(&host, &mine).len(), 1);
        assert_eq!(claimed_by(&workspaces_path, "Project · stale"), None);
    }

    /// A cold start loses every pane of the Project and seeds its workspace
    /// with a fresh shell, so by the time the stale record is pruned the
    /// workspace is not empty. That shell is the leak itself, not something
    /// to preserve: nobody has looked at it or typed into it.
    #[tokio::test]
    async fn prune_after_a_cold_start_takes_the_unused_seed_with_the_workspace() {
        let _shell = plain_shell();
        let tmp = tempfile::tempdir().expect("tempdir");
        let workspaces_path = tmp.path().join("peer-workspaces.json");
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(workspaces_path.clone());
        let (workspace_id, _) = publish_project_in_its_own_workspace(&host, "stale");

        let host = cold_start(host, &workspaces_path);
        // Its manifest is still there, so it is seeded as it always was.
        let seed = seed_at_its_prompt(&host, &workspace_id).await;

        let report = host
            .prune_stale_project_presentations(&["stale".into()], true)
            .unwrap();
        assert_eq!(report.removed.len(), 1);
        assert_eq!(
            report.workspaces_removed,
            vec![WorkspaceResetEntry {
                workspace_id: hex::encode(&workspace_id),
                name: "Project · stale".to_string(),
                surfaces: 1,
            }]
        );
        assert!(!workspace_titles(&host).contains(&"Project · stale".to_string()));
        assert!(!host.live_surface_ids().contains(&seed.surface_id));
        assert_eq!(claimed_by(&workspaces_path, "Project · stale"), None);
    }

    /// The other side of the rule above. A viewer on the pane, a viewer that
    /// came and left, a typed line, text sent from the mobile page, or a job
    /// in the foreground each make the shell someone's, and a prune has no
    /// authority over it.
    #[tokio::test]
    async fn a_seed_someone_used_keeps_its_workspace() {
        let _shell = plain_shell();
        let tmp = tempfile::tempdir().expect("tempdir");
        let workspaces_path = tmp.path().join("peer-workspaces.json");
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(workspaces_path.clone());
        let (watched_ws, _) = publish_project_in_its_own_workspace(&host, "watched");
        let (left_ws, _) = publish_project_in_its_own_workspace(&host, "left");
        let (typed_ws, _) = publish_project_in_its_own_workspace(&host, "typed");
        let (busy_ws, _) = publish_project_in_its_own_workspace(&host, "busy");
        let (sent_ws, _) = publish_project_in_its_own_workspace(&host, "sent");

        let host = cold_start(host, &workspaces_path);
        let watched = seed_at_its_prompt(&host, &watched_ws).await;
        let left = seed_at_its_prompt(&host, &left_ws).await;
        let typed = seed_at_its_prompt(&host, &typed_ws).await;
        let busy = seed_at_its_prompt(&host, &busy_ws).await;
        let sent = seed_at_its_prompt(&host, &sent_ws).await;
        host.pty.note_attached(&watched.surface_id);
        host.pty.note_attached(&left.surface_id);
        host.pty.note_detached(&left.surface_id);
        typed.note_interactive_input();
        sent.note_sent_input();
        busy.write_all(b"sleep 60\n").expect("start a job");
        for _ in 0..400 {
            if busy.foreground_workload_active() == Some(true) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert_eq!(busy.foreground_workload_active(), Some(true));

        let ids: Vec<String> = ["watched", "left", "typed", "busy", "sent"]
            .into_iter()
            .map(String::from)
            .collect();
        let report = host.prune_stale_project_presentations(&ids, true).unwrap();
        assert_eq!(report.removed.len(), 5);
        assert_eq!(report.workspaces_removed, Vec::new());
        assert_eq!(host.reclaim_orphaned_project_workspaces(), Vec::new());
        let titles = workspace_titles(&host);
        for project_id in &ids {
            assert!(titles.contains(&format!("Project · {project_id}")));
        }
        let live = host.live_surface_ids();
        for seed in [&watched, &left, &typed, &busy, &sent] {
            assert!(live.contains(&seed.surface_id));
        }
    }

    /// The owner's delete leaves the workspace to the owner: a viewer that
    /// holds the id inspects it right after and reads a missing workspace as a
    /// failed deletion. A viewer that holds no id never comes back for it, and
    /// the next start is where the host stops bringing it back.
    #[tokio::test]
    async fn a_start_does_not_seed_a_workspace_whose_project_is_gone() {
        let _shell = plain_shell();
        let tmp = tempfile::tempdir().expect("tempdir");
        let workspaces_path = tmp.path().join("peer-workspaces.json");
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(workspaces_path.clone());
        let mine = host.create_workspace("mine".to_string());
        let (_, leader) = publish_project_in_its_own_workspace(&host, "gone");
        let (kept_ws, _) = publish_project_in_its_own_workspace(&host, "kept");

        let released = host
            .delete_project_presentation_with_released(&[PROJECT_OWNER.to_vec()], "gone")
            .unwrap();
        assert_eq!(released, Some(vec![leader]));
        assert!(workspace_titles(&host).contains(&"Project · gone".to_string()));

        let host = cold_start(host, &workspaces_path);
        let titles = workspace_titles(&host);
        assert!(!titles.contains(&"Project · gone".to_string()));
        assert_eq!(claimed_by(&workspaces_path, "Project · gone"), None);
        // One whose manifest is still there, and one a person made, are
        // seeded exactly as before.
        assert_eq!(workspace_surface_ids(&host, &kept_ws).len(), 1);
        assert_eq!(workspace_surface_ids(&host, &mine).len(), 1);
        assert_eq!(
            claimed_by(&workspaces_path, "Project · kept"),
            Some(vec!["kept".to_string()])
        );
        // The default workspace, `mine` and `Project · kept`: one shell each.
        assert_eq!(host.pty.list().len(), 3);
    }

    /// An image that takes over from a running one adopts its layout, so a
    /// workspace seeded by an earlier cold start arrives with that shell in
    /// it. The start has to judge it by the same rule as a prune, or the
    /// workspace survives every upgrade until the machine reboots.
    #[tokio::test]
    async fn a_start_reclaims_a_claimed_workspace_that_holds_only_an_unused_seed() {
        let _shell = plain_shell();
        let tmp = tempfile::tempdir().expect("tempdir");
        let workspaces_path = tmp.path().join("peer-workspaces.json");
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(workspaces_path.clone());
        let (workspace_id, _) = publish_project_in_its_own_workspace(&host, "gone");

        let host = cold_start(host, &workspaces_path);
        let seed = seed_at_its_prompt(&host, &workspace_id).await;
        host.delete_project_presentation_with_released(&[PROJECT_OWNER.to_vec()], "gone")
            .unwrap();
        assert!(workspace_titles(&host).contains(&"Project · gone".to_string()));

        let reclaimed = host.reclaim_orphaned_project_workspaces();
        assert_eq!(removed_titles(&reclaimed), vec!["Project · gone"]);
        assert_eq!(reclaimed[0].surfaces, 1);
        assert!(!workspace_titles(&host).contains(&"Project · gone".to_string()));
        assert!(!host.live_surface_ids().contains(&seed.surface_id));
    }

    /// A Project published by a daemon that did not record claims gets one the
    /// next time its owner publishes. The app starts a publication after each
    /// host refresh, and the manifest it sends then is unchanged.
    #[tokio::test]
    async fn republishing_an_unchanged_manifest_claims_its_workspace() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let workspaces_path = tmp.path().join("peer-workspaces.json");
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(workspaces_path.clone());
        let (workspace_id, leader) = publish_project_in_its_own_workspace(&host, "older");
        host.workspaces
            .lock()
            .unwrap()
            .get_mut(&workspace_id)
            .unwrap()
            .project_ids
            .clear();
        host.persist_workspaces();
        assert_eq!(
            claimed_by(&workspaces_path, "Project · older"),
            Some(Vec::new())
        );

        assert_eq!(
            host.upsert_project_presentation(
                &[PROJECT_OWNER.to_vec()],
                &project_team("older", &leader)
            ),
            Ok((1, false))
        );
        assert_eq!(
            claimed_by(&workspaces_path, "Project · older"),
            Some(vec!["older".to_string()])
        );
    }

    /// A leader placed in a workspace that already holds someone else's pane
    /// did not get that workspace made for it. Claiming it would hand the
    /// host a workspace a person arranged.
    #[tokio::test]
    async fn a_workspace_with_a_pane_the_manifest_does_not_name_is_not_claimed() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let workspaces_path = tmp.path().join("peer-workspaces.json");
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(workspaces_path.clone());
        let mine = host.create_workspace("mine".to_string());
        let leader = workspace_surface_ids(&host, &mine).pop().unwrap();
        host.apply_control(WorkspaceControl {
            kind: Some(workspace_control::Kind::SplitPane(
                peer_proto::v1::SplitPaneRequest {
                    pane_id: leader.clone(),
                    orientation: "horizontal".into(),
                },
            )),
        });
        assert_eq!(workspace_surface_ids(&host, &mine).len(), 2);

        assert_eq!(
            host.upsert_project_presentation(
                &[PROJECT_OWNER.to_vec()],
                &project_team("guest", &leader)
            ),
            Ok((1, true))
        );
        assert_eq!(claimed_by(&workspaces_path, "mine"), Some(Vec::new()));

        let report = host
            .force_prune_project_presentations(&["guest".into()], true)
            .unwrap();
        assert_eq!(report.removed.len(), 1);
        assert_eq!(report.workspaces_removed, Vec::new());
        assert!(workspace_titles(&host).contains(&"mine".to_string()));
    }

    /// Two Projects can end up claiming one workspace. It goes with the last
    /// of them, and a pane the survivor names is never weighed as unused.
    #[tokio::test]
    async fn a_workspace_two_projects_claimed_goes_with_the_last_one() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let workspaces_path = tmp.path().join("peer-workspaces.json");
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(workspaces_path.clone());
        let (workspace_id, leader) = publish_project_in_its_own_workspace(&host, "first");
        assert_eq!(
            host.upsert_project_presentation(
                &[PROJECT_OWNER.to_vec()],
                &project_team("second", &leader)
            ),
            Ok((1, true))
        );
        assert_eq!(
            claimed_by(&workspaces_path, "Project · first"),
            Some(vec!["first".to_string(), "second".to_string()])
        );

        let report = host
            .force_prune_project_presentations(&["first".into()], true)
            .unwrap();
        assert_eq!(report.workspaces_removed, Vec::new());
        assert_eq!(workspace_surface_ids(&host, &workspace_id), vec![leader]);

        let report = host
            .force_prune_project_presentations(&["second".into()], true)
            .unwrap();
        assert_eq!(
            removed_titles(&report.workspaces_removed),
            vec!["Project · first"]
        );
        assert!(!workspace_titles(&host).contains(&"Project · first".to_string()));
    }

    /// `all` has to finish the job in one call. A manifest whose leader lives
    /// in a named workspace is live until that workspace goes, so pruning
    /// manifests first skipped it as `live`, killed the leader moments later,
    /// and handed back a report claiming success while the name it was asked
    /// to clear was still held. Removing workspaces first means the prune
    /// reads the surface set this same call already emptied.
    #[tokio::test]
    async fn all_scope_clears_a_manifest_whose_leader_dies_with_its_workspace() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let workspaces_path = tmp.path().join("peer-workspaces.json");
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        host.set_persist_path(workspaces_path.clone());

        // Named workspace built directly, holding the leader surface — the
        // same manual-construction pattern as
        // `remove_workspace_tears_down_surfaces_and_broadcasts_removal`,
        // because `ensure_surface` always lands in the default workspace.
        let leader = sid("aic-leader");
        let surface =
            PtySurface::spawn(leader.clone(), "cat".into(), "/bin/cat", &[], 80, 24, None)
                .expect("spawn /bin/cat");
        manager.insert_surface(surface);
        let named_id = sid("aic-workspace");
        {
            let mut workspaces = host.workspaces.lock().unwrap();
            let mut store = LayoutStore {
                root: None,
                next_split_id: 1,
            };
            store.seed_first_pane(leader.clone());
            workspaces.insert(
                named_id.clone(),
                WorkspaceEntry {
                    id: named_id.clone(),
                    name: "Project · aic".into(),
                    is_default: false,
                    allows_empty: false,
                    project_ids: BTreeSet::new(),
                    store,
                },
            );
        }
        host.surface_workspace
            .lock()
            .unwrap()
            .insert(leader.clone(), named_id.clone());

        let team = peer_proto::v1::Team {
            name: "aic".to_string(),
            team_uuid: "uuid-aic".to_string(),
            // The directory exists, so an ordinary prune would never take it.
            working_directory: "/tmp".to_string(),
            leader_surface_id: leader.clone(),
            project_id: "aic".to_string(),
            ..Default::default()
        };
        assert_eq!(
            host.upsert_project_presentation(&[vec![9; 16]], &team),
            Ok((1, true))
        );

        // The dry-run has to name the shells the apply will kill, or the
        // surface count is a field nothing ever exercises.
        let preview = host
            .reset_peer_state(PeerStateResetScope::All, false)
            .unwrap();
        let previewed = preview
            .workspaces_removed
            .iter()
            .find(|entry| entry.name == "Project · aic")
            .expect("named workspace previewed");
        assert_eq!(previewed.surfaces, 1, "dry-run must warn about the shell");
        // Before the workspace goes, the manifest is genuinely live.
        assert!(preview
            .projects
            .expect("projects scope reports")
            .skipped
            .iter()
            .any(|skip| skip.project_id == "aic" && skip.reason == "live"));

        let report = host
            .reset_peer_state(PeerStateResetScope::All, true)
            .unwrap();
        assert!(report.applied);
        assert_eq!(report.workspaces_removed.len(), 1);
        // One call, both halves: the workspace went and the name came free.
        let projects = report.projects.expect("projects scope reports");
        assert_eq!(
            projects
                .removed
                .iter()
                .map(|status| status.project_id.as_str())
                .collect::<Vec<_>>(),
            vec!["aic"],
            "the manifest must not survive the call that killed its leader"
        );
        assert!(host.project_presentation_statuses().is_empty());
    }

    /// `all` is the two scopes together, not a third behaviour.
    #[test]
    fn reset_scope_parses_exactly_the_three_documented_values() {
        assert_eq!(
            PeerStateResetScope::parse("projects"),
            Some(PeerStateResetScope::Projects)
        );
        assert_eq!(
            PeerStateResetScope::parse("workspaces"),
            Some(PeerStateResetScope::Workspaces)
        );
        assert_eq!(
            PeerStateResetScope::parse("all"),
            Some(PeerStateResetScope::All)
        );
        assert_eq!(PeerStateResetScope::parse("everything"), None);
        assert_eq!(PeerStateResetScope::parse(""), None);
    }

    /// A removed manifest holds its panes' last durable reference, and a
    /// declared surface has no death watcher on purpose — its dead pane stays
    /// in the tree and revives on the next attach. Leaving them behind after a
    /// prune strands panes nothing can revive or reach, so the prune retires
    /// exactly what no remaining manifest names, as the owner delete does.
    #[tokio::test]
    async fn prune_retires_the_panes_its_records_were_the_last_to_name() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(tmp.path().join("peer-workspaces.json"));
        let workspace_count = host.list_workspaces().len();
        // The leader must die the way a real one does — its own process
        // exiting — not through terminate_surface, which is the explicit
        // destructive verb and removes the pane itself. A declared surface
        // that merely exits keeps its dead pane, which is the state that
        // strands it once its manifest is gone.
        // It has to outlive its own spawn — ensure_surface refuses a command
        // that is already gone — and then exit by itself.
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/sh".into(),
            args: vec!["-c".into(), "sleep 0.3".into()],
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let foreign_owner = vec![vec![9; 16]];
        let publish = |project_id: &str, leader: &[u8]| {
            let team = peer_proto::v1::Team {
                name: project_id.to_string(),
                team_uuid: format!("uuid-{project_id}"),
                working_directory: "/tmp".to_string(),
                leader_surface_id: leader.to_vec(),
                project_id: project_id.to_string(),
                ..Default::default()
            };
            host.upsert_project_presentation(&foreign_owner, &team)
                .expect("publish");
        };

        let solo = host.ensure_surface("solo", &spec).unwrap().surface_id;
        let shared = host.ensure_surface("shared", &spec).unwrap().surface_id;
        publish("solo", &solo);
        publish("goner", &shared);
        publish("keeper", &shared);
        for _ in 0..100 {
            let live = host.live_surface_ids();
            if !live.contains(&solo) && !live.contains(&shared) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
        // The precondition the fix is about: both panes are dead and still
        // registered. Without this the prune would have nothing to strand and
        // the assertions below would pass for the wrong reason.
        let registered: Vec<Vec<u8>> = host
            .pty
            .list()
            .into_iter()
            .map(|s| s.surface_id.clone())
            .collect();
        assert!(registered.contains(&solo) && registered.contains(&shared));
        assert!(host.live_surface_ids().is_empty());

        let report = host
            .prune_stale_project_presentations(&["solo".into(), "goner".into()], true)
            .unwrap();

        assert!(report.applied);
        assert_eq!(
            report.terminated_surfaces, 1,
            "only the pane nothing else names may be retired"
        );
        let registered: Vec<Vec<u8>> = host
            .pty
            .list()
            .into_iter()
            .map(|s| s.surface_id.clone())
            .collect();
        assert!(
            !registered.contains(&solo),
            "an unreferenced pane must not be left behind"
        );
        assert!(
            registered.contains(&shared),
            "a pane another manifest names must stay"
        );
        assert_eq!(host.project_presentations().len(), 1);
        assert_eq!(host.project_presentations()[0].project_id, "keeper");
        assert_eq!(host.list_workspaces().len(), workspace_count);
        host.terminate_surface(&shared).ok();
    }

    /// The implicit removal must not take a pane that came back to life.
    ///
    /// The callers decide to retire a surface because no manifest names it,
    /// and between that decision and this call there is a manifest write and
    /// a file save. A peer attach reaching `get_or_respawn` in that window
    /// revives the surface, and the lifecycle lock the callers hold does not
    /// exclude it — that path takes the PtyManager's own reservation, an
    /// unrelated mutex. Only a re-check under the reservation can refuse.
    #[tokio::test]
    async fn an_implicit_retirement_refuses_a_surface_that_came_back_to_life() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(tmp.path().join("peer-workspaces.json"));
        // A declared surface, not an ensured one. Only a declared surface
        // keeps a respawn spec, so only it can be revived by an attach — an
        // ensured surface has no spec and `get_or_respawn` answers None for
        // it. That is the real reach of this race, and a manifest may name
        // either kind.
        let surface = super::super::surface::surface_id_from_name("revived").to_vec();
        host.pty.register_and_spawn(
            surface.clone(),
            super::super::surface::SpawnSpec {
                title: "revived".into(),
                command: "/bin/sh".into(),
                args: vec!["-c".into(), "sleep 0.3".into()],
                cols: 80,
                rows: 24,
                cwd: Some("/tmp".into()),
                kind: super::super::surface::SurfaceKind::Pty,
                agent_cli: String::new(),
            },
        );
        for _ in 0..100 {
            if !host.live_surface_ids().contains(&surface) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
        assert!(
            !host.live_surface_ids().contains(&surface),
            "the leader must have exited"
        );
        assert!(
            host.pty.list().iter().any(|s| s.surface_id == surface),
            "a declared surface keeps its dead pane"
        );

        // The window: an attach revives the dead pane after the caller judged
        // it dead and before the retirement lands.
        assert!(
            host.pty.get_or_respawn(&surface).is_some(),
            "attach revives it"
        );
        assert!(host.live_surface_ids().contains(&surface));

        let retired = host.retire_surface_locked(&surface).expect("retire");

        assert!(
            !retired,
            "a revived pane must survive an implicit retirement"
        );
        assert!(
            host.pty.list().iter().any(|s| s.surface_id == surface),
            "the pane must still be registered"
        );
        assert!(host.live_surface_ids().contains(&surface));

        // Explicit termination is a different verb and stays unconditional.
        assert!(host.terminate_surface(&surface).expect("terminate"));
        assert!(!host.pty.list().iter().any(|s| s.surface_id == surface));
    }

    /// The same guard at the layer that owns it: a caller cannot get this
    /// right from outside, because the respawn it races takes only this lock.
    #[tokio::test]
    async fn terminate_if_dead_refuses_a_live_surface_and_takes_a_dead_one() {
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/sh".into(),
            args: vec!["-c".into(), "sleep 0.3".into()],
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let surface_id = host
            .ensure_surface("live-one", &spec)
            .expect("surface")
            .surface_id;

        assert!(host.live_surface_ids().contains(&surface_id));
        assert!(
            !host.pty.terminate_if_dead(&surface_id).expect("refuse"),
            "a live surface must not be retired"
        );
        assert!(host.pty.list().iter().any(|s| s.surface_id == surface_id));

        for _ in 0..100 {
            if !host.live_surface_ids().contains(&surface_id) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
        assert!(
            host.pty.terminate_if_dead(&surface_id).expect("retire"),
            "a dead surface is what this is for"
        );
        assert!(!host.pty.list().iter().any(|s| s.surface_id == surface_id));
    }

    /// The counter must never hand a project id a number it has already used.
    ///
    /// Reclaiming an entry when its record is deleted looks like tidy
    /// housekeeping and would restart the count at zero, which is exactly the
    /// state a republished manifest was indistinguishable in before this
    /// existed. This holds that door shut.
    #[tokio::test]
    async fn a_project_id_never_reuses_an_instance_it_has_already_held() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(tmp.path().join("peer-workspaces.json"));
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let owner = vec![vec![9; 16]];
        let publish = |key: &str| {
            let leader = host.ensure_surface(key, &spec).expect("surface").surface_id;
            host.upsert_project_presentation(
                &owner,
                &peer_proto::v1::Team {
                    name: "x".into(),
                    team_uuid: "uuid-x".into(),
                    working_directory: "/tmp".into(),
                    leader_surface_id: leader.clone(),
                    project_id: "x".into(),
                    ..Default::default()
                },
            )
            .expect("publish");
            leader
        };

        let first = publish("one");
        let first_instance = host
            .project_presentation_status("x")
            .expect("status")
            .instance;
        host.delete_project_presentation(&owner, "x")
            .expect("delete");
        let second = publish("two");
        let second_instance = host
            .project_presentation_status("x")
            .expect("status")
            .instance;

        assert_eq!(
            host.project_presentation_status("x")
                .expect("status")
                .revision,
            1,
            "the premise: the revision restarts, which is why the count exists"
        );
        assert!(
            second_instance > first_instance,
            "a republished manifest reused instance {first_instance}"
        );
        host.terminate_surface(&first).ok();
        host.terminate_surface(&second).ok();
    }

    /// The repair path's expectation is checked where the record leaves the
    /// map, not only by its caller: a manifest replaced between the two is
    /// refused rather than removed unseen.
    #[tokio::test]
    async fn an_expecting_prune_refuses_an_instance_it_was_not_promised() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(tmp.path().join("peer-workspaces.json"));
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let owner = vec![vec![9; 16]];
        let leader = host.ensure_surface("x", &spec).unwrap().surface_id;
        host.upsert_project_presentation(
            &owner,
            &peer_proto::v1::Team {
                name: "x".into(),
                team_uuid: "uuid-x".into(),
                working_directory: "/tmp".into(),
                leader_surface_id: leader.clone(),
                project_id: "x".into(),
                ..Default::default()
            },
        )
        .expect("publish");
        host.terminate_surface(&leader).unwrap();
        for _ in 0..50 {
            if !host.live_surface_ids().contains(&leader) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
        let instance = host
            .project_presentation_status("x")
            .expect("status")
            .instance;

        let stale = host
            .prune_stale_project_presentations_expecting(
                &["x".into()],
                true,
                Some(("x", instance + 1)),
            )
            .unwrap();
        assert!(!stale.applied);
        assert!(stale.skipped.iter().any(|s| s.reason == "record_changed"));
        assert_eq!(host.project_presentations().len(), 1);

        let matching = host
            .prune_stale_project_presentations_expecting(&["x".into()], true, Some(("x", instance)))
            .unwrap();
        assert!(matching.applied);
        assert!(host.project_presentations().is_empty());
    }

    #[tokio::test]
    async fn force_prune_stops_native_descendants_and_preserves_shared_surfaces() {
        let tmp = tempfile::tempdir().unwrap();
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        let workspace_path = tmp.path().join("peer-workspaces.json");
        host.set_persist_path(workspace_path.clone());
        let manifest_path = crate::peer::persist::project_presentations_path(&workspace_path);
        let child_pid_path = tmp.path().join("child.pid");
        let mut spec = agent_spec("codex");
        spec.executable = "/bin/sh".into();
        spec.args = vec![
            "-c".into(),
            format!(
                "trap '' HUP TERM; sleep 30 & echo $! > {}; wait",
                tm_agent_bridge::location::shell_quote(&child_pid_path.display().to_string())
            ),
        ];
        let leader = host
            .ensure_surface("forced-leader", &spec)
            .unwrap()
            .surface_id;
        let member = host
            .ensure_surface("forced-member", &agent_spec("claude"))
            .unwrap()
            .surface_id;
        let shared = host
            .ensure_surface("shared-member", &agent_spec("codex"))
            .unwrap()
            .surface_id;
        let owner = vec![vec![9; 16]];
        for (id, surface, members) in [
            (
                "target",
                leader.clone(),
                vec![
                    peer_proto::v1::TeamMember {
                        name: "worker".into(),
                        agent_instance_id: "worker".into(),
                        cli: "claude".into(),
                        surface_type: "agent".into(),
                        surface_id: member.clone(),
                        ..Default::default()
                    },
                    peer_proto::v1::TeamMember {
                        name: "shared".into(),
                        agent_instance_id: "shared".into(),
                        cli: "codex".into(),
                        surface_type: "agent".into(),
                        surface_id: shared.clone(),
                        ..Default::default()
                    },
                ],
            ),
            ("keeper", shared.clone(), vec![]),
        ] {
            host.upsert_project_presentation(
                &owner,
                &peer_proto::v1::Team {
                    name: id.into(),
                    team_uuid: format!("uuid-{id}"),
                    project_id: id.into(),
                    working_directory: tmp.path().display().to_string(),
                    leader_surface_id: surface,
                    members,
                    ..Default::default()
                },
            )
            .unwrap();
        }
        // `echo $! > file` creates the file before it writes the pid, so a
        // file that exists can still be empty; wait for a pid that parses.
        let child_pid: libc::pid_t = tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                if let Some(pid) = std::fs::read_to_string(&child_pid_path)
                    .ok()
                    .and_then(|text| text.trim().parse().ok())
                {
                    break pid;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        let before = std::fs::read(&manifest_path).unwrap();
        let preview = host.force_prune_project_presentations(&[], false).unwrap();
        assert!(preview.forced && !preview.applied);
        assert_eq!(preview.removed.len(), 2);
        assert!(preview.skipped.is_empty());
        assert_eq!(preview.terminated_surfaces, 0);
        assert_eq!(std::fs::read(&manifest_path).unwrap(), before);
        assert_eq!(host.live_surface_ids().len(), 3);

        let report = host
            .force_prune_project_presentations(&["target".into()], true)
            .unwrap();
        assert!(report.applied && report.forced);
        assert!(report.skipped.is_empty());
        assert_eq!(report.terminated_surfaces, 2);
        assert_eq!(std::fs::read(report.backup_path.unwrap()).unwrap(), before);
        assert!(host.project_presentation_status("target").is_none());
        assert!(host.project_presentation_status("keeper").is_some());
        assert_eq!(host.live_surface_ids(), HashSet::from([shared.clone()]));
        let gone = tokio::time::timeout(Duration::from_secs(3), async {
            while unsafe { libc::kill(child_pid, 0) } == 0 {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await;
        if gone.is_err() {
            unsafe {
                libc::kill(child_pid, libc::SIGKILL);
            }
        }
        assert!(
            gone.is_ok(),
            "force prune left a native CLI descendant alive"
        );
        assert!(tmp.path().is_dir());
        let rest = host.force_prune_project_presentations(&[], true).unwrap();
        assert_eq!(rest.terminated_surfaces, 1);
        assert!(host.project_presentations().is_empty());
        assert!(host.live_surface_ids().is_empty());
    }

    #[tokio::test]
    async fn force_prune_restores_the_record_when_surface_persistence_fails() {
        let tmp = tempfile::tempdir().unwrap();
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        host.set_persist_path(tmp.path().join("peer-workspaces.json"));
        let surface = host
            .ensure_surface("retryable", &agent_spec("claude"))
            .unwrap()
            .surface_id;
        host.upsert_project_presentation(
            &[vec![9; 16]],
            &peer_proto::v1::Team {
                name: "retryable".into(),
                team_uuid: "retryable".into(),
                project_id: "retryable".into(),
                working_directory: tmp.path().display().to_string(),
                leader_surface_id: surface.clone(),
                ..Default::default()
            },
        )
        .unwrap();
        let blocked_path = tmp.path().join("blocked");
        std::fs::create_dir(&blocked_path).unwrap();
        manager.set_ensured_persist_path(blocked_path);
        let report = host.force_prune_project_presentations(&[], true).unwrap();
        assert!(report.removed.is_empty());
        assert_eq!(report.skipped[0].reason, "surface_termination_failed");
        assert!(host.project_presentation_status("retryable").is_some());
        assert!(host.live_surface_ids().contains(&surface));
        manager.set_ensured_persist_path(tmp.path().join("ensured-retry.json"));
        let retry = host.force_prune_project_presentations(&[], true).unwrap();
        assert!(retry.skipped.is_empty());
        assert_eq!(retry.removed.len(), 1);
        assert!(host.live_surface_ids().is_empty());
    }

    /// Operator prune for issue #389: records another installation owns
    /// cannot be deleted over the protocol, so the host must be able to drop
    /// them itself — but only when nothing is live, never touching
    /// workspaces, and always leaving a recoverable backup behind.
    #[tokio::test]
    async fn prune_removes_only_dead_records_with_backup_and_keeps_live_ones() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let workspaces_path = tmp.path().join("peer-workspaces.json");
        let presentations_path = crate::peer::persist::project_presentations_path(&workspaces_path);
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        host.set_persist_path(workspaces_path.clone());
        let workspace_count = host.list_workspaces().len();
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        // Owned by a peer id this host never sees again: the protocol path
        // would answer not_owner for every one of these.
        let foreign_owner = vec![vec![9; 16]];
        let publish = |key: &str, project_id: &str, dir: &str| {
            let leader = host.ensure_surface(key, &spec).unwrap();
            let team = peer_proto::v1::Team {
                name: project_id.to_string(),
                team_uuid: format!("uuid-{project_id}"),
                working_directory: dir.to_string(),
                leader_surface_id: leader.surface_id.clone(),
                project_id: project_id.to_string(),
                ..Default::default()
            };
            assert_eq!(
                host.upsert_project_presentation(&foreign_owner, &team),
                Ok((1, true))
            );
            leader
        };
        let gone_dir = tmp.path().join("gone").display().to_string();
        let live = publish("live-leader", "live", "/tmp");
        let dead_missing = publish("dead-missing-leader", "dead-missing", &gone_dir);
        let dead_present = publish("dead-present-leader", "dead-present", "/tmp");
        for surface in [&dead_missing, &dead_present] {
            host.terminate_surface(&surface.surface_id).unwrap();
        }
        // Termination marks the surface dead asynchronously; wait for the
        // registry to stop advertising both before judging staleness.
        for _ in 0..50 {
            let live_ids = host.live_surface_ids();
            if !live_ids.contains(&dead_missing.surface_id)
                && !live_ids.contains(&dead_present.surface_id)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
        let statuses = host.project_presentation_statuses();
        let status = |id: &str| {
            statuses
                .iter()
                .find(|s| s.project_id == id)
                .cloned()
                .unwrap()
        };
        assert_eq!(
            (
                status("live").live_surfaces,
                status("live").directory_present
            ),
            (1, true)
        );
        assert_eq!(
            (
                status("dead-missing").live_surfaces,
                status("dead-missing").directory_present
            ),
            (0, false)
        );
        assert_eq!(
            (
                status("dead-present").live_surfaces,
                status("dead-present").directory_present
            ),
            (0, true)
        );

        // Dry run: reports the one implicit candidate, writes nothing.
        let before = std::fs::read(&presentations_path).expect("persisted file");
        let report = host.prune_stale_project_presentations(&[], false).unwrap();
        assert!(!report.applied);
        assert_eq!(
            report
                .removed
                .iter()
                .map(|s| s.project_id.as_str())
                .collect::<Vec<_>>(),
            vec!["dead-missing"]
        );
        assert!(report
            .skipped
            .iter()
            .any(|s| s.project_id == "live" && s.reason == "live"));
        assert!(report
            .skipped
            .iter()
            .any(|s| s.project_id == "dead-present" && s.reason == "directory_present"));
        assert_eq!(std::fs::read(&presentations_path).unwrap(), before);
        assert_eq!(host.project_presentations().len(), 3);

        // Explicit ids never remove a live record, and unknown ids are reported.
        let report = host
            .prune_stale_project_presentations(&["live".into(), "nope".into()], true)
            .unwrap();
        assert!(!report.applied);
        assert!(report.removed.is_empty());
        assert!(report
            .skipped
            .iter()
            .any(|s| s.project_id == "live" && s.reason == "live"));
        assert!(report
            .skipped
            .iter()
            .any(|s| s.project_id == "nope" && s.reason == "not_found"));
        assert_eq!(host.project_presentations().len(), 3);

        // Applied implicit prune: backup first, then only dead-missing goes.
        let report = host.prune_stale_project_presentations(&[], true).unwrap();
        assert!(report.applied);
        let backup = report.backup_path.clone().expect("backup written");
        assert_eq!(std::fs::read(&backup).unwrap(), before);
        assert_eq!(
            report
                .removed
                .iter()
                .map(|s| s.project_id.as_str())
                .collect::<Vec<_>>(),
            vec!["dead-missing"]
        );
        let remaining: Vec<String> =
            crate::peer::persist::load_project_presentations(&presentations_path)
                .into_iter()
                .map(|r| r.project_id)
                .collect();
        assert_eq!(remaining.len(), 2);
        assert!(remaining.contains(&"live".to_string()));
        assert!(remaining.contains(&"dead-present".to_string()));

        // Explicit prune of a dead record whose directory still exists.
        let report = host
            .prune_stale_project_presentations(&["dead-present".into()], true)
            .unwrap();
        assert!(report.applied);
        assert_eq!(host.project_presentations().len(), 1);
        assert_eq!(host.project_presentations()[0].project_id, "live");

        // Workspaces and the live leader are untouched throughout.
        assert_eq!(host.list_workspaces().len(), workspace_count);
        assert!(host.live_surface_ids().contains(&live.surface_id));
        host.terminate_surface(&live.surface_id).unwrap();
    }

    /// The F2 shape, deterministically: a caller that read the manifest
    /// before deleting it reaps the wrong surfaces once a replace lands in
    /// between. Here the read is taken first, the replace commits, and the
    /// delete must still report only what it removed — so a caller has no
    /// reason to keep a snapshot of its own, and `connection.rs` keeps none.
    #[tokio::test]
    async fn delete_releases_the_removed_record_not_an_earlier_read() {
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let leader = host.ensure_surface("stale-leader", &spec).unwrap();
        let first_member = host.ensure_surface("stale-member-first", &spec).unwrap();
        let next_member = host.ensure_surface("stale-member-next", &spec).unwrap();
        let owner = vec![vec![6; 16]];
        let project = |member_surface_id: &[u8]| peer_proto::v1::Team {
            name: "stale".into(),
            team_uuid: "uuid-stale".into(),
            working_directory: "/tmp".into(),
            leader_surface_id: leader.surface_id.clone(),
            project_id: "team:uuid-stale".into(),
            members: vec![peer_proto::v1::TeamMember {
                name: "worker".into(),
                agent_instance_id: "worker-instance".into(),
                working_directory: "/tmp".into(),
                surface_id: member_surface_id.to_vec(),
                surface_type: "terminal".into(),
                ..Default::default()
            }],
            ..Default::default()
        };
        assert_eq!(
            host.upsert_project_presentation(&owner, &project(&first_member.surface_id)),
            Ok((1, true))
        );
        // What the old caller would have carried into the delete.
        let stale_read: Vec<Vec<u8>> = host
            .project_presentations()
            .iter()
            .find(|record| record.project_id == "team:uuid-stale")
            .map(PeerHost::presentation_surface_ids)
            .expect("published manifest");
        assert_eq!(
            host.upsert_project_presentation(&owner, &project(&next_member.surface_id)),
            Ok((2, true))
        );

        let released = host
            .delete_project_presentation_with_released(&owner, "team:uuid-stale")
            .expect("delete accepted");
        assert_eq!(
            released,
            Some(vec![
                leader.surface_id.clone(),
                next_member.surface_id.clone()
            ]),
            "the delete must release the record it removed"
        );
        assert_ne!(
            released,
            Some(stale_read),
            "a pre-delete read is exactly what must not decide the reap"
        );
        assert_eq!(
            host.delete_project_presentation_with_released(&owner, "team:uuid-stale"),
            Ok(None),
            "a second delete removes nothing and so releases nothing"
        );

        host.terminate_surface(&leader.surface_id).unwrap();
        host.terminate_surface(&first_member.surface_id).unwrap();
        host.terminate_surface(&next_member.surface_id).unwrap();
    }

    #[tokio::test]
    async fn upgrade_inventory_counts_only_live_manifest_surfaces() {
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let default_shell = host.ensure_surface("unmanaged-shell", &spec).unwrap();
        assert_eq!(host.live_project_surface_count(), 0);

        let leader = host.ensure_surface("project-leader", &spec).unwrap();
        let team = peer_proto::v1::Team {
            name: "project".into(),
            team_uuid: "uuid-project".into(),
            working_directory: "/tmp".into(),
            leader_surface_id: leader.surface_id.clone(),
            project_id: "team:uuid-project".into(),
            ..Default::default()
        };
        host.upsert_project_presentation(&[vec![7; 16]], &team)
            .unwrap();
        assert_eq!(host.live_project_surface_count(), 1);

        host.terminate_surface(&leader.surface_id).unwrap();
        assert_eq!(host.live_project_surface_count(), 0);
        host.terminate_surface(&default_shell.surface_id).unwrap();
    }

    /// A delete releases the surfaces of the record it removed — never the
    /// ones an earlier read happened to see.
    ///
    /// Reading the manifest and then deleting it is two steps, and a replace
    /// fits between them: the delete takes the NEW record while the caller
    /// reaps the OLD one's surfaces, which both strands the pane that truly
    /// lost its last reference and aims the reap at a pane the owner just
    /// published. Both operations serialize on the persistence lock, so only
    /// two end states exist and each one pins its own release set exactly.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn concurrent_replace_and_delete_release_only_the_removed_record() {
        let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: super::super::surface::EnsureRestartPolicy::Never,
            kind: super::super::surface::SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let leader = host.ensure_surface("race-leader", &spec).unwrap();
        let first_member = host.ensure_surface("race-member-first", &spec).unwrap();
        let next_member = host.ensure_surface("race-member-next", &spec).unwrap();
        let owner = vec![vec![5; 16]];
        let project = |member_surface_id: &[u8]| peer_proto::v1::Team {
            name: "race".into(),
            team_uuid: "uuid-race".into(),
            working_directory: "/tmp".into(),
            leader_surface_id: leader.surface_id.clone(),
            project_id: "team:uuid-race".into(),
            members: vec![peer_proto::v1::TeamMember {
                name: "worker".into(),
                agent_instance_id: "worker-instance".into(),
                working_directory: "/tmp".into(),
                surface_id: member_surface_id.to_vec(),
                surface_type: "terminal".into(),
                ..Default::default()
            }],
            ..Default::default()
        };
        let before = project(&first_member.surface_id);
        let after = project(&next_member.surface_id);
        assert_eq!(
            host.upsert_project_presentation(&owner, &before),
            Ok((1, true))
        );

        let barrier = Arc::new(std::sync::Barrier::new(2));
        let deleting = {
            let host = Arc::clone(&host);
            let owner = owner.clone();
            let barrier = Arc::clone(&barrier);
            tokio::task::spawn_blocking(move || {
                barrier.wait();
                host.delete_project_presentation_with_released(&owner, "team:uuid-race")
            })
        };
        let replacing = {
            let host = Arc::clone(&host);
            let owner = owner.clone();
            let barrier = Arc::clone(&barrier);
            tokio::task::spawn_blocking(move || {
                barrier.wait();
                host.upsert_project_presentation(&owner, &after)
            })
        };
        let released = deleting.await.unwrap().expect("delete accepted");
        let replace_result = replacing.await.unwrap();

        let released_before = Some(vec![
            leader.surface_id.clone(),
            first_member.surface_id.clone(),
        ]);
        let released_after = Some(vec![
            leader.surface_id.clone(),
            next_member.surface_id.clone(),
        ]);
        let remaining = host.project_presentations();
        assert!(remaining.is_empty());
        if replace_result.is_ok() {
            // The replace landed first and the delete removed that exact
            // replacement. Its surfaces were retired atomically.
            assert_eq!(
                released, released_after,
                "the delete must release the record it actually removed"
            );
        } else {
            // The delete landed first and retired the shared leader. The
            // waiting replace must refuse to publish a dead surface.
            assert_eq!(replace_result, Err("leader_surface_missing"));
            assert_eq!(
                released, released_before,
                "the delete must release only the record it removed"
            );
        }

        host.terminate_surface(&leader.surface_id).unwrap();
        host.terminate_surface(&first_member.surface_id).unwrap();
        host.terminate_surface(&next_member.surface_id).unwrap();
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn concurrent_delete_and_new_presentation_never_publish_a_dead_surface() {
        let manager = Arc::new(PtyManager::new());
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        let leader = host
            .ensure_surface(
                "delete-upsert-shared-leader",
                &SurfaceSpec {
                    cwd: "/tmp".into(),
                    executable: "/bin/cat".into(),
                    args: Vec::new(),
                    restart_policy: super::super::surface::EnsureRestartPolicy::Never,
                    kind: super::super::surface::SurfaceKind::Pty,
                    agent_cli: String::new(),
                },
            )
            .unwrap();
        let owner = vec![vec![0x5A; 16]];
        let project = |project_id: &str| peer_proto::v1::Team {
            name: project_id.into(),
            team_uuid: format!("uuid-{project_id}"),
            working_directory: "/tmp".into(),
            leader_surface_id: leader.surface_id.clone(),
            project_id: format!("team:{project_id}"),
            ..Default::default()
        };
        assert_eq!(
            host.upsert_project_presentation(&owner, &project("before")),
            Ok((1, true))
        );
        let barrier = Arc::new(std::sync::Barrier::new(2));
        let deleting = {
            let host = Arc::clone(&host);
            let owner = owner.clone();
            let barrier = Arc::clone(&barrier);
            tokio::task::spawn_blocking(move || {
                barrier.wait();
                host.delete_project_presentation_with_released(&owner, "team:before")
            })
        };
        let publishing = {
            let host = Arc::clone(&host);
            let owner = owner.clone();
            let after = project("after");
            let barrier = Arc::clone(&barrier);
            tokio::task::spawn_blocking(move || {
                barrier.wait();
                host.upsert_project_presentation(&owner, &after)
            })
        };
        deleting.await.unwrap().unwrap();
        let publish_result = publishing.await.unwrap();
        let after_exists = host
            .project_presentations()
            .iter()
            .any(|record| record.project_id == "team:after");
        let leader_live = manager
            .list()
            .iter()
            .any(|surface| surface.surface_id == leader.surface_id);
        assert_eq!(
            after_exists, leader_live,
            "a published Project must never retain a deleted surface"
        );
        if after_exists {
            assert!(publish_result.is_ok());
            host.delete_project_presentation_with_released(&owner, "team:after")
                .unwrap();
        } else {
            assert_eq!(publish_result, Err("leader_surface_missing"));
        }
    }

    #[test]
    fn concurrent_workspace_mutations_persist_latest_complete_snapshot() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("peer-workspaces.json");
        let entries: Vec<_> = (0..16)
            .map(|index| PersistedWorkspace {
                id: sid(&format!("workspace-{index}")),
                name: format!("before-{index}"),
                is_default: index == 0,
                project_ids: Vec::new(),
            })
            .collect();
        let host = Arc::new(PeerHost::with_workspaces(
            Arc::new(PtyManager::new()),
            entries.clone(),
        ));
        host.set_persist_path(path.clone());
        let barrier = Arc::new(std::sync::Barrier::new(entries.len()));
        let workers: Vec<_> = entries
            .iter()
            .enumerate()
            .map(|(index, entry)| {
                let host = Arc::clone(&host);
                let barrier = Arc::clone(&barrier);
                let id = entry.id.clone();
                std::thread::spawn(move || {
                    barrier.wait();
                    assert!(host.rename_workspace(&id, format!("after-{index}")));
                })
            })
            .collect();
        for worker in workers {
            worker.join().unwrap();
        }

        let persisted = crate::peer::persist::load(&path);
        assert_eq!(persisted.len(), entries.len());
        for index in 0..entries.len() {
            let id = &entries[index].id;
            assert_eq!(
                persisted.iter().find(|entry| &entry.id == id).unwrap().name,
                format!("after-{index}")
            );
        }
    }

    /// A daemon image that takes over from another finds every pane where
    /// the other had it: which workspace, which split, which tab is in
    /// front, where the divider sits. None of that is on disk.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn an_adopted_host_keeps_each_workspace_layout() {
        let manager = Arc::new(PtyManager::new());
        for name in ["hand-a", "hand-b", "hand-c", "hand-d"] {
            let surface = PtySurface::spawn(sid(name), name.into(), "/bin/cat", &[], 80, 24, None)
                .expect("spawn");
            manager.insert_surface(surface);
        }
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        let default_id = host.default_id();
        let second_id = surface_id_from_name("hand-second");
        {
            let mut workspaces = host.workspaces.lock().unwrap();
            let mut first = LayoutStore {
                root: None,
                next_split_id: 1,
            };
            first.seed_first_pane(sid("hand-a"));
            first
                .split_pane(&sid("hand-a"), Orientation::Vertical, sid("hand-b"))
                .unwrap();
            first.add_tab(&sid("hand-b"), sid("hand-c")).unwrap();
            first.activate_tab(&sid("hand-b"), &sid("hand-c")).unwrap();
            let split = first.next_split_id - 1;
            first.set_divider(&split_id_bytes(split), 0.3).unwrap();
            workspaces.get_mut(&default_id).unwrap().store = first;
            let mut second = LayoutStore {
                root: None,
                next_split_id: 1,
            };
            second.seed_first_pane(sid("hand-d"));
            workspaces.insert(
                second_id.clone(),
                WorkspaceEntry {
                    id: second_id.clone(),
                    name: "second".into(),
                    is_default: false,
                    allows_empty: true,
                    project_ids: BTreeSet::new(),
                    store: second,
                },
            );
        }
        let describe = |host: &PeerHost| {
            let workspaces = host.workspaces.lock().unwrap();
            let mut out: Vec<String> = workspaces
                .values()
                .map(|entry| {
                    format!(
                        "{} default={} empty_ok={} next={} {:?}",
                        entry.name,
                        entry.is_default,
                        entry.allows_empty,
                        entry.store.next_split_id,
                        entry.store.root
                    )
                })
                .collect();
            out.sort();
            out
        };
        let before = describe(&host);
        assert!(before[1].contains("divider: 0.3"), "{before:?}");
        // What the old image holds in memory only: which panes it watches
        // for their shell's exit, and how often each manifest changed.
        host.ephemeral_watched.lock().unwrap().insert(sid("hand-d"));
        host.bump_presentation_instance("hand-project");
        host.bump_presentation_instance("hand-project");

        if crate::peer::surface::engine_refuses_handoff() {
            assert_eq!(
                host.park_for_handoff().await.err(),
                Some(crate::peer::surface::HandoffRefusal::Vt100Screen)
            );
            return;
        }
        let mut handoff = host.park_for_handoff().await.expect("handoff");
        // A pane whose surface the next image does not get.
        let lost = sid("hand-lost");
        for workspace in &mut handoff.workspaces {
            if let Some(crate::peer::handoff::NodeHandoff::Pane { tabs, .. }) = &mut workspace.root
            {
                tabs.push(lost.clone());
            }
        }
        let handoff =
            crate::peer::handoff::decode(&crate::peer::handoff::encode(&handoff)).expect("decode");
        // As after an exec: the old image is gone and no destructor ran.
        drop(manager);
        std::mem::forget(host);

        let manager = Arc::new(PtyManager::adopt(handoff.manager));
        let entries = vec![
            PersistedWorkspace {
                id: default_id.clone(),
                name: DAEMON_WORKSPACE.into(),
                is_default: true,
                project_ids: Vec::new(),
            },
            PersistedWorkspace {
                id: second_id.clone(),
                name: "second".into(),
                is_default: false,
                project_ids: Vec::new(),
            },
        ];
        let adopted = Arc::new(PeerHost::with_workspaces(Arc::clone(&manager), entries));
        adopted.adopt_layout(
            handoff.workspaces,
            handoff.ephemeral_counter,
            handoff.watched,
            handoff.presentation_instances,
        );

        assert_eq!(describe(&adopted), before);
        assert_eq!(
            adopted.workspace_id_for_surface(&sid("hand-c")),
            Some(default_id)
        );
        assert_eq!(
            adopted.workspace_id_for_surface(&sid("hand-d")),
            Some(second_id)
        );
        assert_eq!(adopted.workspace_id_for_surface(&lost), None);
        assert_eq!(
            *adopted.ephemeral_watched.lock().unwrap(),
            HashSet::from([sid("hand-d")]),
            "the same panes are watched, and no others"
        );
        assert_eq!(adopted.presentation_instance("hand-project"), 2);
        for name in ["hand-a", "hand-b", "hand-c", "hand-d"] {
            assert!(manager.remove(&sid(name)));
        }
    }

    /// A handoff that stops halfway opens the host to new surfaces again.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_handoff_abandoned_halfway_reopens_the_host() {
        let manager = Arc::new(PtyManager::new());
        let surface = PtySurface::spawn(
            sid("abandoned"),
            "abandoned".into(),
            "/bin/cat",
            &[],
            80,
            24,
            None,
        )
        .expect("spawn");
        manager.insert_surface(surface);
        let host = PeerHost::new(manager);
        let mut abandoned = false;
        for _ in 0..50 {
            // Polled once and dropped at its first wait. A zero timeout can run
            // to the next millisecond, long enough for the reader to park.
            tokio::select! {
                biased;
                _ = host.park_for_handoff() => host.resume_after_handoff(),
                _ = std::future::ready(()) => abandoned = true,
            }
            assert!(!host.surface_admission.lock().unwrap().closed);
            if abandoned {
                return;
            }
        }
        panic!("every handoff finished in one poll");
    }

    /// A watched pane whose shell exits while the daemon is being replaced
    /// leaves the tree in the new image, as it would have in the old one.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_watched_pane_that_exits_during_a_handoff_leaves_the_tree() {
        let manager = Arc::new(PtyManager::new());
        for name in ["exit-keep", "exit-gone"] {
            let surface = PtySurface::spawn(sid(name), name.into(), "/bin/cat", &[], 80, 24, None)
                .expect("spawn");
            manager.insert_surface(surface);
        }
        let host = Arc::new(PeerHost::new(Arc::clone(&manager)));
        let default_id = host.default_id();
        {
            let mut workspaces = host.workspaces.lock().unwrap();
            let mut store = LayoutStore {
                root: None,
                next_split_id: 1,
            };
            store.seed_first_pane(sid("exit-keep"));
            store
                .split_pane(&sid("exit-keep"), Orientation::Vertical, sid("exit-gone"))
                .unwrap();
            workspaces.get_mut(&default_id).unwrap().store = store;
        }
        host.ephemeral_watched
            .lock()
            .unwrap()
            .insert(sid("exit-gone"));
        let gone_pid = manager
            .list()
            .into_iter()
            .find(|surface| surface.surface_id == sid("exit-gone"))
            .expect("exit-gone")
            .pid();

        if crate::peer::surface::engine_refuses_handoff() {
            assert_eq!(
                host.park_for_handoff().await.err(),
                Some(crate::peer::surface::HandoffRefusal::Vt100Screen)
            );
            return;
        }
        let handoff = host.park_for_handoff().await.expect("handoff");
        let handoff =
            crate::peer::handoff::decode(&crate::peer::handoff::encode(&handoff)).expect("decode");
        drop(manager);
        std::mem::forget(host);
        // The shell exits between the old image stopping its readers and the
        // new one starting them.
        assert_eq!(unsafe { libc::kill(gone_pid, libc::SIGKILL) }, 0);
        // Let the kill land, so the new image finds the shell already gone.
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;

        let manager = Arc::new(PtyManager::adopt(handoff.manager));
        let adopted = Arc::new(PeerHost::with_workspaces(
            Arc::clone(&manager),
            vec![PersistedWorkspace {
                id: default_id.clone(),
                name: DAEMON_WORKSPACE.into(),
                is_default: true,
                project_ids: Vec::new(),
            }],
        ));
        adopted.adopt_layout(
            handoff.workspaces,
            handoff.ephemeral_counter,
            handoff.watched,
            handoff.presentation_instances,
        );

        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while adopted
            .workspace_id_for_surface(&sid("exit-gone"))
            .is_some()
        {
            assert!(
                std::time::Instant::now() < deadline,
                "the exited pane is still in the tree"
            );
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            adopted.workspace_id_for_surface(&sid("exit-keep")),
            Some(default_id)
        );
        assert!(manager.remove(&sid("exit-keep")));
    }
}
