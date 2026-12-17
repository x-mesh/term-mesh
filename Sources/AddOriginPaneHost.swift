//  Host side of `AddOriginPaneRequest`.
//
//  A viewer that mirrors one of this Mac's workspaces asks for a pane whose
//  terminal runs on a third machine. This Mac reaches that machine over its
//  own SSH route, opens a relay pane in the workspace, and answers with a
//  result code. Viewers then see the pane through its `PaneOrigin` tag like
//  any other relay leaf. The request comes from another machine, so nothing
//  here opens an alert or moves this app's focus.
//  See docs/design/relay-add-pane-to-host-workspace.md.

import Bonsplit
import Foundation
import PeerProto

typealias AddOriginPaneResult = Termmesh_Peer_V1_AddOriginPaneResponse.Result

/// Where in one of this Mac's workspaces the new pane goes.
struct AddOriginPaneTarget: Equatable {
    let workspaceID: UUID
    /// The pane to split beside; nil = the workspace's focused or first pane.
    let besidePanelID: UUID?
    let orientation: SplitOrientation
    /// The new pane goes left of or above the pane beside.
    var insertFirst = false
}

enum AddOriginPaneTargetLookup: Equatable {
    case found(AddOriginPaneTarget)
    case gone
    case mirror
}

/// A relay session that reached the owner and waits to be placed.
struct AddOriginPaneAttached {
    /// Places the pane and returns its layout surface id, or nil when the
    /// target no longer exists. Owns the session from then on.
    let place: @MainActor (AddOriginPaneTarget) -> Data?
    let teardown: @MainActor () -> Void
}

extension AddOriginPaneResult {
    init(_ reason: PaneOriginBlockReason) {
        switch reason {
        case .noMatchingHost: self = .noMatchingHost
        case .unverifiedHost: self = .unverifiedHost
        case .ownerSocketUnknown: self = .ownerSocketUnknown
        case .machineMismatch: self = .machineMismatch
        // The viewer sends a usable origin or none; a hidden one is as
        // unknown to this Mac as a missing key.
        case .ownerIdentityUnknown, .exportDisabled: self = .ownerIdentityUnknown
        case .unreachable: self = .unreachable
        case .authRejected: self = .authRejected
        case .surfaceGone: self = .surfaceGone
        }
    }

    /// The reason a viewer shows for a result, when it maps to one.
    var blockReason: PaneOriginBlockReason? {
        switch self {
        case .noMatchingHost: return .noMatchingHost
        case .unverifiedHost: return .unverifiedHost
        case .ownerSocketUnknown: return .ownerSocketUnknown
        case .machineMismatch: return .machineMismatch
        case .ownerIdentityUnknown: return .ownerIdentityUnknown
        case .unreachable: return .unreachable
        case .authRejected: return .authRejected
        case .surfaceGone: return .surfaceGone
        case .unspecified, .added, .disabled, .ownerIsHost, .targetGone, .targetIsMirror, .UNRECOGNIZED:
            return nil
        }
    }
}

@MainActor
final class AddOriginPaneHost {
    struct Environment {
        var isEnabled: @MainActor () -> Bool
        var thisMachineKey: @MainActor () async -> Data
        var candidates: @MainActor () -> [PaneOriginCandidate]
        var lookupTarget: @MainActor (_ request: Termmesh_Peer_V1_AddOriginPaneRequest) -> AddOriginPaneTargetLookup
        var connect: @MainActor (
            _ hostID: String, _ spec: PeerPaneHostSpec, _ surfaceID: Data, _ expectedKey: Data
        ) async -> Result<AddOriginPaneAttached, PaneOriginAttachFailure>
    }

    #if DEBUG
    /// Test-only: a saved host this Mac pretends it does not have, so an E2E
    /// reaches `RESULT_NO_MATCHING_HOST` without deleting the profile.
    static var debugHiddenHostID: String?
    #endif

    static let shared = AddOriginPaneHost(environment: .live)

    /// How many finished answers are kept for a resend.
    static let finishedLimit = 64

    private let environment: Environment
    private var inFlight: [Data: Task<Termmesh_Peer_V1_AddOriginPaneResponse, Never>] = [:]
    private var finished: [Data: Termmesh_Peer_V1_AddOriginPaneResponse] = [:]
    private var finishedOrder: [Data] = []

    init(environment: Environment) {
        self.environment = environment
    }

    /// Answer a request. A resend with the same `request_id` (after a viewer
    /// timeout or reconnect) gets the first attempt's answer instead of a
    /// second pane.
    func handle(_ request: Termmesh_Peer_V1_AddOriginPaneRequest) async -> Termmesh_Peer_V1_AddOriginPaneResponse {
        let key = request.requestID
        guard !key.isEmpty else { return await perform(request) }
        if let answer = finished[key] { return answer }
        if let running = inFlight[key] { return await running.value }
        let task = Task { await self.perform(request) }
        inFlight[key] = task
        let answer = await task.value
        inFlight.removeValue(forKey: key)
        remember(answer, for: key)
        return answer
    }

    private func remember(_ answer: Termmesh_Peer_V1_AddOriginPaneResponse, for key: Data) {
        if finished.updateValue(answer, forKey: key) == nil { finishedOrder.append(key) }
        while finishedOrder.count > Self.finishedLimit {
            finished.removeValue(forKey: finishedOrder.removeFirst())
        }
    }

    private func perform(_ request: Termmesh_Peer_V1_AddOriginPaneRequest) async -> Termmesh_Peer_V1_AddOriginPaneResponse {
        var response = Termmesh_Peer_V1_AddOriginPaneResponse()
        response.requestID = request.requestID
        func answer(_ result: AddOriginPaneResult, cause: String = "") -> Termmesh_Peer_V1_AddOriginPaneResponse {
            response.result = result
            response.cause = cause
            return response
        }

        guard environment.isEnabled() else { return answer(.disabled) }
        let target: AddOriginPaneTarget
        switch environment.lookupTarget(request) {
        case .found(let found): target = found
        case .gone: return answer(.targetGone)
        case .mirror: return answer(.targetIsMirror)
        }

        let resolution = PaneOriginResolver.resolve(
            request.origin,
            thisMachineKey: await environment.thisMachineKey(),
            candidates: environment.candidates()
        )
        switch resolution {
        case .thisMac:
            return answer(.ownerIsHost)
        case .blocked(let reason):
            return answer(AddOriginPaneResult(reason))
        case .attach(let hostID, let spec, let surfaceID):
            let expectedKey = PeerMachineKey.validated(request.origin.machineKey)
            switch await environment.connect(hostID, spec, surfaceID, expectedKey) {
            case .failure(let failure):
                let cause = failure.reason.comesFromAttach ? PaneOriginNotice.oneLine(failure.detail) : ""
                return answer(AddOriginPaneResult(failure.reason), cause: cause)
            case .success(let attached):
                guard let surfaceID = attached.place(target) else {
                    attached.teardown()
                    return answer(.targetGone)
                }
                response.surfaceID = surfaceID
                return answer(.added)
            }
        }
    }
}

extension AddOriginPaneHost.Environment {
    static var live: Self {
        Self(
            isEnabled: { PeerFederationSettings.acceptsAddedPanes() },
            thisMachineKey: { await MeshHostMachineKeyCache.shared.value() ?? Data() },
            candidates: {
                let all = RemoteHostStore.shared.paneOriginCandidates
                #if DEBUG
                if let hidden = AddOriginPaneHost.debugHiddenHostID {
                    return all.filter { $0.hostID != hidden }
                }
                #endif
                return all
            },
            lookupTarget: { request in
                AddOriginPaneHost.lookupTarget(
                    workspaceID: request.workspaceID, besideSurfaceID: request.besideSurfaceID,
                    orientation: request.orientation, insertFirst: request.insertFirst,
                    workspaces: AddOriginPaneHost.allWorkspaces()
                )
            },
            connect: { hostID, spec, surfaceID, expectedKey in
                await AddOriginPaneHost.connect(hostID: hostID, spec: spec, surfaceID: surfaceID, expectedKey: expectedKey)
            }
        )
    }
}

extension AddOriginPaneHost {
    static func lookupTarget(
        workspaceID: Data,
        besideSurfaceID: Data,
        orientation: String,
        insertFirst: Bool = false,
        workspaces: [Workspace]
    ) -> AddOriginPaneTargetLookup {
        guard let id = uuid(fromBytes: workspaceID),
              let workspace = workspaces.first(where: { $0.id == id })
        else { return .gone }
        if workspace.isPeerMirror { return .mirror }
        var besidePanelID: UUID?
        if !besideSurfaceID.isEmpty {
            guard let panelID = uuid(fromBytes: besideSurfaceID),
                  workspace.panels[panelID] != nil
            else { return .gone }
            besidePanelID = panelID
        }
        return .found(AddOriginPaneTarget(
            workspaceID: id,
            besidePanelID: besidePanelID,
            orientation: orientation == "vertical" ? .vertical : .horizontal,
            insertFirst: insertFirst
        ))
    }

    /// Where `target` points now. Nil when the workspace or the pane beside
    /// went away while this Mac was connecting.
    static func destination(
        for target: AddOriginPaneTarget,
        in workspace: Workspace
    ) -> BonsplitController.ExternalTabDropRequest.Destination? {
        let controller = workspace.bonsplitController
        let pane: PaneID?
        if let besidePanelID = target.besidePanelID {
            pane = workspace.paneId(forPanelId: besidePanelID)
        } else {
            pane = controller.focusedPaneId ?? controller.allPaneIds.first
        }
        guard let pane else { return nil }
        // A workspace with no pane yet takes the first one in its seed pane.
        if workspace.panels.isEmpty { return .insert(targetPane: pane, targetIndex: nil) }
        return .split(targetPane: pane, orientation: target.orientation, insertFirst: target.insertFirst)
    }

    static func allWorkspaces() -> [Workspace] {
        AppDelegate.shared?.mainWindowContexts.values.flatMap { $0.tabManager.tabs } ?? []
    }

    private static func uuid(fromBytes bytes: Data) -> UUID? {
        guard bytes.count == 16 else { return nil }
        let b = [UInt8](bytes)
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    private static func connect(
        hostID: String,
        spec: PeerPaneHostSpec,
        surfaceID: Data,
        expectedKey: Data
    ) async -> Result<AddOriginPaneAttached, PaneOriginAttachFailure> {
        let registry = PeerPaneHostRegistry.shared
        let session: PeerPaneSession
        do {
            let lease = try await registry.acquire(spec)
            defer { registry.release(lease) }
            guard let surface = try await PeerPaneSession.listSurfaces(on: lease)
                .first(where: { $0.surfaceID == surfaceID })
            else {
                return .failure(PaneOriginAttachFailure(reason: .surfaceGone, detail: "surface not listed"))
            }
            session = try await PeerPaneSession.attach(
                lease: lease, surface: surface, title: surface.title, spec: spec,
                manualIO: RelayManualIO.isEnabled
            )
        } catch {
            return .failure(PaneOriginAttachFailure(reason: .attachFailure(error), detail: String(describing: error)))
        }
        guard session.relaySession.hostMachineKey == expectedKey else {
            // The stored key was stale. Keep what the host showed, so the
            // next resolve stops sending this origin there.
            RemoteHostStore.shared.recordMachineKey(session.relaySession.hostMachineKey, forHost: hostID)
            session.teardown()
            return .failure(PaneOriginAttachFailure(reason: .machineMismatch, detail: "different machine key"))
        }
        return .success(AddOriginPaneAttached(
            place: { target in
                guard let workspace = allWorkspaces().first(where: { $0.id == target.workspaceID }),
                      !workspace.isPeerMirror,
                      let destination = destination(for: target, in: workspace),
                      let placement = workspace.placeRemotePaneKeepingFocus(session: session, destination: destination)
                else { return nil }
                return withUnsafeBytes(of: placement.panel.surface.id.uuid) { Data($0) }
            },
            teardown: { session.teardown() }
        ))
    }
}
