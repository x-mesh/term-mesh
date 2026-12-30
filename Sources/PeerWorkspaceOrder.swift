import SwiftUI

/// The order of a host's workspaces in this Mac's sidebar. The host keeps its
/// own order: another viewer of the same host may want a different one.
enum PeerWorkspaceOrder {
    /// Workspaces by host window. Windows keep the host's order; workspaces in
    /// a window follow `saved`, and those it does not name come last.
    static func groups(
        _ workspaces: [WorkspaceSummary],
        saved: [Data]
    ) -> [(windowID: Data, windowTitle: String, items: [WorkspaceSummary])] {
        let ranks = Dictionary(saved.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        func rank(_ workspace: WorkspaceSummary) -> Int { ranks[workspace.id] ?? saved.count }
        return groupWorkspacesByWindow(workspaces, windowID: { $0.windowID }, windowTitle: { $0.windowTitle })
            .map { group in
                let items = group.items.enumerated()
                    .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
                    .map(\.element)
                return (group.windowID, group.windowTitle, items)
            }
    }

    /// `ids` with `id` beside `target`, or nil when that changes nothing.
    static func moving(_ id: Data, to edge: SidebarDropEdge, of target: Data, in ids: [Data]) -> [Data]? {
        guard id != target, ids.contains(id), ids.contains(target) else { return nil }
        var moved = ids.filter { $0 != id }
        guard let index = moved.firstIndex(of: target) else { return nil }
        moved.insert(id, at: edge == .bottom ? index + 1 : index)
        return moved == ids ? nil : moved
    }
}

struct PeerWorkspaceDropTarget: Equatable {
    let workspaceID: Data
    let edge: SidebarDropEdge
}

/// What a peer workspace row needs to change places with its siblings.
struct PeerWorkspaceReorder {
    /// The rows of one host window, in display order.
    let siblingIDs: [Data]
    @Binding var dropTarget: PeerWorkspaceDropTarget?
    let autoScroll: SidebarDragAutoScrollController

    /// The neighbor to pass for one step up (-1) or down (1).
    func neighbor(of id: Data, step: Int) -> PeerWorkspaceDropTarget? {
        guard let index = siblingIDs.firstIndex(of: id), siblingIDs.indices.contains(index + step) else { return nil }
        return PeerWorkspaceDropTarget(workspaceID: siblingIDs[index + step], edge: step < 0 ? .top : .bottom)
    }
}

/// Makes a peer workspace row a drop place for its siblings.
struct PeerWorkspaceReorderModifier: ViewModifier {
    /// Half the space between rows, so that a drop between two rows counts.
    private static let gap: CGFloat = 2

    @ObservedObject private var activeDrag = SidebarActiveDrag.shared
    @State private var height: CGFloat = 0
    let workspaceID: Data
    let hostID: String
    let tabManager: TabManager
    let store: RemoteHostStore
    let reorder: PeerWorkspaceReorder?

    /// Only a row dragged from this host's list in this window. Any other drag
    /// belongs to the sidebar itself, which moves workspaces between windows.
    private var draggedID: Data? {
        guard let drag = activeDrag.peerWorkspace,
              drag.hostID == hostID,
              drag.sourceWindow == ObjectIdentifier(tabManager),
              reorder?.siblingIDs.contains(drag.workspaceID) == true
        else { return nil }
        return drag.workspaceID
    }

    private var indicatorEdge: SidebarDropEdge? {
        guard draggedID != nil, let target = reorder?.dropTarget, target.workspaceID == workspaceID else { return nil }
        return target.edge
    }

    func body(content: Content) -> some View {
        content
            .padding(.vertical, Self.gap)
            .contentShape(Rectangle())
            .background(GeometryReader { proxy in
#if DEBUG
                let _ = PeerWorkspaceRowFrames.record(
                    proxy.frame(in: .global), window: ObjectIdentifier(tabManager), hostID: hostID, id: workspaceID
                )
#endif
                Color.clear
                    .onAppear { height = proxy.size.height }
                    .onChange(of: proxy.size.height) { height = $0 }
            })
            .overlay(alignment: indicatorEdge == .bottom ? .bottom : .top) {
                if let indicatorEdge {
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(height: 2)
                        .padding(.horizontal, 8)
                        .offset(y: indicatorEdge == .bottom ? 1 : -1)
                        .allowsHitTesting(false)
                }
            }
            // No types for any other drag: a delegate that only refuses it
            // could still keep it from the sidebar's own drop.
            .onDrop(
                of: draggedID == nil ? [] : [SidebarTabDragPayload.typeIdentifier],
                delegate: PeerWorkspaceDropDelegate(
                    targetID: workspaceID, draggedID: draggedID, height: height,
                    hostID: hostID, store: store, reorder: reorder
                )
            )
            .padding(.vertical, -Self.gap)
    }
}

#if DEBUG
/// Where each row is drawn, so a test can drag one with the mouse.
@MainActor
enum PeerWorkspaceRowFrames {
    struct Key: Hashable {
        let window: ObjectIdentifier
        let hostID: String
        let id: Data
    }

    private(set) static var frames: [Key: CGRect] = [:]

    static func record(_ frame: CGRect, window: ObjectIdentifier, hostID: String, id: Data) {
        frames[Key(window: window, hostID: hostID, id: id)] = frame
    }
}
#endif

private struct PeerWorkspaceDropDelegate: DropDelegate {
    let targetID: Data
    let draggedID: Data?
    let height: CGFloat
    let hostID: String
    let store: RemoteHostStore
    let reorder: PeerWorkspaceReorder?

    private func target(_ info: DropInfo) -> PeerWorkspaceDropTarget? {
        guard let draggedID, let reorder else { return nil }
        let edge = SidebarDropPlanner.edgeForPointer(locationY: info.location.y, targetHeight: height)
        guard PeerWorkspaceOrder.moving(draggedID, to: edge, of: targetID, in: reorder.siblingIDs) != nil
        else { return nil }
        return PeerWorkspaceDropTarget(workspaceID: targetID, edge: edge)
    }

    func validateDrop(info: DropInfo) -> Bool { draggedID != nil }

    func dropEntered(info: DropInfo) { _ = dropUpdated(info: info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        reorder?.autoScroll.updateFromDragLocation()
        let target = target(info)
        if reorder?.dropTarget != target { reorder?.dropTarget = target }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if reorder?.dropTarget?.workspaceID == targetID { reorder?.dropTarget = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        let target = target(info)
        MainActor.assumeIsolated {
            if let draggedID, let target {
                store.moveWorkspace(draggedID, to: target.edge, of: target.workspaceID, hostID: hostID)
            }
            reorder?.dropTarget = nil
            reorder?.autoScroll.stop()
            SidebarActiveDrag.shared.end(reason: "peer_reorder_drop")
        }
        return true
    }
}
