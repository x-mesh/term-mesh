import Foundation

/// Leaves a host lists only to clients that can attach them. Each kind is
/// sent without its leaves to any other client, which is what every host sent
/// before the kind existed.
enum PeerRosterLeaves {
    /// `layout` keeping only leaves `keeps` accepts, splits folded the way the
    /// host folds a side with nothing attachable. Nil when nothing is left.
    static func stripped(
        _ layout: Termmesh_Peer_V1_WorkspaceLayout,
        keeping keeps: (Termmesh_Peer_V1_PaneTab) -> Bool
    ) -> Termmesh_Peer_V1_WorkspaceLayout? {
        switch layout.node {
        case .pane(let pane)?:
            guard let kept = stripped(pane, keeping: keeps) else { return nil }
            var result = Termmesh_Peer_V1_WorkspaceLayout()
            result.pane = kept
            return result
        case .split(let split)?:
            let first = split.hasFirst ? stripped(split.first, keeping: keeps) : nil
            let second = split.hasSecond ? stripped(split.second, keeping: keeps) : nil
            switch (first, second) {
            case (nil, nil):
                return nil
            case (let only?, nil), (nil, let only?):
                return only
            case (let first?, let second?):
                var kept = split
                kept.first = first
                kept.second = second
                var result = Termmesh_Peer_V1_WorkspaceLayout()
                result.split = kept
                return result
            }
        case nil:
            return layout
        }
    }

    /// A workspace whose every leaf is dropped is left out, as the host leaves
    /// out a workspace with no attachable pane.
    static func stripped(
        _ workspaces: [Termmesh_Peer_V1_Workspace],
        keeping keeps: (Termmesh_Peer_V1_PaneTab) -> Bool
    ) -> [Termmesh_Peer_V1_Workspace] {
        workspaces.compactMap { workspace in
            guard workspace.hasLayout else { return workspace }
            guard let layout = stripped(workspace.layout, keeping: keeps) else { return nil }
            var kept = workspace
            kept.layout = layout
            return kept
        }
    }

    private static func stripped(
        _ pane: Termmesh_Peer_V1_WorkspacePane,
        keeping keeps: (Termmesh_Peer_V1_PaneTab) -> Bool
    ) -> Termmesh_Peer_V1_WorkspacePane? {
        // A host without the field dropped the whole pane when its active
        // tab was left out, and each other such tab on its own.
        guard keeps(activeTab(of: pane)) else { return nil }
        var kept = pane
        kept.tabs = pane.tabs.filter(keeps)
        return kept
    }

    private static func activeTab(of pane: Termmesh_Peer_V1_WorkspacePane) -> Termmesh_Peer_V1_PaneTab {
        var tab = Termmesh_Peer_V1_PaneTab()
        tab.surfaceID = pane.surfaceID
        tab.title = pane.title
        tab.sessionOwnerSurfaceID = pane.sessionOwnerSurfaceID
        if pane.hasOrigin { tab.origin = pane.origin }
        return tab
    }
}

/// A Mac host lists its daemon-owned panes with `session_owner_surface_id`
/// set. Only a client that advertised
/// `PeerCapability.workspaceSessionOwnerPanesV1` can attach them: any other
/// client would attach the app `surface_id` on the app socket and fail.
public enum PeerSessionOwnerPanes {
    public static func stripped(
        _ layout: Termmesh_Peer_V1_WorkspaceLayout
    ) -> Termmesh_Peer_V1_WorkspaceLayout? {
        PeerRosterLeaves.stripped(layout, keeping: { $0.sessionOwnerSurfaceID.isEmpty })
    }

    public static func stripped(
        _ workspaces: [Termmesh_Peer_V1_Workspace]
    ) -> [Termmesh_Peer_V1_Workspace] {
        PeerRosterLeaves.stripped(workspaces, keeping: { $0.sessionOwnerSurfaceID.isEmpty })
    }
}

/// A host lists its relay panes with `origin` set. Only a client that
/// advertised `PeerCapability.paneOriginV1` resolves them on their owner: any
/// other client would attach this host's `surface_id`, which this host
/// refuses because it does not re-export relayed bytes.
public enum PeerPaneOrigins {
    public static func stripped(
        _ layout: Termmesh_Peer_V1_WorkspaceLayout
    ) -> Termmesh_Peer_V1_WorkspaceLayout? {
        PeerRosterLeaves.stripped(layout, keeping: { !$0.hasOrigin })
    }

    public static func stripped(
        _ workspaces: [Termmesh_Peer_V1_Workspace]
    ) -> [Termmesh_Peer_V1_Workspace] {
        PeerRosterLeaves.stripped(workspaces, keeping: { !$0.hasOrigin })
    }
}
