import XCTest
import AppKit
import Bonsplit
import PeerProto

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// Adding a relay pane to a mirrored workspace
/// (docs/design/relay-add-pane-to-host-workspace.md): the host's handling,
/// the origin a viewer sends, and when the palette offers it.
@MainActor
final class AddOriginPaneTests: XCTestCase {
    func testForwardedEdgeDropSkipsLocalSplitAndKeepsSource() throws {
        _ = NSApplication.shared
        let workspace = Workspace()
        let target = try XCTUnwrap(workspace.panels.keys.first)
        let source = try XCTUnwrap(workspace.newTerminalSplit(from: target, orientation: .horizontal))
        let controller = workspace.bonsplitController
        let tab = try XCTUnwrap(workspace.surfaceIdFromPanelId(source.id))
        let pane = try XCTUnwrap(workspace.paneId(forPanelId: target))
        let before = controller.allPaneIds
        var forwarded = 0
        controller.interceptTabSplit = { moving, destination, orientation, first in
            XCTAssertEqual(moving, tab)
            XCTAssertEqual(destination, pane)
            XCTAssertEqual(orientation, .vertical)
            XCTAssertTrue(first)
            forwarded += 1
            return true
        }
        XCTAssertNil(controller.splitPane(pane, orientation: .vertical, movingTab: tab, insertFirst: true))
        XCTAssertEqual(forwarded, 1)
        XCTAssertEqual(controller.allPaneIds, before)
        XCTAssertEqual(workspace.paneId(forPanelId: source.id), before.last)
    }

    func testEdgeDropAnchorsOnAnotherTabOrNothing() throws {
        _ = NSApplication.shared
        let workspace = Workspace()
        let target = try XCTUnwrap(workspace.panels.keys.first)
        let source = try XCTUnwrap(workspace.newTerminalSplit(from: target, orientation: .horizontal))
        let targetPane = try XCTUnwrap(workspace.paneId(forPanelId: target))
        let sourcePane = try XCTUnwrap(workspace.paneId(forPanelId: source.id))
        XCTAssertEqual(workspace.mirrorDropAnchor(source: source.id, target: targetPane), target)
        XCTAssertNil(workspace.mirrorDropAnchor(source: source.id, target: sourcePane))
    }

    func testMoveToUpperEdgeKeepsBothPanels() throws {
        _ = NSApplication.shared
        let workspace = Workspace()
        let target = try XCTUnwrap(workspace.panels.keys.first)
        let source = try XCTUnwrap(workspace.newTerminalSplit(from: target, orientation: .horizontal))
        let ids = Set(workspace.panels.keys)
        XCTAssertFalse(workspace.movePeerPane(source: source.id, target: UUID(), orientation: .vertical, first: true))
        XCTAssertTrue(workspace.movePeerPane(source: source.id, target: target, orientation: .vertical, first: true))
        XCTAssertEqual(workspace.bonsplitController.allPaneIds.count, 2)
        XCTAssertEqual(workspace.bonsplitController.allPaneIds.first, workspace.paneId(forPanelId: source.id))
        XCTAssertEqual(Set(workspace.panels.keys), ids)
        XCTAssertTrue(workspace.terminalPanel(for: source.id) === source)
    }

    private let hostKey = Data(repeating: 0x01, count: 32)
    private let ownerKey = Data(repeating: 0x02, count: 32)
    private let ownerSurface = Data(repeating: 0x33, count: 16)
    private let ownerSocket = "/Users/me/.local/state/term-mesh/peer.sock"
    private let workspaceID = UUID()

    private var ownerCandidate: PaneOriginCandidate {
        PaneOriginCandidate(
            hostID: "ssh:mac-sub", label: "mac-sub", machineKey: ownerKey,
            sshTarget: "me@mac-sub", sshPort: nil, identityFile: nil, ownSockets: [ownerSocket]
        )
    }

    private func origin(key: Data? = nil, socket: String? = nil) -> Termmesh_Peer_V1_PaneOrigin {
        var origin = Termmesh_Peer_V1_PaneOrigin()
        origin.machineKey = key ?? ownerKey
        origin.surfaceID = ownerSurface
        origin.ownerSocket = socket ?? ownerSocket
        origin.displayNameHint = "mac-sub"
        return origin
    }

    private func request(_ origin: Termmesh_Peer_V1_PaneOrigin, id: UInt8 = 7) -> Termmesh_Peer_V1_AddOriginPaneRequest {
        var request = Termmesh_Peer_V1_AddOriginPaneRequest()
        request.workspaceID = withUnsafeBytes(of: workspaceID.uuid) { Data($0) }
        request.orientation = "horizontal"
        request.origin = origin
        request.requestID = Data(repeating: id, count: 16)
        return request
    }

    /// Counts what the host did, so a refusal can be shown to dial nobody.
    private final class Probe {
        var connects: [(hostID: String, spec: PeerPaneHostSpec, surfaceID: Data, expectedKey: Data)] = []
        var placements: [AddOriginPaneTarget] = []
        var teardowns = 0
        var connectGate: CheckedContinuation<Void, Never>?
        var holdConnect = false
    }

    private func host(
        enabled: Bool = true,
        lookup: AddOriginPaneTargetLookup? = nil,
        connectResult: Result<Void, PaneOriginAttachFailure> = .success(()),
        placeSucceeds: Bool = true,
        probe: Probe
    ) -> AddOriginPaneHost {
        let target = AddOriginPaneTarget(workspaceID: workspaceID, besidePanelID: nil, orientation: .horizontal)
        let newSurface = Data(repeating: 0xAB, count: 16)
        return AddOriginPaneHost(environment: .init(
            isEnabled: { enabled },
            thisMachineKey: { self.hostKey },
            candidates: { [self.ownerCandidate] },
            lookupTarget: { _ in lookup ?? .found(target) },
            connect: { hostID, spec, surfaceID, expectedKey in
                probe.connects.append((hostID, spec, surfaceID, expectedKey))
                if probe.holdConnect {
                    await withCheckedContinuation { probe.connectGate = $0 }
                }
                switch connectResult {
                case .failure(let failure): return .failure(failure)
                case .success:
                    return .success(AddOriginPaneAttached(
                        place: { target in
                            probe.placements.append(target)
                            return placeSucceeds ? newSurface : nil
                        },
                        teardown: { probe.teardowns += 1 }
                    ))
                }
            }
        ))
    }

    // MARK: - Host

    func testHostAddsThePaneOverItsOwnRoute() async {
        let probe = Probe()
        let response = await host(probe: probe).handle(request(origin()))
        XCTAssertEqual(response.result, .added)
        XCTAssertEqual(response.requestID, Data(repeating: 7, count: 16))
        XCTAssertEqual(response.surfaceID, Data(repeating: 0xAB, count: 16))
        XCTAssertEqual(probe.connects.count, 1)
        XCTAssertEqual(probe.connects.first?.hostID, "ssh:mac-sub")
        XCTAssertEqual(
            probe.connects.first?.spec,
            .ssh(target: "me@mac-sub", remoteSockPath: ownerSocket, port: nil, identityFile: nil)
        )
        XCTAssertEqual(probe.connects.first?.expectedKey, ownerKey)
        XCTAssertEqual(probe.placements.count, 1)
        XCTAssertEqual(probe.teardowns, 0)
    }

    func testHostRefusesWhenTheSettingIsOff() async {
        let probe = Probe()
        let response = await host(enabled: false, probe: probe).handle(request(origin()))
        XCTAssertEqual(response.result, .disabled)
        XCTAssertTrue(probe.connects.isEmpty)
    }

    func testHostRefusesAGoneOrMirroredTarget() async {
        let gone = Probe()
        let goneAnswer = await host(lookup: .gone, probe: gone).handle(request(origin()))
        XCTAssertEqual(goneAnswer.result, .targetGone)
        XCTAssertTrue(gone.connects.isEmpty)

        let mirror = Probe()
        let mirrorAnswer = await host(lookup: .mirror, probe: mirror).handle(request(origin()))
        XCTAssertEqual(mirrorAnswer.result, .targetIsMirror)
        XCTAssertTrue(mirror.connects.isEmpty)
    }

    func testHostDoesNotAttachAnOriginWithItsOwnKey() async {
        let probe = Probe()
        let response = await host(probe: probe).handle(request(origin(key: hostKey)))
        XCTAssertEqual(response.result, .ownerIsHost)
        XCTAssertTrue(probe.connects.isEmpty)
    }

    /// The viewer names the socket; the host dials it only when the owner
    /// told the host about that socket itself.
    func testHostDoesNotDialASocketTheOwnerNeverToldIt() async {
        let probe = Probe()
        let response = await host(probe: probe).handle(request(origin(socket: "/tmp/elsewhere.sock")))
        XCTAssertEqual(response.result, .ownerSocketUnknown)
        XCTAssertTrue(probe.connects.isEmpty)
    }

    func testHostReportsAConnectFailureWithAOneLineCause() async {
        let probe = Probe()
        let failure = PaneOriginAttachFailure(reason: .unreachable, detail: "ssh:\nconnect timed out\u{1B}[31m")
        let response = await host(connectResult: .failure(failure), probe: probe).handle(request(origin()))
        XCTAssertEqual(response.result, .unreachable)
        XCTAssertFalse(response.cause.contains("\n"))
        XCTAssertFalse(response.cause.contains("\u{1B}"))
        XCTAssertTrue(response.cause.contains("connect timed out"))
        XCTAssertTrue(response.surfaceID.isEmpty)
    }

    func testHostTearsDownASessionItCouldNotPlace() async {
        let probe = Probe()
        let response = await host(placeSucceeds: false, probe: probe).handle(request(origin()))
        XCTAssertEqual(response.result, .targetGone)
        XCTAssertEqual(probe.teardowns, 1)
    }

    /// A viewer that resends after a timeout or reconnect gets the first
    /// attempt's answer, never a second pane.
    func testHostAnswersAResendWithoutAddingASecondPane() async throws {
        let probe = Probe()
        probe.holdConnect = true
        let host = host(probe: probe)
        let first = Task { await host.handle(request(origin())) }
        // Sleep, not Task.yield: a yield on the main actor need not let the
        // other main-actor tasks run.
        let deadline = Date().addingTimeInterval(5)
        while probe.connectGate == nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let gate = try XCTUnwrap(probe.connectGate, "the first attempt never reached connect")
        probe.holdConnect = false
        let whileRunning = Task { await host.handle(request(origin())) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        gate.resume()
        let answers = await [first.value, whileRunning.value]
        XCTAssertEqual(answers.map(\.result), [.added, .added])
        let afterwards = await host.handle(request(origin()))
        XCTAssertEqual(afterwards.result, .added)
        XCTAssertEqual(probe.connects.count, 1)
        XCTAssertEqual(probe.placements.count, 1)

        let other = await host.handle(request(origin(), id: 8))
        XCTAssertEqual(other.result, .added)
        XCTAssertEqual(probe.connects.count, 2)
    }

    func testEveryBlockReasonHasAResultCode() {
        for reason in PaneOriginBlockReason.allCases where reason != .exportDisabled {
            XCTAssertEqual(AddOriginPaneResult(reason).blockReason, reason, "\(reason)")
        }
        XCTAssertEqual(AddOriginPaneResult(.exportDisabled), .ownerIdentityUnknown)
    }

    func testTargetLookupFindsTheWorkspaceAndRejectsAnUnknownPane() {
        _ = NSApplication.shared
        let workspace = Workspace()
        let id = withUnsafeBytes(of: workspace.id.uuid) { Data($0) }
        XCTAssertEqual(
            AddOriginPaneHost.lookupTarget(workspaceID: id, besideSurfaceID: Data(), orientation: "vertical", workspaces: [workspace]),
            .found(AddOriginPaneTarget(workspaceID: workspace.id, besidePanelID: nil, orientation: .vertical))
        )
        XCTAssertEqual(
            AddOriginPaneHost.lookupTarget(
                workspaceID: id, besideSurfaceID: Data(repeating: 9, count: 16), orientation: "", workspaces: [workspace]
            ),
            .gone
        )
        XCTAssertEqual(
            AddOriginPaneHost.lookupTarget(
                workspaceID: Data(repeating: 4, count: 16), besideSurfaceID: Data(), orientation: "", workspaces: [workspace]
            ),
            .gone
        )
    }

    /// A pane another Mac asked for must not move this app's focus.
    func testPlacingWithoutFocusIntentKeepsTheFocusedPane() throws {
        _ = NSApplication.shared
        let workspace = Workspace()
        let pane = try XCTUnwrap(workspace.bonsplitController.allPaneIds.first)
        let focused = workspace.bonsplitController.focusedPaneId
        let selected = workspace.bonsplitController.selectedTab(inPane: pane)?.id
        let placement = try XCTUnwrap(workspace.materializeExternalRemotePane(
            command: "/usr/bin/true",
            environment: [:],
            destination: .split(targetPane: pane, orientation: .horizontal, insertFirst: false),
            keepFocus: true
        ))
        XCTAssertNotEqual(placement.finalPane, pane)
        XCTAssertEqual(workspace.bonsplitController.focusedPaneId, focused)
        XCTAssertEqual(workspace.bonsplitController.selectedTab(inPane: pane)?.id, selected)
    }

    func testTargetKeepsTheDropEdge() throws {
        _ = NSApplication.shared
        let workspace = Workspace()
        let id = withUnsafeBytes(of: workspace.id.uuid) { Data($0) }
        guard case .found(let target) = AddOriginPaneHost.lookupTarget(
            workspaceID: id, besideSurfaceID: Data(), orientation: "vertical", insertFirst: true, workspaces: [workspace]
        ) else { return XCTFail("workspace not found") }
        XCTAssertTrue(target.insertFirst)
        // A workspace with panes splits beside the focused one on that edge.
        _ = workspace.newTerminalSurfaceInFocusedPane(focus: false)
        let pane = try XCTUnwrap(workspace.bonsplitController.focusedPaneId)
        guard case .split(let splitPane, let orientation, let insertFirst)? = AddOriginPaneHost.destination(for: target, in: workspace)
        else { return XCTFail("expected a split") }
        XCTAssertEqual(splitPane, pane)
        XCTAssertEqual(orientation, .vertical)
        XCTAssertTrue(insertFirst)
    }

    // MARK: - Viewer

    func testMirrorDropPlacementFollowsTheDropZone() {
        let pane = PaneID()
        let top = Workspace.mirrorAddPlacement(for: .split(targetPane: pane, orientation: .vertical, insertFirst: true))
        XCTAssertEqual(top.pane, pane)
        XCTAssertTrue(top.vertical)
        XCTAssertTrue(top.insertFirst)
        let right = Workspace.mirrorAddPlacement(for: .split(targetPane: pane, orientation: .horizontal, insertFirst: false))
        XCTAssertFalse(right.vertical)
        XCTAssertFalse(right.insertFirst)
        // The host takes a split, so a centre or tab-strip drop opens beside.
        let centre = Workspace.mirrorAddPlacement(for: .insert(targetPane: pane, targetIndex: 2))
        XCTAssertEqual(centre.pane, pane)
        XCTAssertFalse(centre.vertical)
        XCTAssertFalse(centre.insertFirst)
    }

    func testOriginComesFromAnSSHRelayPane() {
        let facts = PaneOriginFacts(
            machineKey: ownerKey, ownerSurfaceID: ownerSurface,
            spec: .ssh(target: "me@mac-sub", remoteSockPath: ownerSocket, port: nil, identityFile: nil)
        )
        let origin = AddOriginPaneSource.origin(facts: facts, cellOrigin: nil)
        XCTAssertEqual(origin?.machineKey, ownerKey)
        XCTAssertEqual(origin?.surfaceID, ownerSurface)
        XCTAssertEqual(origin?.ownerSocket, ownerSocket)
        XCTAssertEqual(origin?.unavailable, Termmesh_Peer_V1_PaneOrigin.Unavailable.none)
    }

    func testNoOriginForAPaneOnThisMacOrOneWithoutAnAddress() {
        let thisMac = PaneOriginFacts(
            machineKey: ownerKey, ownerSurfaceID: ownerSurface,
            spec: .ssh(target: "me@mac-sub", remoteSockPath: ownerSocket, port: nil, identityFile: nil),
            ownerIsThisMac: true
        )
        XCTAssertNil(AddOriginPaneSource.origin(facts: thisMac, cellOrigin: nil))
        let direct = PaneOriginFacts(machineKey: ownerKey, ownerSurfaceID: ownerSurface, spec: .direct(sockPath: "/tmp/x.sock"))
        XCTAssertNil(AddOriginPaneSource.origin(facts: direct, cellOrigin: nil))
        let noKey = PaneOriginFacts(
            machineKey: Data(), ownerSurfaceID: ownerSurface,
            spec: .ssh(target: "me@mac-sub", remoteSockPath: ownerSocket, port: nil, identityFile: nil)
        )
        XCTAssertNil(AddOriginPaneSource.origin(facts: noKey, cellOrigin: nil))
        XCTAssertNil(AddOriginPaneSource.origin(facts: nil, cellOrigin: nil))
    }

    /// A blocked origin cell still carries its tag; the host may reach an
    /// owner this Mac cannot.
    func testOriginComesFromABlockedCellTag() {
        XCTAssertEqual(AddOriginPaneSource.origin(facts: nil, cellOrigin: origin()), origin())
        var hidden = Termmesh_Peer_V1_PaneOrigin()
        hidden.unavailable = .exportDisabled
        XCTAssertNil(AddOriginPaneSource.origin(facts: nil, cellOrigin: hidden))
    }

    func testPaletteOffersAddingToAMirrorOnlyWhenItsHostAccepts() {
        let addable = CommandPaletteBringHereSource.workspacePane(
            isInDestination: false, isRelayViewer: true, sourceIsMirror: true, hasAddableOrigin: true
        )
        XCTAssertEqual(
            CommandPaletteSwitcherModel.bringHereAction(
                source: addable, destinationIsMirror: true, destinationAcceptsAddedPanes: true
            ),
            .openHereToo
        )
        XCTAssertNil(CommandPaletteSwitcherModel.bringHereAction(
            source: addable, destinationIsMirror: true, destinationAcceptsAddedPanes: false
        ))
        let local = CommandPaletteBringHereSource.workspacePane(
            isInDestination: false, isRelayViewer: false, sourceIsMirror: false
        )
        XCTAssertNil(CommandPaletteSwitcherModel.bringHereAction(
            source: local, destinationIsMirror: true, destinationAcceptsAddedPanes: true
        ))
        let alreadyThere = CommandPaletteBringHereSource.workspacePane(
            isInDestination: true, isRelayViewer: true, sourceIsMirror: true, hasAddableOrigin: true
        )
        XCTAssertNil(CommandPaletteSwitcherModel.bringHereAction(
            source: alreadyThere, destinationIsMirror: true, destinationAcceptsAddedPanes: true
        ))
        XCTAssertNil(CommandPaletteSwitcherModel.bringHereAction(
            source: .hostPane(listed: true), destinationIsMirror: true, destinationAcceptsAddedPanes: true
        ))
    }

    func testARetryAfterNoAnswerReusesTheRequestID() {
        var ids = AddOriginPaneRequestIDs()
        let pane = Data([1, 2, 3])
        let first = ids.id(for: pane)
        // The host may still add the pane: the retry must be the same request.
        ids.settle(pane, with: .noAnswer)
        XCTAssertEqual(ids.id(for: pane), first)
        ids.settle(pane, with: .connectionLost)
        XCTAssertEqual(ids.id(for: pane), first)
        XCTAssertNotEqual(ids.id(for: Data([9])), first, "another pane is another request")
        // An answer ends the request; the next add is a new one.
        ids.settle(pane, with: .answered(.added, cause: ""))
        XCTAssertNotEqual(ids.id(for: pane), first)
    }

    func testNoticeHidesOnSuccessAndExplainsEverythingElse() {
        XCTAssertNil(AddOriginPaneNotice.text(for: .answered(.added, cause: ""), host: "mac-studio", owner: "mac-sub"))
        let results: [AddOriginPaneResult] = [
            .unspecified, .disabled, .ownerIsHost, .noMatchingHost, .unverifiedHost, .ownerSocketUnknown,
            .machineMismatch, .ownerIdentityUnknown, .unreachable, .authRejected, .surfaceGone,
            .targetGone, .targetIsMirror,
        ]
        for result in results {
            let text = AddOriginPaneNotice.text(for: .answered(result, cause: ""), host: "mac-studio", owner: "mac-sub")
            XCTAssertFalse(text?.isEmpty ?? true, "\(result)")
        }
        let noMatch = AddOriginPaneNotice.text(
            for: .answered(.noMatchingHost, cause: ""), host: "mac-studio", owner: "mac-sub"
        ) ?? ""
        XCTAssertTrue(noMatch.contains("mac-studio") && noMatch.contains("mac-sub"), noMatch)
        let withCause = AddOriginPaneNotice.text(
            for: .answered(.unreachable, cause: "line1\nline2\u{07}"), host: "mac-studio", owner: "mac-sub"
        ) ?? ""
        XCTAssertFalse(withCause.contains("\n"))
        XCTAssertFalse(withCause.contains("\u{07}"))
        XCTAssertNotNil(AddOriginPaneNotice.text(for: .noAnswer, host: "mac-studio", owner: "mac-sub"))
        XCTAssertNotNil(AddOriginPaneNotice.text(for: .connectionLost, host: "mac-studio", owner: "mac-sub"))
    }
}
