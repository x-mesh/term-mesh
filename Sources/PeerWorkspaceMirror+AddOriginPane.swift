//  Adding a relay pane to a mirrored workspace.
//
//  A mirror only shows its host's layout, so a pane cannot be put into it
//  here. Instead this Mac tells the host where the terminal runs, the host
//  opens a relay pane on that machine over its own route, and the next layout
//  push brings the pane back here as an origin leaf that this Mac attaches to
//  the owner directly. The source pane stays where it is whatever happens.
//  See docs/design/relay-add-pane-to-host-workspace.md.

import AppKit
import Foundation
import PeerProto

enum AddOriginPaneSource {
    /// The origin a request carries for a pane, or nil when the pane cannot
    /// be added to another Mac's workspace: it runs on this Mac, or this Mac
    /// cannot say where it runs.
    ///
    /// `facts` comes from a pane with a live relay session. `cellOrigin` is
    /// the tag of a mirror origin cell that never attached here; the host may
    /// still reach an owner this Mac cannot.
    static func origin(
        facts: PaneOriginFacts?,
        cellOrigin: Termmesh_Peer_V1_PaneOrigin?
    ) -> Termmesh_Peer_V1_PaneOrigin? {
        let origin: Termmesh_Peer_V1_PaneOrigin
        if let facts {
            guard !facts.ownerIsThisMac else { return nil }
            // The export setting decides what viewers of this Mac learn; it
            // does not stop the user from adding a pane on purpose.
            origin = PaneOriginFacts.wire(facts, exportEnabled: true)
        } else if let cellOrigin {
            origin = cellOrigin
        } else {
            return nil
        }
        guard origin.unavailable == .none,
              !PeerMachineKey.validated(origin.machineKey).isEmpty,
              !origin.surfaceID.isEmpty,
              origin.ownerSocket.hasPrefix("/")
        else { return nil }
        return origin
    }

    /// `origin(facts:cellOrigin:)` for a panel in `workspace`.
    @MainActor
    static func origin(ofPanel panelID: UUID, in workspace: Workspace) -> Termmesh_Peer_V1_PaneOrigin? {
        guard let terminal = workspace.panels[panelID] as? TerminalPanel else { return nil }
        if terminal.copyableRelaySession != nil {
            return origin(facts: terminal.paneOriginFacts(), cellOrigin: nil)
        }
        return origin(facts: nil, cellOrigin: workspace.peerMirror?.unattachedOrigin(panelID: panelID))
    }
}

/// The `request_id` each pending add goes out with. A request that got no
/// answer may still add its pane, so asking again for the same pane reuses
/// its ID and the host answers it instead of adding a second pane.
struct AddOriginPaneRequestIDs {
    private var byPane: [Data: Data] = [:]

    mutating func id(for pane: Data) -> Data {
        if let id = byPane[pane] { return id }
        let id = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        byPane[pane] = id
        return id
    }

    /// An answered request is done; an unanswered one keeps its ID.
    mutating func settle(_ pane: Data, with outcome: AddOriginPaneNotice.Outcome) {
        if case .answered = outcome { byPane.removeValue(forKey: pane) }
    }
}

enum AddOriginPaneNotice {
    enum Outcome: Equatable {
        case answered(AddOriginPaneResult, cause: String)
        /// No answer in time. The host may still add the pane.
        case noAnswer
        /// The connection ended before the host answered.
        case connectionLost
    }

    static func asking(host: String) -> String {
        String(format: LanguageSettings.localized("Asking %@ to add this pane…"), host)
    }

    /// What the mirror shows for an outcome; nil when the pane was added and
    /// the next layout push shows it.
    static func text(for outcome: Outcome, host hostName: String, owner ownerHint: String) -> String? {
        let host = PaneOriginNotice.oneLine(hostName, limit: 64)
        let owner = PaneOriginNotice.owner(ownerHint)
        func one(_ key: String) -> String { String(format: LanguageSettings.localized(key), host) }
        func two(_ key: String) -> String { String(format: LanguageSettings.localized(key), host, owner) }
        switch outcome {
        case .noAnswer:
            return one("No answer from %@ yet. The pane may still appear.")
        case .connectionLost:
            return one("Lost the connection to %@ before it answered.")
        case .answered(let result, let cause):
            let body: String
            switch result {
            case .added: return nil
            case .disabled: body = one("%@ does not accept panes added from other Macs.")
            case .ownerIsHost: body = one("This pane already runs on %@.")
            case .noMatchingHost: body = two("%1$@ cannot add this pane: %2$@ is not a host on it.")
            case .unverifiedHost: body = two("%1$@ cannot add this pane: it has not checked its host for %2$@ yet.")
            case .ownerSocketUnknown: body = two("%1$@ cannot add this pane: %2$@ has not told it about this pane's socket.")
            case .machineMismatch: body = two("%1$@ cannot add this pane: its host named %2$@ is a different machine.")
            case .ownerIdentityUnknown: body = one("%@ cannot tell which machine runs this pane.")
            case .unreachable: body = two("%1$@ cannot reach %2$@.")
            case .authRejected: body = two("%2$@ refused the connection from %1$@.")
            case .surfaceGone: body = two("This pane was closed on %2$@.")
            case .targetGone: body = one("This workspace or pane no longer exists on %@.")
            case .targetIsMirror: body = one("%@ shows this workspace from another Mac and cannot add panes to it.")
            case .unspecified, .UNRECOGNIZED: body = one("%@ could not add this pane.")
            }
            let cleaned = PaneOriginNotice.oneLine(cause)
            guard !cleaned.isEmpty else { return body }
            return body + " " + String(format: LanguageSettings.localized("Cause: %@"), cleaned)
        }
    }
}

extension PeerWorkspaceMirrorController {
    /// A mirror origin cell's tag, while the cell has no session here.
    func unattachedOrigin(panelID: UUID) -> Termmesh_Peer_V1_PaneOrigin? {
        guard let entry = originCells.values.first(where: { $0.panelID == panelID }),
              entry.cell.state != .attached, entry.cell.state != .thisMac
        else { return nil }
        return entry.cell.origin
    }

    /// Whether `requestAddOriginPane` can be sent now.
    var acceptsAddedPanes: Bool {
        supportsAddOriginPane && liveSubscriptionSession != nil && !isTornDown
    }

    /// Ask the host to open a relay pane on `origin` beside `besidePanelID`.
    /// Returns false, with nothing sent, when the host cannot be asked.
    @discardableResult
    func requestAddOriginPane(
        _ origin: Termmesh_Peer_V1_PaneOrigin,
        besidePanelID: UUID?,
        vertical: Bool = false,
        insertFirst: Bool = false
    ) -> Bool {
        guard acceptsAddedPanes, let session = liveSubscriptionSession else { return false }
        let key = origin.machineKey + origin.surfaceID
        // The answer to the request already waiting will show; a second one
        // would only race it.
        guard addOriginPaneInFlight.insert(key).inserted else { return true }

        var request = Termmesh_Peer_V1_AddOriginPaneRequest()
        request.workspaceID = hostWorkspaceID
        request.besideSurfaceID = besidePanelID.flatMap(wireSurfaceID(forPanelId:)) ?? Data()
        request.orientation = vertical ? "vertical" : "horizontal"
        request.insertFirst = insertFirst
        request.origin = origin
        request.requestID = addOriginPaneRequestIDs.id(for: key)

        let host = PeerHostProfileStore.shared.displayLabel(for: lease.key)
        let noticePanel = besidePanelID.flatMap { id in isOriginCell(panelID: id) ? nil : id }
        showAddOriginPaneNotice(AddOriginPaneNotice.asking(host: host), panelID: noticePanel)
        RemoteWorkLog.info("Asking \(host) to add a relay pane on \(PaneOriginNotice.owner(origin.displayNameHint))")

        Task { @MainActor [weak self] in
            let outcome: AddOriginPaneNotice.Outcome
            do {
                let response = try await session.addOriginPane(request)
                outcome = .answered(response.result, cause: response.cause)
            } catch PeerSessionError.rpcTimedOut {
                outcome = .noAnswer
            } catch {
                outcome = .connectionLost
            }
            guard let self else { return }
            self.addOriginPaneInFlight.remove(key)
            self.addOriginPaneRequestIDs.settle(key, with: outcome)
            self.lastAddOriginPaneOutcome = outcome
            self.addOriginPaneAnswerCount += 1
            RemoteWorkLog.info("\(host) answered the relay pane add: \(outcome)")
            let text = AddOriginPaneNotice.text(for: outcome, host: host, owner: origin.displayNameHint)
            self.showAddOriginPaneNotice(text, panelID: noticePanel)
        }
        return true
    }

    /// The add request state as the debug socket reports it.
    var debugAddOriginPane: [String: Any] {
        var entry: [String: Any] = [
            "accepts": acceptsAddedPanes,
            "in_flight": addOriginPaneInFlight.count,
            "answers": addOriginPaneAnswerCount,
        ]
        switch lastAddOriginPaneOutcome {
        case .answered(let result, let cause)?:
            entry["last"] = String(describing: result)
            entry["last_cause"] = cause
        case .noAnswer?: entry["last"] = "noAnswer"
        case .connectionLost?: entry["last"] = "connectionLost"
        case nil: break
        }
        return entry
    }

    /// One line over the pane the request was made from; nil hides it.
    private func showAddOriginPaneNotice(_ text: String?, panelID: UUID?) {
        guard let panelID, let view = workspace?.terminalPanel(for: panelID)?.hostedView else { return }
        guard let text else {
            view.hidePaneOriginBanner()
            return
        }
        view.showPaneOriginBanner(text: text, actions: [
            (LanguageSettings.localized("OK"), { [weak view] in view?.hidePaneOriginBanner() }),
        ])
    }
}
