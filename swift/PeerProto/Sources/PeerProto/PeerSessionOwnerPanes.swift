import Foundation

/// A Mac host lists its daemon-owned panes with `session_owner_surface_id`
/// set. Only a client that advertised
/// `PeerCapability.workspaceSessionOwnerPanesV1` can attach them: any other
/// client would attach the app `surface_id` on the app socket and fail. For
/// those clients the host sends the roster without such leaves, which is
/// what every host sent before the field existed.
public enum PeerSessionOwnerPanes {
    /// `layout` without session-owner leaves, splits folded the way the host
    /// folds a side with nothing attachable. Nil when nothing is left.
    public static func stripped(
        _ layout: Termmesh_Peer_V1_WorkspaceLayout
    ) -> Termmesh_Peer_V1_WorkspaceLayout? {
        switch layout.node {
        case .pane(let pane)?:
            guard let kept = stripped(pane) else { return nil }
            var result = Termmesh_Peer_V1_WorkspaceLayout()
            result.pane = kept
            return result
        case .split(let split)?:
            let first = split.hasFirst ? stripped(split.first) : nil
            let second = split.hasSecond ? stripped(split.second) : nil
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

    /// `workspaces` as a client without the capability may see them. A
    /// workspace whose every leaf is session-owned is left out, as the host
    /// leaves out a workspace with no attachable pane.
    public static func stripped(
        _ workspaces: [Termmesh_Peer_V1_Workspace]
    ) -> [Termmesh_Peer_V1_Workspace] {
        workspaces.compactMap { workspace in
            guard workspace.hasLayout else { return workspace }
            guard let layout = stripped(workspace.layout) else { return nil }
            var kept = workspace
            kept.layout = layout
            return kept
        }
    }

    private static func stripped(
        _ pane: Termmesh_Peer_V1_WorkspacePane
    ) -> Termmesh_Peer_V1_WorkspacePane? {
        // A host without the field dropped the whole pane when its active
        // tab was left out, and each other such tab on its own.
        guard pane.sessionOwnerSurfaceID.isEmpty else { return nil }
        var kept = pane
        kept.tabs = pane.tabs.filter { $0.sessionOwnerSurfaceID.isEmpty }
        return kept
    }
}
