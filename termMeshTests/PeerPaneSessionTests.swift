import XCTest
import Darwin
import os
import AppKit
import PeerProto
import Bonsplit

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

private actor AsyncFlag {
    private var value = false

    func set() { value = true }
    func read() -> Bool { value }
}

final class PeerRelayCurrentSessionSlotTests: XCTestCase {
    private func makeSession() -> PeerSession {
        PeerSession(read: { throw CancellationError() }, write: { _ in })
    }

    func test_initialReplaceClearAndTerminalNoResurrection() {
        let initial = makeSession()
        let replacement = makeSession()
        let lateReplacement = makeSession()
        let slot = PeerRelayCurrentSessionSlot(initial)

        XCTAssertTrue(slot.snapshot() === initial)
        XCTAssertTrue(slot.replace(replacement))
        XCTAssertTrue(slot.snapshot() === replacement)
        slot.clear()
        XCTAssertNil(slot.snapshot())
        XCTAssertFalse(slot.replace(lateReplacement))
        XCTAssertNil(slot.snapshot())
    }

    func test_concurrentSnapshotsNeverExposeClearedOrUnknownIdentity() {
        let initial = makeSession()
        let replacement = makeSession()
        let slot = PeerRelayCurrentSessionSlot(initial)
        let lock = NSLock()
        var observedOnlyKnownIdentity = true

        DispatchQueue.concurrentPerform(iterations: 1_000) { index in
            if index == 400 {
                _ = slot.replace(replacement)
            }
            let snapshot = slot.snapshot()
            if let snapshot, snapshot !== initial && snapshot !== replacement {
                lock.lock(); observedOnlyKnownIdentity = false; lock.unlock()
            }
        }
        XCTAssertTrue(observedOnlyKnownIdentity)
        XCTAssertTrue(slot.snapshot() === replacement)
    }

    func test_replaceClearRaceAlwaysEndsTerminallyNilWithoutResurrection() {
        for _ in 0..<200 {
            let slot = PeerRelayCurrentSessionSlot(makeSession())
            let replacement = makeSession()
            let start = DispatchSemaphore(value: 0)
            let group = DispatchGroup()
            let lock = NSLock()
            var replaceResult: Bool?
            group.enter()
            DispatchQueue.global().async {
                start.wait()
                let result = slot.replace(replacement)
                lock.lock(); replaceResult = result; lock.unlock()
                group.leave()
            }
            group.enter()
            DispatchQueue.global().async {
                start.wait()
                slot.clear()
                group.leave()
            }
            start.signal(); start.signal()
            XCTAssertEqual(group.wait(timeout: .now() + 1), .success)
            XCTAssertNil(slot.snapshot())
            XCTAssertFalse(slot.replace(makeSession()))
            lock.lock()
            XCTAssertNotNil(replaceResult)
            lock.unlock()
        }
    }
}

final class PeerRelayInputSenderTests: XCTestCase {
    private actor Wire {
        private(set) var sent: [String] = []
        var error: Error?
        init(error: Error? = nil) { self.error = error }
        func write(_ frame: Data) throws {
            if let error { throw error }
            let envelope = try Termmesh_Peer_V1_Envelope(serializedBytes: frame.dropFirst(4))
            sent.append(String(decoding: envelope.input.keys, as: UTF8.self))
        }
    }

    private func session(on wire: Wire) -> PeerSession {
        PeerSession(read: { throw CancellationError() }, write: { try await wire.write($0) })
    }

    private var now: UInt64 { DispatchTime.now().uptimeNanoseconds }

    private func sender(
        _ slot: PeerRelayCurrentSessionSlot, reconnects: Bool = true, holdMs: UInt64 = 5_000
    ) -> PeerRelayInputSender {
        PeerRelayInputSender(
            slot: slot, surfaceID: Data([1]), reconnects: reconnects, holdLimitNs: holdMs * 1_000_000
        )
    }

    func test_inputTypedWhileReconnectingGoesToTheReplacementInOrder() async throws {
        let dead = session(on: Wire(error: UnixSocketTransportError.closed))
        let wire = Wire()
        let replacement = session(on: wire)
        let slot = PeerRelayCurrentSessionSlot(dead)
        var sender = sender(slot)
        Task {
            try await Task.sleep(nanoseconds: 100_000_000)
            slot.replace(replacement)
        }
        var failures = 0
        try await sender.send(Data("a".utf8), readAtNs: now, on: dead) { _, _ in failures += 1 }
        try await sender.send(
            Data("b".utf8), readAtNs: now, on: try XCTUnwrap(slot.snapshot())
        ) { _, _ in failures += 1 }
        let sent = await wire.sent
        XCTAssertEqual(sent, ["a", "b"])
        XCTAssertEqual(failures, 1)
    }

    func test_inputThatMayHaveBeenSentIsNotSentAgain() async {
        let failed = session(on: Wire(error: UnixSocketTransportError.underlying(description: "reset")))
        let wire = Wire()
        let slot = PeerRelayCurrentSessionSlot(failed)
        slot.replace(session(on: wire))
        var sender = sender(slot)
        do {
            try await sender.send(Data("a".utf8), readAtNs: now, on: failed) { _, _ in }
            XCTFail("the send must fail")
        } catch {}
        let sent = await wire.sent
        XCTAssertEqual(sent, [])
    }

    func test_inputTypedForAShellThatEndedDoesNotReachItsReplacement() async throws {
        let dead = session(on: Wire(error: UnixSocketTransportError.closed))
        let wire = Wire()
        let replacement = session(on: wire)
        let slot = PeerRelayCurrentSessionSlot(dead)
        var sender = sender(slot)
        let typedBefore = now
        Task {
            try await Task.sleep(nanoseconds: 50_000_000)
            slot.replace(replacement, continuesShell: false)
        }
        do {
            try await sender.send(Data("a".utf8), readAtNs: typedBefore, on: dead) { _, _ in }
            XCTFail("the send must fail")
        } catch {}
        // Queued behind the first and read off the relay before the new shell.
        do {
            try await sender.send(Data("b".utf8), readAtNs: typedBefore, on: replacement) { _, _ in }
            XCTFail("the send must fail")
        } catch {}
        try await sender.send(Data("c".utf8), readAtNs: now, on: replacement) { _, _ in }
        let sent = await wire.sent
        XCTAssertEqual(sent, ["c"])
    }

    func test_anOutageLongerThanTheLimitDropsAllThatWasTypedInIt() async throws {
        let dead = session(on: Wire(error: UnixSocketTransportError.closed))
        let slot = PeerRelayCurrentSessionSlot(dead)
        var sender = sender(slot, holdMs: 50)
        for _ in 0..<2 {
            let started = now
            do {
                try await sender.send(Data("a".utf8), readAtNs: started, on: dead) { _, _ in }
                XCTFail("the send must fail")
            } catch {}
        }
        let started = now
        try? await sender.send(Data("a".utf8), readAtNs: started, on: dead) { _, _ in }
        XCTAssertLessThan(now - started, 40_000_000, "an abandoned outage is not waited for again")
        let wire = Wire()
        let replacement = session(on: wire)
        slot.replace(replacement)
        try await sender.send(Data("b".utf8), readAtNs: now, on: replacement) { _, _ in }
        let sent = await wire.sent
        XCTAssertEqual(sent, ["b"])
    }

    func test_inputOlderThanTheLimitIsNotSentToAReplacementAlreadyThere() async {
        let dead = session(on: Wire(error: UnixSocketTransportError.closed))
        let wire = Wire()
        let slot = PeerRelayCurrentSessionSlot(dead)
        slot.replace(session(on: wire))
        var sender = sender(slot, holdMs: 50)
        do {
            try await sender.send(Data("a".utf8), readAtNs: now - 60_000_000, on: dead) { _, _ in }
            XCTFail("the send must fail")
        } catch {}
        let sent = await wire.sent
        XCTAssertEqual(sent, [])
    }

    func test_aPaneThatEndsOrSharesItsSessionDoesNotHoldInput() async {
        let dead = session(on: Wire(error: UnixSocketTransportError.closed))
        let slot = PeerRelayCurrentSessionSlot(dead)
        var shared = sender(slot, reconnects: false)
        var owned = sender(slot)
        let started = now
        do {
            try await shared.send(Data("a".utf8), readAtNs: started, on: dead) { _, _ in }
            XCTFail("the send must fail")
        } catch {}
        slot.clear()
        do {
            try await owned.send(Data("a".utf8), readAtNs: started, on: dead) { _, _ in }
            XCTFail("the send must fail")
        } catch {}
        XCTAssertLessThan(now - started, 1_000_000_000)
    }
}

final class RelayTelemetryStoreTests: XCTestCase {
    func testHostInputPathTelemetryMapsOnlyWhenSchemaIsPresent() {
        let store = RelayTelemetryStore()
        let surfaceID = Data(repeating: 0xA5, count: 16)
        var surface = Termmesh_Peer_V1_RelaySurfaceTelemetry()
        surface.surfaceID = surfaceID
        surface.inputPath.schemaVersion = 1
        surface.inputPath.completedCount = 3
        surface.inputPath.receiveToInjectN = 3
        surface.inputPath.receiveToInjectP50Ns = 2_000_000
        surface.inputPath.receiveToInjectP95Ns = 4_000_000
        surface.inputPath.receiveToInjectP99Ns = 5_000_000
        surface.inputPath.receiveToInjectMaxNs = 6_000_000
        var sample = Termmesh_Peer_V1_RelayTelemetry()
        sample.surfaces = [surface]
        store.record(sample, surfaceID: surfaceID)

        let path = store.status()["host_input_path"] as? [String: Any]
        XCTAssertEqual(path?["scope"] as? String, "next_raw_output_after_input")
        XCTAssertEqual(path?["completed_count"] as? UInt64, 3)
        XCTAssertEqual((path?["receive_to_inject"] as? [String: Any])?["p50_ms"] as? Double, 2)
    }

    func testHostAggregateDropsStaySeparateFromViewerGapsAndResetOnReconnect() {
        let store = RelayTelemetryStore()
        let surfaceID = Data(repeating: 0xA5, count: 16)
        var surface = Termmesh_Peer_V1_RelaySurfaceTelemetry()
        surface.surfaceID = surfaceID
        surface.producedChunks = 7
        surface.hostAggregateDroppedBytes = 48
        var sample = Termmesh_Peer_V1_RelayTelemetry()
        sample.surfaces = [surface]
        sample.transportEagainCount = 3
        sample.transportWaitNsTotal = 240
        sample.transportWaitNsMax = 96
        sample.transportTimeoutCount = 2

        store.record(sample, surfaceID: Data(repeating: 0xB6, count: 16))
        let mismatched = store.status()
        XCTAssertEqual(mismatched["remote_supported"] as? Bool, false)
        XCTAssertNil(mismatched["transport_eagain_count"])
        XCTAssertNil(mismatched["transport_wait_ns_total"])
        XCTAssertNil(mismatched["transport_wait_ns_max"])
        XCTAssertNil(mismatched["transport_timeout_count"])

        store.record(sample, surfaceID: surfaceID)
        store.noteGap(bytes: 12)
        let mapped = store.status()
        XCTAssertEqual(mapped["remote_supported"] as? Bool, true)
        XCTAssertEqual(mapped["host_aggregate_dropped_bytes"] as? UInt64, 48)
        XCTAssertEqual(mapped["receiver_gap_bytes_total"] as? UInt64, 12)
        XCTAssertEqual(mapped["transport_eagain_count"] as? UInt64, 3)
        XCTAssertEqual(mapped["transport_wait_ns_total"] as? UInt64, 240)
        XCTAssertEqual(mapped["transport_wait_ns_max"] as? UInt64, 96)
        XCTAssertEqual(mapped["transport_timeout_count"] as? UInt64, 2)

        store.resetRemote()
        let afterReplacement = store.status()
        XCTAssertEqual(afterReplacement["remote_supported"] as? Bool, false)
        XCTAssertNil(afterReplacement["host_aggregate_dropped_bytes"])
        XCTAssertNil(afterReplacement["transport_eagain_count"])
        XCTAssertNil(afterReplacement["transport_wait_ns_total"])
        XCTAssertNil(afterReplacement["transport_wait_ns_max"])
        XCTAssertNil(afterReplacement["transport_timeout_count"])
        XCTAssertEqual(afterReplacement["receiver_gap_bytes_total"] as? UInt64, 12)

    }
}

final class PeerInputPathTelemetrySettingTests: XCTestCase {
    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: PeerFederationSettings.inputPathTelemetryKey)
        super.tearDown()
    }

    func testMeasurementIsOffUnlessTheUserTurnsItOn() {
        UserDefaults.standard.removeObject(forKey: PeerFederationSettings.inputPathTelemetryKey)
        XCTAssertFalse(PeerFederationSettings.inputPathTelemetryEnabled)
        UserDefaults.standard.set(true, forKey: PeerFederationSettings.inputPathTelemetryKey)
        XCTAssertTrue(PeerFederationSettings.inputPathTelemetryEnabled)
    }
}

final class PeerInputPathLatencyTrackerTests: XCTestCase {
    func testDisabledTrackerRecordsNothing() {
        let tracker = PeerInputPathLatencyTracker()
        tracker.recordReceived(at: 100)
        tracker.recordInjected(afterRawBoundary: 10, at: 120)
        tracker.observeRawCallback(boundary: 11, at: 150)
        tracker.observeDelivery(boundary: 11, at: 190)
        XCTAssertNil(tracker.snapshot())
    }

    func testEnablingClearsTheWindowMeasuredWhileDisabled() {
        let tracker = PeerInputPathLatencyTracker()
        tracker.refresh(enabled: true)
        tracker.recordReceived(at: 100)
        tracker.refresh(enabled: false)
        tracker.refresh(enabled: true)
        XCTAssertEqual(tracker.snapshot()?.pendingCount, 0)
    }

    func testOrderedTimingCompletesAndInvalidationClearsPending() {
        let tracker = PeerInputPathLatencyTracker()
        tracker.refresh(enabled: true)
        tracker.recordReceived(at: 100)
        tracker.recordInjected(afterRawBoundary: 10, at: 120)
        tracker.observeRawCallback(boundary: 11, at: 150)
        tracker.observeDelivery(boundary: 11, at: 190)
        var snapshot = tracker.snapshot()
        XCTAssertEqual(snapshot?.completedCount, 1)
        XCTAssertEqual(snapshot?.receiveToInjectP50Ns, 20)
        XCTAssertEqual(snapshot?.injectToRawCallbackP50Ns, 30)
        XCTAssertEqual(snapshot?.rawCallbackToPtyDataSendP50Ns, 40)
        XCTAssertEqual(snapshot?.receiveToPtyDataSendP50Ns, 90)

        tracker.recordReceived(at: 200)
        tracker.recordInjected(afterRawBoundary: 11, at: 210)
        tracker.invalidate()
        snapshot = tracker.snapshot()
        XCTAssertEqual(snapshot?.pendingCount, 0)
        XCTAssertEqual(snapshot?.invalidatedCount, 1)
    }

    func testCapacityOverflowIsBounded() {
        let tracker = PeerInputPathLatencyTracker()
        tracker.refresh(enabled: true)
        for value in 0...512 {
            tracker.recordReceived(at: UInt64(value))
        }
        let snapshot = tracker.snapshot()
        XCTAssertEqual(snapshot?.pendingCount, 512)
        XCTAssertEqual(snapshot?.overflowCount, 1)
    }
}

final class PeerMirrorLayoutRecoveryPolicyTests: XCTestCase {
    func testOnlyReadyRecoveryMayClearTheDegradedOverlay() {
        XCTAssertTrue(PeerMirrorLayoutRecoveryState.ready.presentsAsReady)
        XCTAssertFalse(PeerMirrorLayoutRecoveryState.opening.presentsAsReady)
        XCTAssertFalse(
            PeerMirrorLayoutRecoveryState.degraded(
                missingPaneCount: 1, attempt: 1
            ).presentsAsReady
        )
        XCTAssertFalse(
            PeerMirrorLayoutRecoveryState.failed(
                missingPaneCount: 1
            ).presentsAsReady
        )
    }

    func test_missingLeavesRetryWithBoundedBackoffThenFail() {
        XCTAssertEqual(
            PeerMirrorLayoutRecoveryPolicy.action(
                missingPaneCount: 2, completedAttempts: 0, isCancelled: false
            ),
            .retry(afterNanoseconds: 500_000_000)
        )
        XCTAssertEqual(
            PeerMirrorLayoutRecoveryPolicy.action(
                missingPaneCount: 1, completedAttempts: 2, isCancelled: false
            ),
            .retry(afterNanoseconds: 2_000_000_000)
        )
        XCTAssertEqual(
            PeerMirrorLayoutRecoveryPolicy.action(
                missingPaneCount: 1, completedAttempts: 3, isCancelled: false
            ),
            .failed
        )
    }

    func test_completeOrCancelledRecoveryDoesNotScheduleRetry() {
        XCTAssertEqual(
            PeerMirrorLayoutRecoveryPolicy.action(
                missingPaneCount: 0, completedAttempts: 0, isCancelled: false
            ),
            .ready
        )
        XCTAssertEqual(
            PeerMirrorLayoutRecoveryPolicy.action(
                missingPaneCount: 1, completedAttempts: 0, isCancelled: true
            ),
            .abandon
        )
    }

    /// A pass that threw stopped part-way, so a complete-looking pane map is
    /// not proof of readiness: the leaf keys are inserted as panes spawn, and
    /// a throw after the last insert is indistinguishable from success.
    /// Reporting `.ready` there retired the recovery loop on the one path it
    /// exists for and latched the mirror's overlay with nothing armed.
    func test_failedPassOwesARetryEvenWithNoMissingPanes() {
        XCTAssertEqual(
            PeerMirrorLayoutRecoveryPolicy.action(
                missingPaneCount: 0, completedAttempts: 0,
                isCancelled: false, passFailed: true
            ),
            .retry(afterNanoseconds: 500_000_000)
        )
        XCTAssertEqual(
            PeerMirrorLayoutRecoveryPolicy.action(
                missingPaneCount: 0, completedAttempts: 1,
                isCancelled: false, passFailed: true
            ),
            .retry(afterNanoseconds: 1_000_000_000)
        )
    }

    /// The failed-pass allowance stays bounded by the same backoff table, so
    /// a permanently failing apply ends in `.failed` rather than retrying for
    /// the life of the window.
    func test_failedPassStillStopsAtTheRetryBudget() {
        XCTAssertEqual(
            PeerMirrorLayoutRecoveryPolicy.action(
                missingPaneCount: 0, completedAttempts: 3,
                isCancelled: false, passFailed: true
            ),
            .failed
        )
    }

    /// Cancellation outranks a failed pass: a superseded apply must not arm a
    /// retry for a generation that no longer owns the mirror.
    func test_cancellationOutranksAFailedPass() {
        XCTAssertEqual(
            PeerMirrorLayoutRecoveryPolicy.action(
                missingPaneCount: 0, completedAttempts: 0,
                isCancelled: true, passFailed: true
            ),
            .abandon
        )
    }

    func test_missingSurfaceIDsPreservesSuccessfulPanes() {
        let present = Data([0x01])
        let missing = Data([0x02])
        XCTAssertEqual(
            PeerMirrorLayoutRecoveryPolicy.missingSurfaceIDs(
                required: [present, missing], spawned: [present]
            ),
            [missing]
        )
    }

    func test_staleOrTornDownGenerationCannotResurrectRetry() {
        XCTAssertTrue(PeerMirrorLayoutRecoveryPolicy.mayContinue(
            expectedGeneration: 7, currentGeneration: 7,
            isCancelled: false, isTornDown: false
        ))
        XCTAssertFalse(PeerMirrorLayoutRecoveryPolicy.mayContinue(
            expectedGeneration: 7, currentGeneration: 8,
            isCancelled: false, isTornDown: false
        ))
        XCTAssertFalse(PeerMirrorLayoutRecoveryPolicy.mayContinue(
            expectedGeneration: 7, currentGeneration: 7,
            isCancelled: false, isTornDown: true
        ))
        // A cancelled task may not continue even at the current generation
        // — the case the reconnect guard relied on and nothing covered.
        XCTAssertFalse(
            PeerMirrorLayoutRecoveryPolicy.mayContinue(
                expectedGeneration: 7, currentGeneration: 7,
                isCancelled: true, isTornDown: false
            )
        )
    }
}

final class PeerPaneSessionTests: XCTestCase {

    private func rosterWorkspace(
        cwd: String?, busy: Bool = false, title: String = "work", surfaces: Set<Data> = [Data([2])]
    ) -> WorkspaceSummary {
        WorkspaceSummary(
            id: Data([1]), title: title, hostSockPath: "/tmp/peer.sock", windowID: Data([9]),
            windowTitle: "w", isDefault: true, paneCount: 1, surfaceCount: surfaces.count, busyCount: busy ? 1 : 0,
            panes: [RemotePaneSummary(
                id: Data([2]), surfaceIDs: surfaces, title: title,
                workingDirectoryPath: cwd, workingDirectoryName: cwd.map { ($0 as NSString).lastPathComponent },
                projectRootPath: nil, tabCount: surfaces.count, columns: 80, rows: 24, isBusy: busy
            )]
        )
    }

    /// A `cd` rewrites a pane's folder and, through the prompt, its title in
    /// one push; neither may cost every viewer a team-roster reconnect.
    func test_rosterKeepsStructure_ignoresFoldersTitlesAndBusyButNotTabs() {
        let before = [rosterWorkspace(cwd: "/work/x-kit", title: "~/work/x-kit")]
        XCTAssertTrue(workspaceRosterKeepsStructure(
            previous: before, next: [rosterWorkspace(cwd: "/work/agentic", busy: true, title: "~/work/agentic")]
        ))
        XCTAssertFalse(workspaceRosterKeepsStructure(
            previous: before, next: [rosterWorkspace(cwd: "/work/x-kit", surfaces: [Data([2]), Data([3])])]
        ), "a new tab may be a team member")
        XCTAssertFalse(workspaceRosterKeepsStructure(
            previous: before, next: [rosterWorkspace(cwd: "/work/x-kit", surfaces: [Data([3])])]
        ), "one tab closed and another opened in the same push")
        XCTAssertFalse(workspaceRosterKeepsStructure(previous: before, next: []), "a closed workspace")
        XCTAssertFalse(workspaceRosterKeepsStructure(previous: nil, next: before), "the first roster must refresh teams")
    }

    @MainActor
    func testConnectTimeoutCancelsTheAttemptAndRejectsAStaleTimeout() async {
        let store = RemoteHostStore.shared
        let hostID = "connection-timeout-\(UUID())"
        var host = HostEntry(
            id: hostID, displayName: hostID, connectionState: .connecting,
            workspaces: [], activeSockPath: "", sshTarget: nil, remoteSockPath: nil
        )
        host.connectionPhase = .openingTunnel
        host.connectionStartedAt = Date()
        defer { store.removePeerShellCleanupCacheForTesting(hostID: hostID) }
        let attempt = Task<Void, Never> { try? await Task.sleep(nanoseconds: 60_000_000_000) }
        let attemptID = UUID()
        store.installConnectingHostForTesting(host, attemptID: attemptID, task: attempt)
        store.timeoutConnectingHost(host, attemptID: attemptID)
        XCTAssertTrue(attempt.isCancelled)
        guard case .failed(let reason) = store.hosts[hostID]?.connectionState else {
            XCTFail("timeout must end the connecting state")
            return
        }
        XCTAssertTrue(reason.contains("Opening SSH tunnel"))
        XCTAssertNil(store.hosts[hostID]?.connectionPhase)
        XCTAssertNil(store.hosts[hostID]?.connectionStartedAt)
        _ = await attempt.value

        let replacement = Task<Void, Never> { try? await Task.sleep(nanoseconds: 60_000_000_000) }
        store.installConnectingHostForTesting(host, attemptID: UUID(), task: replacement)
        store.timeoutConnectingHost(host, attemptID: attemptID)
        XCTAssertFalse(replacement.isCancelled)
        XCTAssertEqual(store.hosts[hostID]?.connectionState, .connecting)
        store.cancelConnectingHost(host)
        _ = await replacement.value
    }

    @MainActor
    func testConnectionProgressChangesTheHostSnapshotAndClearsWithTheRoute() {
        let baseline = HostEntry(
            id: "progress-test", displayName: "progress-test", connectionState: .connecting,
            workspaces: [], activeSockPath: "", sshTarget: "test.invalid", remoteSockPath: ""
        )
        var host = baseline
        host.connectionStartedAt = Date()
        host.connectionPhase = .discoveringSocket
        XCTAssertNotEqual(host, baseline)
        let discovering = host
        host.connectionPhase = .openingTunnel
        XCTAssertNotEqual(host, discovering)
        host.clearServingMetadata()
        XCTAssertNil(host.connectionPhase)
        XCTAssertNil(host.connectionStartedAt)
    }

    @MainActor
    func testReconnectRetiresTheDiscoveredKeyWithSharedWaiters() async throws {
        let registry = PeerPaneHostRegistry.shared
        let store = RemoteHostStore.shared
        let hostID = "retry-discovered-\(UUID())"
        let spec = PeerPaneHostSpec.ssh(target: "test.invalid", remoteSockPath: "/tmp/retry.sock", port: nil, identityFile: nil)
        let waiter = UUID()
        var startEntered = false
        var startCancelled = false
        registry.startDelayForTests = { _ in
            startEntered = true
            do { try await Task.sleep(for: .seconds(30)) } catch { startCancelled = Task.isCancelled }
        }
        let row = Task<Void, Never> {
            if let lease = try? await registry.acquire(spec, waiter: waiter) { registry.release(lease) }
        }
        let sibling = Task<Void, Never> {
            if let lease = try? await registry.acquire(spec) { registry.release(lease) }
        }
        defer {
            row.cancel()
            sibling.cancel()
            registry.disconnectTransport(for: spec.hostKey)
            registry.startDelayForTests = nil
            store.removePeerShellCleanupCacheForTesting(hostID: hostID)
        }
        let ready = await waitFor { startEntered && registry.pendingWaiterCountForTests(for: spec.hostKey) == 2 }
        XCTAssertTrue(ready)
        let host = HostEntry(
            id: hostID, displayName: hostID, connectionState: .connecting,
            workspaces: [], activeSockPath: "", sshTarget: nil, remoteSockPath: nil
        )
        store.installConnectingHostForTesting(host, attemptID: waiter, task: row, leaseKey: spec.hostKey)
        XCTAssertFalse(store.reconnectHost(host).started)
        let cancelled = await waitFor { startCancelled }
        XCTAssertTrue(cancelled, "Retry must retire the discovered transport even when another waiter still uses it")
        XCTAssertEqual(registry.pendingWaiterCountForTests(for: spec.hostKey), 0)
        row.cancel()
        sibling.cancel()
        await row.value
        await sibling.value
    }


    func test_cleanupProjectsBecomeEligibleOnlyWhenEveryLiveSurfaceIsSelected() {
        let a = Data([1])
        let b = Data([2])
        let ids: Set<Data> = [a, b]

        let partial = TeamOrchestrator.projectCleanupState(
            liveSurfaceCount: 2,
            projectSurfaceIDs: ids,
            selectedPaneIDs: [a]
        )
        XCTAssertEqual(partial.0, .live)
        XCTAssertEqual(partial.1, 1)

        let complete = TeamOrchestrator.projectCleanupState(
            liveSurfaceCount: 2,
            projectSurfaceIDs: ids,
            selectedPaneIDs: ids
        )
        XCTAssertEqual(complete.0, .closesWithSelectedPanes)
        XCTAssertEqual(complete.1, 0)
    }

    func test_cleanupDeadProjectDoesNotNeedPaneSelection() {
        let state = TeamOrchestrator.projectCleanupState(
            liveSurfaceCount: 0,
            projectSurfaceIDs: [Data([1])],
            selectedPaneIDs: []
        )
        XCTAssertEqual(state.0, .dead)
        XCTAssertEqual(state.1, 0)
    }

    @MainActor
    func test_cleanupDoesNotResetProjectsAfterPartialPaneClose() async throws {
        let host = HostEntry(
            id: "host", displayName: "host", connectionState: .connected,
            workspaces: [], activeSockPath: "/tmp/missing", sshTarget: nil,
            remoteSockPath: "/tmp/missing"
        )
        let result = try await TeamOrchestrator.shared.cleanPeerState(
            host: host,
            paneIDs: [Data([1])],
            projectIDs: ["team:must-not-reset"],
            force: false
        )
        XCTAssertEqual(result.closedPanes, 0)
        XCTAssertEqual(result.resetProjects, 0)
        XCTAssertEqual(result.failedProjects.count, 1)
        XCTAssertTrue(result.failedProjects[0].hasPrefix("panes:"))
    }

    func test_cleanupProjectIdentityIncludesItsHost() {
        XCTAssertTrue(TeamOrchestrator.cleanupProjectMatchesLocalTeam(
            projectID: "team:shared",
            hostKey: "host-a",
            localProjectID: "team:shared",
            localHostKey: "host-a"
        ))
        XCTAssertFalse(TeamOrchestrator.cleanupProjectMatchesLocalTeam(
            projectID: "team:shared",
            hostKey: "host-a",
            localProjectID: "team:shared",
            localHostKey: "host-b"
        ))
    }

    func test_stateOnlyProjectRemovalNeverSelectsFilesystemLocations() {
        let locations = [
            TeamOrchestrator.Team.RemoteProjectLocation(
                hostKey: "ssh:host", path: "/srv/project", owned: false
            ),
            TeamOrchestrator.Team.RemoteProjectLocation(
                hostKey: "ssh:host", path: "/srv/project-worktree", owned: true
            ),
        ]

        XCTAssertTrue(
            TeamOrchestrator.projectLocationsForFilesystemDeletion(
                locations, removalScope: .stateOnly
            ).isEmpty
        )
    }

    func test_localStateOnlyRemovalDoesNotRequireRemoteManifest() {
        XCTAssertFalse(TeamOrchestrator.stateOnlyRemovalNeedsRemoteManifest(
            leaderEndpoint: .local
        ))
        XCTAssertTrue(TeamOrchestrator.stateOnlyRemovalNeedsRemoteManifest(
            leaderEndpoint: .peer(hostKey: "host")
        ))
    }

    func test_fullDeleteProjectRemovalKeepsExistingOwnedLocationBehavior() {
        let source = TeamOrchestrator.Team.RemoteProjectLocation(
            hostKey: "ssh:host", path: "/srv/project", owned: false
        )
        let worktree = TeamOrchestrator.Team.RemoteProjectLocation(
            hostKey: "ssh:host", path: "/srv/project-worktree", owned: true
        )

        XCTAssertEqual(
            TeamOrchestrator.projectLocationsForFilesystemDeletion(
                [source, worktree], removalScope: .fullDelete
            ),
            [worktree]
        )
    }

    /// The notice a relay pane shows when its remote shell exits: the exit
    /// code, or the signal when one ended it.
    func testSurfaceExitNoticeNamesTheCodeOrTheSignal() {
        XCTAssertEqual(
            Workspace.remoteShellExitNotice(exitCode: 3, signal: 0, reason: "exited"),
            "Remote shell exited (exit code 3)"
        )
        XCTAssertEqual(
            Workspace.remoteShellExitNotice(exitCode: 0, signal: 9, reason: "signaled"),
            "Remote shell ended by signal 9"
        )
    }

    /// A host that cannot know the code (a Mac app host, whose shells run
    /// under `login`) reports `unknown`; the pane must not claim "exit code 0".
    func testSurfaceExitNoticeOmitsAnUnknownCode() {
        XCTAssertEqual(
            Workspace.remoteShellExitNotice(exitCode: 0, signal: 0, reason: "unknown"),
            "Remote shell exited"
        )
    }

    /// Ghostty waits on `login`, not on the shell, so its exit code is not
    /// the shell's: the Mac host reports it as unknown.
    func testMacHostReportsGhosttyChildExitAsUnknown() {
        for code: UInt32 in [0, 3, 255] {
            XCTAssertEqual(
                PtyTapHub.surfaceExit(ghosttyChildExitCode: code),
                PeerSurfaceExit(exitCode: 0, signal: 0, reason: "unknown")
            )
        }
    }

    func testPaneHealthRequiresStartupBeforeTransportCanBeLive() {
        XCTAssertEqual(
            PeerPaneSession.derivePaneHealth(
                startupState: .pending, relayLiveness: .live, isTorndown: false
            ),
            .pending
        )
        XCTAssertEqual(
            PeerPaneSession.derivePaneHealth(
                startupState: .starting, relayLiveness: .live, isTorndown: false
            ),
            .starting
        )
        XCTAssertEqual(
            PeerPaneSession.derivePaneHealth(
                startupState: .started, relayLiveness: .live, isTorndown: false
            ),
            .live
        )
    }

    func testPaneHealthPreservesReconnectFailureAndTeardownStates() {
        XCTAssertEqual(
            PeerPaneSession.derivePaneHealth(
                startupState: .started, relayLiveness: .reconnecting, isTorndown: false
            ),
            .reconnecting
        )
        XCTAssertEqual(
            PeerPaneSession.derivePaneHealth(
                startupState: .failed, relayLiveness: .live, isTorndown: false
            ),
            .failed
        )
        XCTAssertEqual(
            PeerPaneSession.derivePaneHealth(
                startupState: .pending, relayLiveness: .live, isTorndown: true
            ),
            .ended
        )
    }

    func testCallbackPaneHealthUsesTransportInsteadOfHelperStartupLatch() {
        XCTAssertEqual(
            PeerPaneSession.derivePaneHealth(
                startupState: .pending, relayLiveness: .live, isTorndown: false,
                requiresRelayStartup: false
            ),
            .live
        )
        XCTAssertEqual(
            PeerPaneSession.derivePaneHealth(
                startupState: .pending, relayLiveness: .reconnecting, isTorndown: false,
                requiresRelayStartup: false
            ),
            .reconnecting
        )
    }

    func testUnmountedTerminalIsRetryableUnavailableForRemoteAndLocalPendingStates() {
        XCTAssertEqual(
            TerminalController.terminalSurfaceUnavailablePolicy(relayStartupState: .pending),
            TerminalController.TerminalSurfaceUnavailablePolicy(
                code: "unavailable", retryable: true, startupState: "pending"
            )
        )
        XCTAssertEqual(
            TerminalController.terminalSurfaceUnavailablePolicy(relayStartupState: nil),
            TerminalController.TerminalSurfaceUnavailablePolicy(
                code: "unavailable", retryable: true, startupState: "mounting"
            )
        )
    }

    func testForceDisconnectRequiresLiteralTrueConfirmation() {
        XCTAssertFalse(TerminalController.peerForceDisconnectConfirmed(nil))
        XCTAssertFalse(TerminalController.peerForceDisconnectConfirmed(false))
        XCTAssertTrue(TerminalController.peerForceDisconnectConfirmed(true))
    }

    @MainActor
    private func cleanupRepairFixture(
        teamName: String, teamUUIDs: [String]
    ) {
        TeamOrchestrator.shared.teams.removeValue(forKey: teamName)
        TeamDataStore.shared.unregisterTeam(teamName)
        TeamDataStore.shared.drainBoardIOForTests()
        for teamUUID in Set(teamUUIDs) {
            try? FileManager.default.removeItem(
                at: TeamDataStore.boardFileURL(teamUuid: teamUUID)
                    .deletingLastPathComponent()
            )
        }
    }

    func testCollaborationRepairUsesLifecycleTimeoutWithoutChangingOrdinaryCommands() {
        XCTAssertEqual(
            TerminalController.teamCommandTimeoutSeconds(
                method: "team.repair_collaboration", agentCount: 4
            ),
            240
        )
        XCTAssertEqual(
            TerminalController.teamCommandTimeoutSeconds(
                method: "team.send", agentCount: 4
            ),
            6.5
        )
    }

    private func conflictRecord(
        name: String = "xm",
        projectID: String? = "team:one",
        hostKey: String? = "ssh:mac-sub",
        path: String = "/work/xm",
        location: TeamOrchestrator.ProjectConflictLocation,
        leaderReady: Bool = true
    ) -> TeamOrchestrator.ProjectConflictRecord {
        .init(
            name: name,
            identity: .init(
                projectID: projectID, hostKey: hostKey, workingDirectory: path
            ),
            location: location, teamName: name, leaderReady: leaderReady,
            failureDescription: leaderReady ? nil : "leader failed"
        )
    }

    /// #389/#462: a name held by a record another installation published must
    /// have a way out of New Project, and only while nothing behind it runs.
    func testStaleRemoteRecordRepairIsOfferedOnlyForAnotherOwnersDeadRecord() {
        let remote = TeamOrchestrator.ProjectConflictLocation.remote(
            hostKey: "ssh:mac-sub", hostName: "mac-sub"
        )
        func record(
            owned: Bool, leaderReady: Bool, leaderKnown: Bool, projectID: String? = "team:one"
        ) -> TeamOrchestrator.ProjectConflictRecord {
            var candidate = conflictRecord(projectID: projectID, location: remote, leaderReady: leaderReady)
            candidate.presentationOwnedByRequester = owned
            candidate.leaderProcessActiveKnown = leaderKnown
            return candidate
        }

        // The case the issue is about: another owner, leader long gone.
        XCTAssertTrue(record(owned: false, leaderReady: false, leaderKnown: true).canRepairStaleRemoteRecord)
        // A surface with no foreground probe is not proof of live work.
        XCTAssertTrue(record(owned: false, leaderReady: true, leaderKnown: false).canRepairStaleRemoteRecord)
        // A leader the host confirms is running is work to open, not to reclaim.
        XCTAssertFalse(record(owned: false, leaderReady: true, leaderKnown: true).canRepairStaleRemoteRecord)
        // Our own record has the owner-authorized delete instead.
        XCTAssertFalse(record(owned: true, leaderReady: false, leaderKnown: true).canRepairStaleRemoteRecord)
        XCTAssertTrue(record(owned: true, leaderReady: false, leaderKnown: true).canDeleteOwnedRemoteRecord)
        // Without an exact Project ID there is nothing exact to remove.
        XCTAssertFalse(
            record(owned: false, leaderReady: false, leaderKnown: true, projectID: nil)
                .canRepairStaleRemoteRecord
        )
        // Local collisions are a different lifecycle entirely.
        var local = conflictRecord(location: .detached(workspaceID: UUID()), leaderReady: false)
        local.leaderProcessActiveKnown = true
        XCTAssertFalse(local.canRepairStaleRemoteRecord)
    }

    func testProjectNameConflictClassifiesExactLiveAndDetached() {
        let identity = TeamOrchestrator.ProjectCreationIdentity(
            projectID: "team:one", hostKey: "ssh:mac-sub",
            workingDirectory: "/work/xm"
        )
        let live = conflictRecord(
            location: .otherWindow(windowID: UUID(), workspaceID: UUID())
        )
        guard case .exactLive(let selected) = TeamOrchestrator.classifyProjectNameConflict(
            requestedName: " XM ", requestedIdentity: identity, candidates: [live]
        ) else { return XCTFail("exact live Project was not selected") }
        XCTAssertEqual(selected.identity.projectID, "team:one")

        let detached = conflictRecord(location: .detached(workspaceID: UUID()))
        guard case .exactDetached = TeamOrchestrator.classifyProjectNameConflict(
            requestedName: "xm", requestedIdentity: identity, candidates: [detached]
        ) else { return XCTFail("detached exact Project was not selected") }
    }

    func testProjectNameConflictClassifiesIncompleteExactAttempt() {
        let identity = TeamOrchestrator.ProjectCreationIdentity(
            projectID: "team:one", hostKey: nil, workingDirectory: "/work/xm"
        )
        let incomplete = conflictRecord(
            hostKey: nil, location: .currentWindow(windowID: nil, workspaceID: UUID()),
            leaderReady: false
        )
        guard case .incomplete = TeamOrchestrator.classifyProjectNameConflict(
            requestedName: "xm", requestedIdentity: identity, candidates: [incomplete]
        ) else { return XCTFail("failed exact attempt was not classified incomplete") }
    }

    func testProjectNameConflictRejectsSameNameDifferentIdentity() {
        let requested = TeamOrchestrator.ProjectCreationIdentity(
            projectID: "team:new", hostKey: "ssh:mac-sub",
            workingDirectory: "/work/xm"
        )
        let local = conflictRecord(
            location: .currentWindow(windowID: nil, workspaceID: UUID())
        )
        guard case .localNameCollision = TeamOrchestrator.classifyProjectNameConflict(
            requestedName: "xm", requestedIdentity: requested, candidates: [local]
        ) else { return XCTFail("local name collision was not reported") }

        let remote = conflictRecord(
            location: .remote(hostKey: "ssh:mac-sub", hostName: "mac-sub")
        )
        guard case .remoteNameCollision = TeamOrchestrator.classifyProjectNameConflict(
            requestedName: "xm", requestedIdentity: requested, candidates: [remote]
        ) else { return XCTFail("remote name collision was not reported") }
    }

    func testRemoteCollisionOffersDeletionOnlyForOwnedRemoteRecordsWithProjectID() {
        var remote = conflictRecord(
            location: .remote(hostKey: "ssh:mac-sub", hostName: "mac-sub")
        )
        XCTAssertFalse(remote.canDeleteOwnedRemoteRecord, "foreign records need host-side cleanup")
        XCTAssertTrue(remote.canOpenRemoteProject, "a remote manifest with an exact ID is adoptable")

        remote.presentationOwnedByRequester = true
        XCTAssertTrue(remote.canDeleteOwnedRemoteRecord)

        remote.leaderProcessActiveKnown = true
        remote.leaderReady = true
        XCTAssertFalse(remote.canDeleteOwnedRemoteRecord, "a running leader is live work, not a leftover")
        remote.leaderReady = false
        XCTAssertTrue(remote.canDeleteOwnedRemoteRecord, "a known-idle leader shell may be cleaned up")
        remote.leaderProcessActiveKnown = false

        remote.identity = .init(hostKey: "ssh:mac-sub", workingDirectory: "/work/xm")
        XCTAssertFalse(remote.canDeleteOwnedRemoteRecord, "deletion needs an exact Project ID")
        XCTAssertFalse(remote.canOpenRemoteProject, "opening needs an exact Project ID")

        var local = conflictRecord(location: .detached(workspaceID: UUID()))
        local.presentationOwnedByRequester = true
        XCTAssertFalse(local.canDeleteOwnedRemoteRecord, "local lifecycle uses normal teardown")
    }

    func testProjectNameConflictPrefersExactProjectOverDifferentIdentity() {
        let requested = TeamOrchestrator.ProjectCreationIdentity(
            projectID: "team:one", hostKey: "ssh:mac-sub",
            workingDirectory: "/work/xm"
        )
        let exact = conflictRecord(
            projectID: "team:one",
            location: .currentWindow(windowID: nil, workspaceID: UUID())
        )
        let duplicateRemote = conflictRecord(
            projectID: "team:two",
            location: .remote(hostKey: "ssh:mac-sub", hostName: "mac-sub")
        )

        guard case .exactLive(let selected) =
            TeamOrchestrator.classifyProjectNameConflict(
                requestedName: "xm", requestedIdentity: requested,
                candidates: [exact, duplicateRemote]
            )
        else {
            return XCTFail(
                "an exact Project was hidden behind a same-name remote record"
            )
        }
        XCTAssertEqual(selected.identity.projectID, "team:one")
    }

    // MARK: - Which owner a same-name collision reports
    //
    // `projectConflictRecords` builds candidates in a fixed order: local teams
    // first (their location is `.currentWindow`/`.otherWindow`/`.detached`,
    // never `.remote`, because it is decided by whether a local window shows
    // them — not by where the leader runs), then those teams' remote-checkout
    // aliases, which keep the local location, and only then remote manifests.
    // Picking "the first match" therefore reports a local record whenever one
    // exists, hiding a remote manifest that owns the same name — and remote is
    // the record with a detail view and the `canDeleteOwnedRemoteRecord`
    // cleanup, while a local Project is already visible in the sidebar.
    //
    // Reported from the field: creating a Project from an EXISTING folder on a
    // remote host was blocked as "A different local Project already uses this
    // name", with only "Use “eBPF 2”" offered, while the actual owner was a
    // leftover remote manifest the user could not see or delete.

    /// The requested identity a creation form actually builds: no project ID
    /// yet, host and path from the chosen source (`ProjectCreationFlow
    /// .projectIdentity`). Getting this wrong would make the test exercise the
    /// project-ID branch instead of the path branch.
    private func newProjectIdentity(
        hostKey: String? = "ssh:builder",
        path: String = "/app/term-mesh/eBPF"
    ) -> TeamOrchestrator.ProjectCreationIdentity {
        .init(hostKey: hostKey, workingDirectory: path)
    }

    func testProjectNameConflictOpensExactDetachedProjectAheadOfRemoteRecord() {
        // Candidate order as `projectConflictRecords` emits it.
        let localLeftover = conflictRecord(
            name: "eBPF", projectID: "team:local", hostKey: "ssh:builder",
            path: "/app/term-mesh/eBPF",
            location: .detached(workspaceID: UUID())
        )
        let remoteLeftover = conflictRecord(
            name: "eBPF", projectID: "team:remote", hostKey: "ssh:builder",
            path: "/app/term-mesh/eBPF",
            location: .remote(hostKey: "ssh:builder", hostName: "builder")
        )

        guard case .exactDetached(let selected) =
            TeamOrchestrator.classifyProjectNameConflict(
                requestedName: "eBPF",
                requestedIdentity: newProjectIdentity(),
                candidates: [localLeftover, remoteLeftover]
            )
        else {
            return XCTFail(
                "an exact detached Project was hidden behind a remote record"
            )
        }
        XCTAssertEqual(selected.identity.projectID, "team:local")
    }

    func testProjectNameConflictOpensExactDetachedProjectRegardlessOfCandidateOrder() {
        // `teams` is a dictionary, so local records arrive in an unspecified
        // order; the answer must not depend on it.
        let local = conflictRecord(
            name: "eBPF", projectID: "team:local", hostKey: "ssh:builder",
            path: "/app/term-mesh/eBPF", location: .detached(workspaceID: UUID())
        )
        let remote = conflictRecord(
            name: "eBPF", projectID: "team:remote", hostKey: "ssh:builder",
            path: "/app/term-mesh/eBPF",
            location: .remote(hostKey: "ssh:builder", hostName: "builder")
        )
        for candidates in [[local, remote], [remote, local]] {
            guard case .exactDetached(let selected) =
                TeamOrchestrator.classifyProjectNameConflict(
                    requestedName: "eBPF",
                    requestedIdentity: newProjectIdentity(),
                    candidates: candidates
                )
            else { return XCTFail("order changed the answer: \(candidates)") }
            XCTAssertEqual(selected.identity.projectID, "team:local")
        }
    }

    func testProjectNameConflictOpensExactProjectAheadOfRemoteLeftover() {
        // The Existing-folder shape: the requested host+path matches a real
        // Project exactly. A stale same-name record must not replace the only
        // action that continues that Project with a rename suggestion.
        let exact = conflictRecord(
            name: "eBPF", projectID: "team:exact", hostKey: "ssh:builder",
            path: "/app/term-mesh/eBPF",
            location: .currentWindow(windowID: nil, workspaceID: UUID())
        )
        let localLeftover = conflictRecord(
            name: "eBPF", projectID: "team:other-local", hostKey: "ssh:builder",
            path: "/app/term-mesh/eBPF-old",
            location: .detached(workspaceID: UUID())
        )
        let remoteLeftover = conflictRecord(
            name: "eBPF", projectID: "team:remote", hostKey: "ssh:builder",
            path: "/app/term-mesh/eBPF",
            location: .remote(hostKey: "ssh:builder", hostName: "builder")
        )

        guard case .exactLive(let selected) =
            TeamOrchestrator.classifyProjectNameConflict(
                requestedName: "eBPF",
                requestedIdentity: newProjectIdentity(),
                candidates: [exact, localLeftover, remoteLeftover]
            )
        else {
            return XCTFail("the exact Project was hidden behind a remote leftover")
        }
        XCTAssertEqual(selected.identity.projectID, "team:exact")
    }

    func testProjectNameConflictTreatsOneProjectsTwoPresentationsAsOneOwner() {
        // A single Project routinely appears twice: its local presentation and
        // the manifest it published on the host it runs on. Same project ID,
        // so it is one owner and there is no collision — Open Existing is the
        // right answer, aimed at the local presentation.
        let workspace = UUID()
        let localPresentation = conflictRecord(
            name: "eBPF", projectID: "team:one", hostKey: "ssh:builder",
            path: "/app/term-mesh/eBPF",
            location: .currentWindow(windowID: nil, workspaceID: workspace)
        )
        let ownManifest = conflictRecord(
            name: "eBPF", projectID: "team:one", hostKey: "ssh:builder",
            path: "/app/term-mesh/eBPF",
            location: .remote(hostKey: "ssh:builder", hostName: "builder")
        )
        for candidates in [[localPresentation, ownManifest], [ownManifest, localPresentation]] {
            guard case .exactLive(let selected) =
                TeamOrchestrator.classifyProjectNameConflict(
                    requestedName: "eBPF",
                    requestedIdentity: newProjectIdentity(),
                    candidates: candidates
                )
            else {
                return XCTFail("a Project's own manifest was read as a rival owner")
            }
            // The local presentation, not the manifest: Open Existing and
            // Resume act on a window, and naming the manifest here would send
            // the user to the wrong one.
            guard case .currentWindow = selected.location else {
                return XCTFail("the manifest was chosen over the local presentation")
            }
        }
    }

    func testProjectNameConflictStaysLocalWhenNoRemoteOwnsTheName() {
        // The preference must not invent a remote owner. With only local
        // records the answer is unchanged, and the local branch is correct:
        // that Project is visible in the sidebar and has a normal teardown.
        let localA = conflictRecord(
            name: "eBPF", projectID: "team:a", hostKey: "ssh:builder",
            path: "/app/term-mesh/eBPF-a", location: .detached(workspaceID: UUID())
        )
        let localB = conflictRecord(
            name: "eBPF", projectID: "team:b", hostKey: "ssh:builder",
            path: "/app/term-mesh/eBPF-b",
            location: .otherWindow(windowID: UUID(), workspaceID: UUID())
        )
        guard case .localNameCollision = TeamOrchestrator.classifyProjectNameConflict(
            requestedName: "eBPF",
            requestedIdentity: newProjectIdentity(),
            candidates: [localA, localB]
        ) else { return XCTFail("an all-local collision must stay local") }
    }

    func testProjectNameConflictPrefersRemoteOnlyAmongActualCollisions() {
        // A remote record with a DIFFERENT name is not a collision at all and
        // must not be dragged in by the preference — the filter runs first.
        let localCollision = conflictRecord(
            name: "eBPF", projectID: "team:local", hostKey: "ssh:builder",
            path: "/app/term-mesh/eBPF-old", location: .detached(workspaceID: UUID())
        )
        let unrelatedRemote = conflictRecord(
            name: "something-else", projectID: "team:remote", hostKey: "ssh:builder",
            path: "/app/other",
            location: .remote(hostKey: "ssh:builder", hostName: "builder")
        )
        guard case .localNameCollision(let selected) =
            TeamOrchestrator.classifyProjectNameConflict(
                requestedName: "eBPF",
                requestedIdentity: newProjectIdentity(),
                candidates: [localCollision, unrelatedRemote]
            )
        else { return XCTFail("an unrelated remote name was treated as the owner") }
        XCTAssertEqual(selected.identity.projectID, "team:local")
    }

    func testProjectNameConflictUsesPathFallbackOnlyOnSameHost() {
        let local = TeamOrchestrator.ProjectCreationIdentity(
            hostKey: nil, workingDirectory: "/work/../work/xm"
        )
        let same = TeamOrchestrator.ProjectCreationIdentity(
            hostKey: nil, workingDirectory: "/work/xm"
        )
        XCTAssertTrue(TeamOrchestrator.projectCreationIdentitiesMatch(local, same))
        XCTAssertFalse(TeamOrchestrator.projectCreationIdentitiesMatch(
            .init(hostKey: "host-a", workingDirectory: "/work/xm"),
            .init(hostKey: "host-b", workingDirectory: "/work/xm")
        ))
    }

    func testProjectNameConflictIgnoresDifferentNames() {
        let result = TeamOrchestrator.classifyProjectNameConflict(
            requestedName: "new", requestedIdentity: .init(),
            candidates: [conflictRecord(location: .detached(workspaceID: UUID()))]
        )
        XCTAssertEqual(result, .none)
    }

    @MainActor
    func testProjectCreationReservationSerializesNormalizedNames() {
        let orchestrator = TeamOrchestrator.shared
        let first = orchestrator.beginProjectCreationReservation(
            name: " XM ", requestID: UUID()
        )
        XCTAssertNotNil(first)
        XCTAssertNil(orchestrator.beginProjectCreationReservation(name: "xm"))
        XCTAssertTrue(orchestrator.hasProjectCreationReservation(name: "xM"))
        if let first {
            XCTAssertTrue(orchestrator.releaseProjectCreationReservation(first))
            XCTAssertFalse(orchestrator.releaseProjectCreationReservation(first))
        }
        let next = orchestrator.beginProjectCreationReservation(name: "xm")
        XCTAssertNotNil(next)
        if let next {
            XCTAssertTrue(orchestrator.releaseProjectCreationReservation(next))
        }
    }

    @MainActor
    func testProjectCreationReservationRejectsWrongOwnerAndReleasesOnce() {
        let orchestrator = TeamOrchestrator.shared
        let owner = UUID()
        let reservation = orchestrator.beginProjectCreationReservation(
            name: "reservation-contract", requestID: owner
        )
        XCTAssertNotNil(reservation)
        guard let reservation else { return }

        let wrong = TeamOrchestrator.ProjectCreationReservation(
            normalizedName: reservation.normalizedName, requestID: UUID()
        )
        XCTAssertFalse(orchestrator.ownsProjectCreationReservation(wrong, teamName: "reservation-contract"))
        XCTAssertFalse(orchestrator.releaseProjectCreationReservation(wrong))
        XCTAssertTrue(orchestrator.ownsProjectCreationReservation(
            reservation, teamName: " RESERVATION-CONTRACT "
        ))
        XCTAssertTrue(orchestrator.releaseProjectCreationReservation(reservation))
        XCTAssertFalse(orchestrator.ownsProjectCreationReservation(
            reservation, teamName: "reservation-contract"
        ))
    }

    func testProjectCreationCollisionRunsNoPersistedStateReset() {
        var resetCount = 0

        XCTAssertFalse(TeamOrchestrator.resetProjectCreationStateIfAuthorized(
            hasNameConflict: true,
            ownsReservation: true,
            reset: { resetCount += 1 }
        ))
        XCTAssertFalse(TeamOrchestrator.resetProjectCreationStateIfAuthorized(
            hasNameConflict: false,
            ownsReservation: false,
            reset: { resetCount += 1 }
        ))
        XCTAssertEqual(resetCount, 0, "rejected creates must preserve existing state")

        XCTAssertTrue(TeamOrchestrator.resetProjectCreationStateIfAuthorized(
            hasNameConflict: false,
            ownsReservation: true,
            reset: { resetCount += 1 }
        ))
        XCTAssertEqual(resetCount, 1, "only the reservation owner may reset stale state")
    }

    func testProjectCreationSuccessHasTypedCreatedIdentity() {
        let workspaceID = UUID()
        let result = ProjectCreationFlow.CreationResult.created(
            teamName: "xm", workspaceID: workspaceID
        )
        XCTAssertEqual(
            result,
            .created(teamName: "xm", workspaceID: workspaceID)
        )
    }

    func testProjectIdentityFollowsSourceInsteadOfLeaderPlacement() {
        let localSource = ProjectSource(
            hostKey: nil, projectPath: "/work/local", gitURL: "",
            isolateAgents: false, kind: .existingFolder
        )
        XCTAssertEqual(
            ProjectCreationFlow.projectIdentity(
                source: localSource,
                leader: ProjectLeader(
                    mode: "codex", model: "gpt-5.6-sol",
                    endpoint: .peer(hostKey: "ssh:mac-sub")
                )
            ),
            .init(hostKey: nil, workingDirectory: "/work/local")
        )

        let remoteSource = ProjectSource(
            hostKey: "ssh:mac-sub", projectPath: "/work/remote", gitURL: "",
            isolateAgents: false, kind: .existingFolder
        )
        XCTAssertEqual(
            ProjectCreationFlow.projectIdentity(
                source: remoteSource,
                leader: ProjectLeader(mode: "repl", model: "", endpoint: .local)
            ),
            .init(hostKey: "ssh:mac-sub", workingDirectory: "/work/remote")
        )
    }

    func testProjectConflictCopyIdentifiesLocationAndExplicitIntent() {
        let otherWindow = conflictRecord(
            location: .otherWindow(windowID: UUID(), workspaceID: UUID())
        )
        XCTAssertTrue(ProjectCreationFlow.conflictDescription(
            .exactLive(otherWindow)
        ).contains("another window"))
        XCTAssertTrue(ProjectCreationFlow.conflictDescription(
            .exactLive(otherWindow)
        ).contains("Open Existing"))

        let detached = conflictRecord(location: .detached(workspaceID: UUID()))
        XCTAssertTrue(ProjectCreationFlow.conflictDescription(
            .exactDetached(detached)
        ).contains("without a window"))

        let remote = conflictRecord(
            location: .remote(hostKey: "ssh:mac-sub", hostName: "mac-sub")
        )
        XCTAssertTrue(ProjectCreationFlow.conflictDescription(
            .remoteNameCollision(remote)
        ).contains("mac-sub"))
        XCTAssertTrue(ProjectCreationFlow.conflictDescription(
            .remoteNameCollision(remote)
        ).contains("Open Existing"))
    }

    func testProjectConflictDebugLocationUsesProductionRecord() {
        let otherWindow = conflictRecord(
            location: .otherWindow(windowID: UUID(), workspaceID: UUID())
        )
        XCTAssertEqual(
            TerminalController.debugProjectConflictLocation(.exactLive(otherWindow)),
            "other_window"
        )
        let remote = conflictRecord(
            location: .remote(hostKey: "ssh:mac-sub", hostName: "mac-sub")
        )
        XCTAssertEqual(
            TerminalController.debugProjectConflictLocation(.remoteNameCollision(remote)),
            "remote:mac-sub"
        )
        XCTAssertEqual(
            TerminalController.debugProjectConflictAction(.remoteNameCollision(remote)),
            "open_existing"
        )
    }

    @MainActor
    func testIncompleteLocalProjectDoesNotReportResumeSuccessFromPaneExistence() async {
        // A missing team is the same safety boundary as a local team whose
        // leader is not ready: Resume must stay failed rather than close the
        // sheet based only on a pane lookup. The live-team branch is exercised
        // by the mac-sub Project E2E where the real workspace exists.
        let resumed = await TeamOrchestrator.shared.resumeIncompleteProjectSetup(
            teamName: "missing-incomplete-project"
        )
        XCTAssertFalse(resumed)
    }

    private func waitForLeaderGateWaiters(
        _ gate: RelayLeaderSessionGate,
        commands: Int,
        heals: Int
    ) async {
        for _ in 0..<1_000 {
            let counts = await gate.waitingCountsForTesting()
            if counts.commands == commands, counts.heals == heals { return }
            await Task.yield()
        }
        let counts = await gate.waitingCountsForTesting()
        XCTFail("gate waiters never reached commands=\(commands), heals=\(heals); got \(counts)")
    }

    func testLeaderSessionGateKeepsHealOutOfInflightCommand() async {
        let gate = RelayLeaderSessionGate()
        let commandAcquired = await gate.acquireCommand()
        XCTAssertTrue(commandAcquired)

        let healAcquired = AsyncFlag()
        let healTask = Task {
            guard await gate.acquireHeal() else { return }
            await healAcquired.set()
            await gate.releaseHeal()
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let healedPrematurely = await healAcquired.read()
        XCTAssertFalse(healedPrematurely)

        await gate.releaseCommand()
        await healTask.value
        let healed = await healAcquired.read()
        XCTAssertTrue(healed)
    }

    func testLeaderSessionGateDoesNotParkNewCommandsBehindHealWaitingOnHungCommand() async {
        let gate = RelayLeaderSessionGate()
        let firstAcquired = await gate.acquireCommand()
        XCTAssertTrue(firstAcquired)

        let healTask = Task {
            guard await gate.acquireHeal() else { return }
            await gate.releaseHeal()
        }
        await waitForLeaderGateWaiters(gate, commands: 0, heals: 1)

        let secondAcquired = await gate.acquireCommand()
        XCTAssertTrue(secondAcquired)
        await gate.releaseCommand()
        await gate.releaseCommand()
        await healTask.value
    }

    func testLeaderSessionGateAllowsConcurrentCommands() async {
        let gate = RelayLeaderSessionGate()
        let firstAcquired = await gate.acquireCommand()
        XCTAssertTrue(firstAcquired)

        let secondCommand = Task { await gate.acquireCommand() }
        let acquired = await secondCommand.value
        XCTAssertTrue(acquired, "one slow leader command must not serialize the next")

        await gate.releaseCommand()
        await gate.releaseCommand()
    }

    func testLeaderSessionGateKeepsNewCommandOutOfHealSwap() async {
        let gate = RelayLeaderSessionGate()
        let healAcquired = await gate.acquireHeal()
        XCTAssertTrue(healAcquired)

        let commandAcquired = AsyncFlag()
        let commandTask = Task {
            guard await gate.acquireCommand() else { return }
            await commandAcquired.set()
            await gate.releaseCommand()
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let commandRanPrematurely = await commandAcquired.read()
        XCTAssertFalse(commandRanPrematurely)

        await gate.releaseHeal()
        await commandTask.value
        let commandRan = await commandAcquired.read()
        XCTAssertTrue(commandRan)
    }

    func testLeaderSessionGateCancelledCommandWaiterDoesNotRunOrBlockHeal() async {
        let gate = RelayLeaderSessionGate()
        let initialHeal = await gate.acquireHeal()
        XCTAssertTrue(initialHeal)
        let commandResult = Task { await gate.acquireCommand() }
        await waitForLeaderGateWaiters(gate, commands: 1, heals: 0)
        commandResult.cancel()
        let cancelledCommand = await commandResult.value
        XCTAssertFalse(cancelledCommand)
        await gate.releaseHeal()
        let nextHeal = await gate.acquireHeal()
        XCTAssertTrue(nextHeal)
        await gate.releaseHeal()
    }

    func testLeaderSessionGateCancelledHealWaiterDoesNotBlockCommands() async {
        let gate = RelayLeaderSessionGate()
        let initialCommand = await gate.acquireCommand()
        XCTAssertTrue(initialCommand)
        let healResult = Task { await gate.acquireHeal() }
        await waitForLeaderGateWaiters(gate, commands: 0, heals: 1)
        healResult.cancel()
        let cancelledHeal = await healResult.value
        XCTAssertFalse(cancelledHeal)
        await gate.releaseCommand()
        let nextCommand = await gate.acquireCommand()
        XCTAssertTrue(nextCommand)
        await gate.releaseCommand()
    }

    @MainActor
    func testAdoptedProjectCleanupOwnershipSeparatesOwnerFromViewer() {
        XCTAssertTrue(TeamOrchestrator.adoptedPresentationAllowsRemoteDestruction(
            presentationOwnedByRequester: true
        ))
        XCTAssertFalse(TeamOrchestrator.adoptedPresentationAllowsRemoteDestruction(
            presentationOwnedByRequester: false
        ))
        XCTAssertTrue(TeamOrchestrator.adoptedAgentOwnsRemoteCleanup(
            presentationOwnedByRequester: true,
            surfaceType: "agent"
        ))
        XCTAssertFalse(TeamOrchestrator.adoptedAgentOwnsRemoteCleanup(
            presentationOwnedByRequester: false,
            surfaceType: "agent"
        ))
        XCTAssertFalse(TeamOrchestrator.adoptedAgentOwnsRemoteCleanup(
            presentationOwnedByRequester: true,
            surfaceType: "terminal"
        ))
        XCTAssertTrue(TeamOrchestrator.shouldPersistProjectPresentationSnapshot(
            presentationOwnedByRequester: true
        ))
        XCTAssertFalse(TeamOrchestrator.shouldPersistProjectPresentationSnapshot(
            presentationOwnedByRequester: false
        ))
        let retryDelays = TeamOrchestrator.remoteProjectManifestRetryDelaysNanoseconds
        XCTAssertFalse(retryDelays.isEmpty)
        XCTAssertEqual(retryDelays, retryDelays.sorted())
        XCTAssertLessThanOrEqual(retryDelays.reduce(0, +), 30_000_000_000)
    }

    func testRemotePresentationIdentityIncludesHostAndProjectID() {
        XCTAssertTrue(TeamOrchestrator.remotePresentationIdentityMatches(
            localHostKey: "host-a",
            localProjectID: "name:mesh-test",
            remoteHostKey: "host-a",
            remoteProjectID: "name:mesh-test"
        ))
        XCTAssertFalse(TeamOrchestrator.remotePresentationIdentityMatches(
            localHostKey: "host-a",
            localProjectID: "name:mesh-test",
            remoteHostKey: "host-b",
            remoteProjectID: "name:mesh-test"
        ))
        XCTAssertFalse(TeamOrchestrator.remotePresentationIdentityMatches(
            localHostKey: "host-a",
            localProjectID: "project-one",
            remoteHostKey: "host-a",
            remoteProjectID: "project-two"
        ))
    }

    func testOwnerTeamUsesTheSameProjectIDItPublishes() {
        XCTAssertEqual(
            TeamOrchestrator.effectiveRemotePresentationProjectID(
                storedProjectID: nil,
                teamUUID: "F62ADEC6-8149-4BA8-AA0F-86EB3C770A3E",
                teamName: "xm"
            ),
            "team:F62ADEC6-8149-4BA8-AA0F-86EB3C770A3E"
        )
        XCTAssertEqual(
            TeamOrchestrator.effectiveRemotePresentationProjectID(
                storedProjectID: "team:adopted",
                teamUUID: "ignored",
                teamName: "xm"
            ),
            "team:adopted"
        )
        XCTAssertEqual(
            TeamOrchestrator.effectiveRemotePresentationProjectID(
                storedProjectID: nil, teamUUID: nil, teamName: "legacy"
            ),
            "name:legacy"
        )
    }

    @MainActor
    func testSidebarDoesNotOfferOwnersOwnManifestAsDuplicate() {
        let teamUUID = "F62ADEC6-8149-4BA8-AA0F-86EB3C770A3E"
        let team = TeamOrchestrator.Team(
            id: "xm", leaderSessionId: "leader", leaderMode: "claude",
            leaderModel: "opus", leaderCli: "claude",
            leaderPanelId: UUID(), leaderEndpoint: .peer(hostKey: "ssh:mac-sub"),
            workingDirectory: "/work/xm", workspaceId: UUID(),
            agents: [], createdAt: Date(), worktreeMode: "off", teamUuid: teamUUID,
            ownsRemotePresentation: true
        )
        let same = RemoteTeamSummary(
            name: "xm", teamUUID: teamUUID, workingDirectory: "/work/xm",
            projectRootPath: nil, agentNames: [],
            projectID: "team:\(teamUUID)", leaderSurfaceID: Data(repeating: 1, count: 16),
            presentationRevision: 5, presentationOwnedByRequester: true
        )
        let sameState = TeamOrchestrator.sidebarRemoteManifestState(
            localTeam: team, remote: same, hostKey: "ssh:mac-sub"
        )
        XCTAssertFalse(sameState.shouldOffer)
        XCTAssertTrue(sameState.isUpdate)

        let stale = RemoteTeamSummary(
            name: "xm", teamUUID: "old", workingDirectory: "/work/xm",
            projectRootPath: nil, agentNames: [], projectID: "team:old",
            leaderSurfaceID: Data(repeating: 2, count: 16),
            presentationRevision: 5, presentationOwnedByRequester: true
        )
        let staleState = TeamOrchestrator.sidebarRemoteManifestState(
            localTeam: team, remote: stale, hostKey: "ssh:mac-sub"
        )
        XCTAssertTrue(staleState.shouldOffer)
        XCTAssertFalse(staleState.isUpdate, "same display name is not an update identity")
    }

    /// A Mac peer serves workspaces from its GUI socket, which carries no
    /// project manifest, so the Host axis has to list the session owner's
    /// manifests itself or the machine that runs a Project shows no sign of it.
    @MainActor
    func testHostInventoryIncludesOpenAndLeaderlessProjects() {
        let adoptedUUID = "6D0BB300-6622-418F-97BC-AB81C92AF46B"
        let adopted = TeamOrchestrator.Team(
            id: "term-mesh2", leaderSessionId: "leader", leaderMode: "claude",
            leaderModel: "opus", leaderCli: "claude",
            leaderPanelId: UUID(), leaderEndpoint: .peer(hostKey: "ssh:mac-sub"),
            workingDirectory: "/Users/jinwoo", workspaceId: UUID(),
            agents: [], createdAt: Date(), worktreeMode: "off",
            teamUuid: adoptedUUID, ownsRemotePresentation: true
        )
        let alreadyAdopted = RemoteTeamSummary(
            name: "term-mesh2", teamUUID: adoptedUUID,
            workingDirectory: "/Users/jinwoo", projectRootPath: nil,
            agentNames: [], projectID: "team:\(adoptedUUID)",
            leaderSurfaceID: Data(repeating: 3, count: 16),
            presentationRevision: 5, presentationOwnedByRequester: true
        )
        let notAdopted = RemoteTeamSummary(
            name: "term-mesh3", teamUUID: "F5FCE2C8-8B07-42EA-AF87-2727DDAEC90F",
            workingDirectory: "/Users/jinwoo", projectRootPath: nil,
            agentNames: [], projectID: "team:F5FCE2C8-8B07-42EA-AF87-2727DDAEC90F",
            leaderSurfaceID: Data(repeating: 4, count: 16),
            presentationRevision: 1, presentationOwnedByRequester: true
        )
        // A leaderless record still belongs in the host inventory so it can be removed.
        let leaderless = RemoteTeamSummary(
            name: "term-mesh", teamUUID: "16890533-11D3-4FB9-B1F3-0C77E3341A6E",
            workingDirectory: "/Users/jinwoo", projectRootPath: nil,
            agentNames: [], projectID: "team:16890533-11D3-4FB9-B1F3-0C77E3341A6E",
            leaderSurfaceID: Data(),
            presentationRevision: 8, presentationOwnedByRequester: true
        )
        let teams = [alreadyAdopted, notAdopted, leaderless]
        let localTeams = ["term-mesh2": adopted]

        let offered = TeamOrchestrator.hostAxisOfferedManifests(
            isConnected: true, teams: teams, hostKey: "ssh:mac-sub",
            localTeamForName: { localTeams[$0] }, includeInactiveAndOpen: true
        )
        XCTAssertEqual(offered.map(\.name), ["term-mesh", "term-mesh2", "term-mesh3"])
        XCTAssertEqual(TeamOrchestrator.hostAxisOfferedManifests(
            isConnected: true, teams: teams, hostKey: "ssh:mac-sub",
            localTeamForName: { localTeams[$0] }
        ).map(\.name), ["term-mesh3"], "the Project axis must not duplicate an open Project")

        XCTAssertTrue(
            TeamOrchestrator.hostAxisOfferedManifests(
                isConnected: false, teams: teams, hostKey: "ssh:mac-sub",
                localTeamForName: { localTeams[$0] }, includeInactiveAndOpen: true
            ).isEmpty,
            "a disconnected host cannot attach anything it last reported"
        )

        // Both production axes call this helper; pin deterministic ordering so
        // roster refreshes cannot visually shuffle the same project rows.
        let second = RemoteTeamSummary(
            name: "Alpha", teamUUID: "AAAAA2C8-8B07-42EA-AF87-2727DDAEC90F",
            workingDirectory: "/Users/jinwoo", projectRootPath: nil,
            agentNames: [], projectID: "team:alpha",
            leaderSurfaceID: Data(repeating: 5, count: 16),
            presentationRevision: 1, presentationOwnedByRequester: true
        )
        let sorted = TeamOrchestrator.hostAxisOfferedManifests(
            isConnected: true, teams: [notAdopted, second], hostKey: "ssh:mac-sub",
            localTeamForName: { localTeams[$0] }, includeInactiveAndOpen: true
        )
        XCTAssertEqual(sorted.map(\.name), ["Alpha", "term-mesh3"])
    }

    func testHostInventoryKeepsInactiveProjectsWithoutOfferingLiveAdoption() {
        func manifest(
            name: String, active: Bool, activeKnown: Bool
        ) -> RemoteTeamSummary {
            RemoteTeamSummary(
                name: name, teamUUID: name, workingDirectory: "/work/\(name)",
                projectRootPath: nil, agentNames: [], projectID: "team:\(name)",
                leaderSurfaceID: Data(repeating: 0x44, count: 16),
                leaderProcessActive: active, leaderProcessActiveKnown: activeKnown
            )
        }

        let inactive = manifest(name: "inactive", active: false, activeKnown: true)
        let live = manifest(name: "live", active: true, activeKnown: true)
        let unknown = manifest(name: "unknown", active: false, activeKnown: false)

        XCTAssertFalse(TeamOrchestrator.remoteManifestLeaderIsAdoptable(inactive))
        XCTAssertTrue(TeamOrchestrator.remoteManifestLeaderIsAdoptable(live))
        XCTAssertTrue(
            TeamOrchestrator.remoteManifestLeaderIsAdoptable(unknown),
            "legacy/unknown state preserves the existing conservative offer policy"
        )
        XCTAssertEqual(
            TeamOrchestrator.hostAxisOfferedManifests(
                isConnected: true, teams: [unknown, inactive, live],
                hostKey: "ssh:mac-sub", localTeamForName: { _ in nil }, includeInactiveAndOpen: true
            ).map(\.name),
            ["inactive", "live", "unknown"]
        )
    }

    private func leaderlessManifest(
        active: Bool = false,
        activeKnown: Bool = true,
        owned: Bool = true,
        teamUUID: String = "A70D3DBC",
        projectID: String = "team:A70D3DBC"
    ) -> RemoteTeamSummary {
        RemoteTeamSummary(
            name: "xm", teamUUID: teamUUID, workingDirectory: "/work/tm-projects/xm",
            projectRootPath: nil, agentNames: [], projectID: projectID,
            leaderSurfaceID: Data(repeating: 0x56, count: 16),
            leaderCLI: "claude", leaderModel: "opus",
            presentationOwnedByRequester: owned,
            leaderProcessActive: active, leaderProcessActiveKnown: activeKnown
        )
    }

    /// The defect this pins. New Project decided "can this be opened?" from the
    /// Project ID alone, while adoption decided it from the leader's liveness.
    /// A Project whose leader had merely exited therefore showed an Open
    /// Existing button whose only reachable outcome was the sheet reporting a
    /// still-present Project as one that "may no longer be available".
    func testRemoteOpenAffordanceAgreesWithTheAdoptionGate() {
        for active in [true, false] {
            for known in [true, false] {
                let remote = leaderlessManifest(active: active, activeKnown: known)
                let record = TeamOrchestrator.remoteConflictRecord(
                    remote, hostKey: "ssh:mac-sub", hostName: "mac-sub"
                )
                XCTAssertEqual(
                    record.canOpenRemoteProject,
                    TeamOrchestrator.remoteManifestLeaderIsAdoptable(remote),
                    "open affordance disagreed with the adoption gate "
                        + "(active=\(active) known=\(known))"
                )
            }
        }
    }

    func testLeaderlessOwnedRemoteProjectOffersRepairAndSaysWhy() {
        let record = TeamOrchestrator.remoteConflictRecord(
            leaderlessManifest(), hostKey: "ssh:mac-sub", hostName: "mac-sub"
        )
        XCTAssertTrue(record.remoteLeaderProcessIsInactive)
        XCTAssertFalse(record.canOpenRemoteProject, "adoption would refuse this manifest")
        XCTAssertTrue(record.canRepairRemoteLeaderProcess)
        XCTAssertEqual(
            TerminalController.debugProjectConflictAction(.remoteNameCollision(record)),
            "repair_leader"
        )
        XCTAssertEqual(
            TerminalController.debugProjectConflictAction(.exactLive(record)),
            "repair_leader",
            "an exact-identity leaderless Project is the same dead end"
        )

        let failure = NewProjectView.openExistingFailureMessage(
            .leaderProcessInactive, record: record
        )
        XCTAssertTrue(failure.contains("Repair collaboration"))
        XCTAssertFalse(
            failure.contains("no longer"),
            "the Project is still listed by its host; it must not be reported as gone"
        )
        XCTAssertTrue(
            NewProjectView.remoteCollisionGuidance(record).contains("Repair collaboration"),
            "the card must point at the action it actually offers"
        )
    }

    func testRemoteRepairIsWithheldWhenItCannotAddressTheProject() {
        func record(_ remote: RemoteTeamSummary) -> TeamOrchestrator.ProjectConflictRecord {
            TeamOrchestrator.remoteConflictRecord(
                remote, hostKey: "ssh:mac-sub", hostName: "mac-sub"
            )
        }
        // Repair republishes the manifest, so it belongs to the owner alone.
        let foreign = record(leaderlessManifest(owned: false))
        XCTAssertFalse(foreign.canRepairRemoteLeaderProcess)
        XCTAssertTrue(foreign.canRepairStaleRemoteRecord, "Reclaim Name is the way out here")
        XCTAssertTrue(
            NewProjectView.remoteCollisionGuidance(foreign).contains("Reclaim Name")
        )
        // A running leader is live work to open, not something to repair.
        XCTAssertFalse(record(leaderlessManifest(active: true)).canRepairRemoteLeaderProcess)
        // Unprobed liveness stays conservative: the existing offer policy wins.
        XCTAssertFalse(
            record(leaderlessManifest(activeKnown: false)).canRepairRemoteLeaderProcess
        )
        // Repair addresses a Project by exact durable identity or not at all.
        XCTAssertFalse(record(leaderlessManifest(teamUUID: "")).canRepairRemoteLeaderProcess)
        XCTAssertFalse(record(leaderlessManifest(projectID: "")).canRepairRemoteLeaderProcess)
    }

    func testOpenExistingFailureMessagesNameTheStepThatDeclined() {
        let record = TeamOrchestrator.remoteConflictRecord(
            leaderlessManifest(active: true), hostKey: "ssh:mac-sub", hostName: "mac-sub"
        )
        let outcomes: [TeamOrchestrator.OpenExistingProjectOutcome] = [
            .noProjectRecord, .workspaceGone, .hostDisconnected,
            .manifestGone, .leaderProcessInactive, .attachFailed,
        ]
        let messages = outcomes.map {
            NewProjectView.openExistingFailureMessage($0, record: record)
        }
        XCTAssertEqual(
            Set(messages).count, outcomes.count,
            "each declining step must be distinguishable to the user"
        )
        XCTAssertTrue(messages.allSatisfy { !$0.isEmpty })
        XCTAssertTrue(
            NewProjectView.openExistingFailureMessage(.hostDisconnected, record: record)
                .contains("mac-sub"),
            "a disconnected host must be named"
        )
        XCTAssertEqual(
            NewProjectView.openExistingFailureMessage(.opened, record: record), "",
            "success carries no failure copy"
        )
    }

    private func rosterHost(
        connected: Bool = true,
        confirmedAt: Date? = Date(timeIntervalSince1970: 1_788_000_000),
        failure: String? = nil
    ) -> HostEntry {
        var host = HostEntry(
            id: "ssh:mac-sub", displayName: "mac-sub",
            connectionState: connected ? .connected : .failed("down"),
            workspaces: [], activeSockPath: "/tmp/live", sshTarget: "mac-sub",
            remoteSockPath: "/tmp/peer.sock"
        )
        host.teamsConfirmedAt = confirmedAt
        host.lastRosterFailure = failure
        return host
    }

    func testTeamRosterIsVerifiedOnlyAfterAReadThatActuallyConfirmedIt() {
        XCTAssertTrue(rosterHost().teamRosterIsVerified)
        XCTAssertFalse(
            rosterHost(failure: "the host did not answer ListTeams").teamRosterIsVerified,
            "a failed read keeps the previous roster, so it is no longer confirmed"
        )
        XCTAssertFalse(
            rosterHost(confirmedAt: nil).teamRosterIsVerified,
            "a host that has never answered has nothing to trust"
        )
        XCTAssertFalse(
            rosterHost(connected: false).teamRosterIsVerified,
            "a disconnected host cannot be describing itself now"
        )
    }

    /// The defect this pins. A Project deleted on its host went on blocking
    /// its own name for the rest of the session, because the roster it came
    /// from had frozen while the host still read `connected` — and nothing
    /// distinguished that from a roster the host had just confirmed.
    func testAnUnconfirmedRemoteRosterCannotBlockCreation() {
        let manifest = leaderlessManifest(active: true)
        func record(verified: Bool) -> TeamOrchestrator.ProjectConflictRecord {
            TeamOrchestrator.remoteConflictRecord(
                manifest, hostKey: "ssh:mac-sub", hostName: "mac-sub",
                rosterVerified: verified
            )
        }
        XCTAssertTrue(
            TeamOrchestrator.ProjectNameConflict
                .remoteNameCollision(record(verified: true)).blocksCreate
        )
        XCTAssertFalse(
            TeamOrchestrator.ProjectNameConflict
                .remoteNameCollision(record(verified: false)).blocksCreate
        )
        // The exact-identity conflicts read the same frozen roster and reach
        // the same dead end, so they must follow the same rule.
        XCTAssertTrue(
            TeamOrchestrator.ProjectNameConflict.exactLive(record(verified: true)).blocksCreate
        )
        XCTAssertFalse(
            TeamOrchestrator.ProjectNameConflict.exactLive(record(verified: false)).blocksCreate
        )
        // A local record is read from live state; there is no roster to freeze.
        var local = conflictRecord(location: .detached(workspaceID: UUID()))
        local.rosterVerified = false
        XCTAssertTrue(
            TeamOrchestrator.ProjectNameConflict.localNameCollision(local).blocksCreate,
            "local lifecycle never depends on a remote roster read"
        )
        XCTAssertFalse(TeamOrchestrator.ProjectNameConflict.none.blocksCreate)
        // Callers that do not deal in rosters must keep the old behaviour.
        XCTAssertTrue(
            TeamOrchestrator.remoteConflictRecord(
                manifest, hostKey: "ssh:mac-sub", hostName: "mac-sub"
            ).rosterVerified
        )
    }

    func testRosterFreshnessTextSeparatesConfirmedFromFrozen() {
        let confirmed = Date(timeIntervalSince1970: 1_788_000_000)
        XCTAssertTrue(
            NewProjectView.rosterFreshnessText(rosterHost(confirmedAt: confirmed))
                .hasPrefix("confirmed ")
        )
        let frozen = NewProjectView.rosterFreshnessText(
            rosterHost(confirmedAt: confirmed, failure: "the host did not answer ListTeams"),
            now: confirmed.addingTimeInterval(600)
        )
        XCTAssertTrue(frozen.contains("last confirmed"))
        XCTAssertTrue(
            frozen.contains("did not answer ListTeams"),
            "the reason the roster stopped refreshing is the whole point of the line"
        )
        XCTAssertEqual(
            NewProjectView.rosterFreshnessText(rosterHost(confirmedAt: nil)), "not read yet"
        )
        XCTAssertTrue(
            NewProjectView.rosterFreshnessText(
                rosterHost(confirmedAt: nil, failure: "the session-owner route is unresolved")
            ).hasPrefix("never confirmed")
        )
    }

    @MainActor
    func testRemoteWorkLogBufferFoldsRepeatsAndKeepsHistoryForLateReaders() {
        let start = Date(timeIntervalSince1970: 1_788_000_000)
        let buffer = RemoteWorkLogBuffer()
        for offset in [0.0, 15.0, 30.0] {
            buffer.record(
                "probe skipped", severity: .info, at: start.addingTimeInterval(offset)
            )
        }
        XCTAssertEqual(
            buffer.entries.count, 1,
            "a 15s repeat must not push the lines that explain a failure out of the window"
        )
        XCTAssertEqual(buffer.entries.last?.repeatCount, 3)
        XCTAssertEqual(
            buffer.entries.last?.date, start.addingTimeInterval(30),
            "a folded run reports its latest occurrence, which is what 'still happening' asks"
        )

        // The same sentence at a different severity is a different fact.
        buffer.record("probe skipped", severity: .error, at: start.addingTimeInterval(45))
        XCTAssertEqual(buffer.entries.count, 2)

        // A panel opened after the fact still sees what already happened; that
        // is the whole reason this exists rather than a subscribe-only sink.
        XCTAssertEqual(buffer.entries(since: start.addingTimeInterval(20)).count, 2)
        XCTAssertEqual(buffer.entries(since: start.addingTimeInterval(40)).count, 1)
    }

    @MainActor
    func testRemoteWorkLogBufferIsBoundedAndDropsTheOldest() {
        let start = Date(timeIntervalSince1970: 1_788_000_000)
        let buffer = RemoteWorkLogBuffer()
        for index in 0..<(RemoteWorkLogBuffer.capacity + 10) {
            buffer.record("line \(index)", severity: .info, at: start)
        }
        XCTAssertEqual(buffer.entries.count, RemoteWorkLogBuffer.capacity)
        XCTAssertEqual(buffer.entries.first?.message, "line 10")
        XCTAssertEqual(
            buffer.entries.last?.message,
            "line \(RemoteWorkLogBuffer.capacity + 9)"
        )
    }

    func testPreflightNameDetailStaysShortAndDoesNotRepeatTheFooter() {
        let manifest = leaderlessManifest(active: true)
        func record(verified: Bool) -> TeamOrchestrator.ProjectConflictRecord {
            TeamOrchestrator.remoteConflictRecord(
                manifest, hostKey: "ssh:mac-sub", hostName: "mac-sub",
                rosterVerified: verified
            )
        }
        let blocking = TeamOrchestrator.ProjectNameConflict
            .remoteNameCollision(record(verified: true))
        let blocked = NewProjectView.preflightNameDetail(blocking)
        XCTAssertEqual(blocked, "already used by a Project on mac-sub")
        XCTAssertNotEqual(
            blocked, ProjectCreationFlow.conflictDescription(blocking),
            "the footer already prints the long sentence; repeating it pushed the "
                + "collision card off the bottom of a fixed-height sheet"
        )

        let unconfirmed = TeamOrchestrator.ProjectNameConflict
            .remoteNameCollision(record(verified: false))
        XCTAssertTrue(
            NewProjectView.preflightNameDetail(unconfirmed).contains("cannot block creation"),
            "a row the user can act past must say so"
        )
        XCTAssertEqual(
            NewProjectView.preflightNameDetail(.reservedByAnotherRequest(name: "xm")),
            "another window is creating this name"
        )
    }

    func testActivityLineNamesAFoldedRun() {
        let entry = RemoteWorkLogEntry(
            id: 1, date: Date(), message: "probe skipped", severity: .warning, repeatCount: 7
        )
        XCTAssertEqual(NewProjectView.activityLine(entry), "probe skipped  ×7")
        var once = entry
        once.repeatCount = 1
        XCTAssertEqual(NewProjectView.activityLine(once), "probe skipped")
    }

    func testRemoteManifestUIKeySeparatesHostsAndProjects() {
        let first = RemoteTeamSummary(
            name: "same-name", teamUUID: "one", workingDirectory: "/work",
            projectRootPath: nil, agentNames: [], projectID: "project-one"
        )
        let second = RemoteTeamSummary(
            name: "same-name", teamUUID: "two", workingDirectory: "/work",
            projectRootPath: nil, agentNames: [], projectID: "project-two"
        )
        XCTAssertNotEqual(
            TeamOrchestrator.sidebarRemoteManifestKey(hostID: "host-a", team: first),
            TeamOrchestrator.sidebarRemoteManifestKey(hostID: "host-b", team: first)
        )
        XCTAssertNotEqual(
            TeamOrchestrator.sidebarRemoteManifestKey(hostID: "host-a", team: first),
            TeamOrchestrator.sidebarRemoteManifestKey(hostID: "host-a", team: second)
        )
    }

    @MainActor
    func testAutomaticRestoreChoosesExactLatestOwnedLeaderRecord() {
        let oldID = Data(repeating: 0x11, count: 16)
        let currentID = Data(repeating: 0x22, count: 16)
        let record = ManagedPeerSurfaceStore.Record(
            hostKey: "ssh:mac-sub",
            surfaceIDBase64: currentID.base64EncodedString(),
            teamName: "term-mesh",
            role: "leader",
            workingDirectory: "/work/term-mesh",
            createdAt: Date()
        )
        let stale = RemoteTeamSummary(
            name: "term-mesh", teamUUID: "old", workingDirectory: "/old",
            projectRootPath: nil, agentNames: [], projectID: "team:old",
            leaderSurfaceID: oldID, presentationRevision: 99,
            presentationOwnedByRequester: true
        )
        let current = RemoteTeamSummary(
            name: "term-mesh", teamUUID: "current", workingDirectory: "/current",
            projectRootPath: nil, agentNames: [], projectID: "team:current",
            leaderSurfaceID: currentID, presentationRevision: 7,
            presentationOwnedByRequester: true
        )
        let foreign = RemoteTeamSummary(
            name: "term-mesh", teamUUID: "foreign", workingDirectory: "/foreign",
            projectRootPath: nil, agentNames: [], projectID: "team:foreign",
            leaderSurfaceID: currentID, presentationRevision: 100,
            presentationOwnedByRequester: false
        )

        XCTAssertEqual(
            TeamOrchestrator.automaticRemoteProjectRestoreCandidate(
                in: [stale, foreign, current], leaderRecord: record
            )?.projectID,
            "team:current"
        )
        XCTAssertNil(TeamOrchestrator.automaticRemoteProjectRestoreCandidate(
            in: [stale], leaderRecord: record
        ))
    }

    func testAutomaticRestoreWithoutLocalRecordRequiresOneOwnedIdentity() {
        let current = RemoteTeamSummary(
            name: "term-mesh", teamUUID: "current", workingDirectory: "/current",
            projectRootPath: nil, agentNames: [], projectID: "team:current",
            leaderSurfaceID: Data(repeating: 1, count: 16), presentationRevision: 7,
            presentationOwnedByRequester: true
        )
        let newerRevision = RemoteTeamSummary(
            name: "term-mesh", teamUUID: "current", workingDirectory: "/current",
            projectRootPath: nil, agentNames: [], projectID: "team:current",
            leaderSurfaceID: Data(repeating: 1, count: 16), presentationRevision: 8,
            presentationOwnedByRequester: true
        )
        XCTAssertEqual(
            TeamOrchestrator.automaticRemoteProjectRestoreCandidate(
                in: [current, newerRevision], leaderRecord: nil
            )?.presentationRevision,
            8
        )

        let ambiguous = RemoteTeamSummary(
            name: "term-mesh", teamUUID: "other", workingDirectory: "/other",
            projectRootPath: nil, agentNames: [], projectID: "team:other",
            leaderSurfaceID: Data(repeating: 2, count: 16), presentationRevision: 9,
            presentationOwnedByRequester: true
        )
        XCTAssertNil(TeamOrchestrator.automaticRemoteProjectRestoreCandidate(
            in: [current, ambiguous], leaderRecord: nil
        ))
    }

    func testAutomaticRemoteRepairPlaceholderRequiresExactOwnedKnownDeadManifest() {
        let leaderID = Data(repeating: 0x71, count: 16)
        let dead = RemoteTeamSummary(
            name: "xm", teamUUID: "uuid", workingDirectory: "/work/xm",
            projectRootPath: nil, agentNames: ["executor"],
            projectID: "team:uuid", leaderSurfaceID: leaderID,
            presentationOwnedByRequester: true,
            leaderProcessActive: false, leaderProcessActiveKnown: true
        )
        XCTAssertEqual(
            TeamOrchestrator.automaticRemoteProjectRepairPlaceholderCandidate(
                in: [dead], leaderRecord: nil
            ), dead
        )

        let unknown = RemoteTeamSummary(
            name: "xm", teamUUID: "uuid", workingDirectory: "/work/xm",
            projectRootPath: nil, agentNames: [], projectID: "team:uuid",
            leaderSurfaceID: leaderID, presentationOwnedByRequester: true
        )
        let live = RemoteTeamSummary(
            name: "xm", teamUUID: "uuid", workingDirectory: "/work/xm",
            projectRootPath: nil, agentNames: [], projectID: "team:uuid",
            leaderSurfaceID: leaderID, presentationOwnedByRequester: true,
            leaderProcessActive: true, leaderProcessActiveKnown: true
        )
        XCTAssertNil(TeamOrchestrator.automaticRemoteProjectRepairPlaceholderCandidate(
            in: [unknown], leaderRecord: nil
        ))
        XCTAssertEqual(
            TeamOrchestrator.exactRemoteRepairPlaceholderCandidate(
                in: [live, dead], teamName: "xm",
                teamUUID: "uuid", projectID: "team:uuid"
            ),
            dead
        )
        XCTAssertNil(TeamOrchestrator.exactRemoteRepairPlaceholderCandidate(
            in: [dead, dead], teamName: "xm",
            teamUUID: "uuid", projectID: "team:uuid"
        ))
        var local = TeamOrchestrator.Team(
            id: "xm", leaderSessionId: "leader", leaderMode: "claude",
            leaderModel: "opus", leaderCli: "claude",
            leaderPanelId: UUID(),
            leaderEndpoint: .peer(hostKey: "ssh:mac-sub"),
            workingDirectory: "/work/xm", workspaceId: UUID(),
            agents: [], createdAt: Date(), worktreeMode: "off",
            teamUuid: "uuid", remotePresentationProjectID: "team:uuid"
        )
        XCTAssertTrue(TeamOrchestrator.exactRepairIdentityMatches(
            team: local, hostKey: "ssh:mac-sub",
            teamUUID: "uuid", projectID: "team:uuid"
        ))
        XCTAssertFalse(TeamOrchestrator.exactRepairIdentityMatches(
            team: local, hostKey: "ssh:other",
            teamUUID: "uuid", projectID: "team:uuid"
        ))
        XCTAssertEqual(
            TeamOrchestrator.exactRepairInput(params: ["team_name": "xm"]),
            .omitted
        )
        XCTAssertEqual(
            TeamOrchestrator.exactRepairInput(params: [
                "team_name": "xm", "host_key": 123,
            ]),
            .invalid
        )
        XCTAssertEqual(
            TeamOrchestrator.exactRepairInput(params: [
                "team_name": "xm", "host_key": "ssh:mac-sub",
                "team_uuid": "uuid", "project_id": "team:uuid",
            ]),
            .valid(.init(
                hostKey: "ssh:mac-sub", teamUUID: "uuid",
                projectID: "team:uuid"
            ))
        )
        local.teamUuid = "other"
        XCTAssertFalse(TeamOrchestrator.exactRepairIdentityMatches(
            team: local, hostKey: "ssh:mac-sub",
            teamUUID: "uuid", projectID: "team:uuid"
        ))
        XCTAssertNil(TeamOrchestrator.exactRemoteRepairPlaceholderCandidate(
            in: [unknown], teamName: "xm",
            teamUUID: "uuid", projectID: "team:uuid"
        ))
        XCTAssertNil(TeamOrchestrator.exactRemoteRepairPlaceholderCandidate(
            in: [dead], teamName: "xm",
            teamUUID: "wrong", projectID: "team:uuid"
        ))
        XCTAssertNil(TeamOrchestrator.automaticRemoteProjectRepairPlaceholderCandidate(
            in: [live], leaderRecord: nil
        ))
        XCTAssertNil(TeamOrchestrator.automaticRemoteProjectRepairPlaceholderCandidate(
            in: [dead, RemoteTeamSummary(
                name: "xm", teamUUID: "other", workingDirectory: "/other",
                projectRootPath: nil, agentNames: [], projectID: "team:other",
                leaderSurfaceID: Data(repeating: 0x72, count: 16),
                presentationOwnedByRequester: true,
                leaderProcessActiveKnown: true
            )], leaderRecord: nil
        ))
    }

    func testRemoteRepairPlaceholderPreservesDurableTopologyWithoutPanels() throws {
        let leaderID = Data(repeating: 0x73, count: 16)
        let workerID = Data(repeating: 0x74, count: 16)
        let delegation = ProjectDelegationState(
            configuredRaw: "parallel", effectiveRaw: "parallel", pendingRaw: ""
        )
        let remote = RemoteTeamSummary(
            name: "xm", teamUUID: "uuid", workingDirectory: "/work/xm",
            projectRootPath: "/work/xm", agentNames: ["executor"],
            projectID: "team:uuid", leaderSurfaceID: leaderID,
            leaderCLI: "codex", leaderModel: "gpt-5.6-sol",
            members: [.init(
                name: "executor", agentInstanceID: "worker-instance",
                cli: "claude", model: "sonnet", agentType: "executor",
                color: "blue", workingDirectory: "/work/xm-agent",
                surfaceID: workerID, surfaceType: "agent"
            )],
            presentationRevision: 17, presentationOwnedByRequester: true,
            leaderProcessActive: false, leaderProcessActiveKnown: true,
            delegationState: delegation
        )

        let team = try XCTUnwrap(TeamOrchestrator.remoteProjectRepairPlaceholder(
            remote: remote, hostKey: "ssh:mac-sub"
        ))
        XCTAssertTrue(team.isRemoteRepairPlaceholder)
        XCTAssertTrue(team.ownsRemotePresentation)
        XCTAssertFalse(team.leaderReady)
        XCTAssertEqual(team.teamUuid, "uuid")
        XCTAssertEqual(team.remotePresentationProjectID, "team:uuid")
        XCTAssertEqual(team.remotePresentationHostKey, "ssh:mac-sub")
        XCTAssertEqual(team.remoteLeaderSurfaceID, leaderID)
        XCTAssertEqual(team.leaderCli, "codex")
        XCTAssertEqual(team.leaderModel, "gpt-5.6-sol")
        XCTAssertEqual(team.delegationState, delegation)
        XCTAssertEqual(team.agents.count, 1)
        XCTAssertEqual(team.agents[0].agentInstanceId, "worker-instance")
        XCTAssertEqual(team.agents[0].remoteSurfaceID, workerID)
        XCTAssertEqual(team.agents[0].hostKey, "ssh:mac-sub")
        XCTAssertNil(team.agents[0].panelId)
    }

    @MainActor
    func testInstallingRemoteRepairPlaceholderRegistersDurableRoutingState() throws {
        let teamName = "repair-placeholder-\(UUID().uuidString)"
        let teamUUID = UUID().uuidString
        defer {
            cleanupRepairFixture(teamName: teamName, teamUUIDs: [teamUUID])
        }
        let remote = RemoteTeamSummary(
            name: teamName, teamUUID: teamUUID, workingDirectory: "/work/xm",
            projectRootPath: nil, agentNames: ["executor"],
            projectID: "team:\(teamUUID)",
            leaderSurfaceID: Data(repeating: 0x75, count: 16),
            members: [.init(
                name: "executor", agentInstanceID: "durable-worker",
                cli: "claude", model: "sonnet", agentType: "executor",
                color: "blue", workingDirectory: "/work/xm",
                surfaceID: Data(repeating: 0x76, count: 16), surfaceType: "agent"
            )],
            presentationOwnedByRequester: true,
            leaderProcessActiveKnown: true,
            delegationState: .init(
                configuredRaw: "parallel", effectiveRaw: "parallel", pendingRaw: ""
            )
        )
        let placeholder = try XCTUnwrap(
            TeamOrchestrator.remoteProjectRepairPlaceholder(
                remote: remote, hostKey: "ssh:mac-sub"
            )
        )

        XCTAssertTrue(
            TeamOrchestrator.shared.installRemoteProjectRepairPlaceholder(placeholder)
        )
        XCTAssertEqual(
            TeamDataStore.shared.agentInstanceId(
                teamName: teamName, agentName: "executor"
            ),
            "durable-worker"
        )
        XCTAssertEqual(
            TeamDataStore.shared.projectDelegationState(teamName: teamName),
            remote.delegationState
        )
        XCTAssertFalse(
            TeamOrchestrator.shared.installRemoteProjectRepairPlaceholder(placeholder)
        )
    }

    @MainActor
    func testPlaceholderBoardPrepareRejectsAnyExistingNameRegistration() {
        let teamName = "repair-prepare-collision-\(UUID().uuidString)"
        let teamUUID = UUID().uuidString
        defer {
            cleanupRepairFixture(teamName: teamName, teamUUIDs: [teamUUID])
        }
        TeamDataStore.shared.registerTeam(teamName, agents: [])
        XCTAssertFalse(
            TeamDataStore.shared.preparePlaceholderBoardRegistration(
                teamName: teamName, teamUUID: teamUUID
            ),
            "even an empty registration belongs to another lifecycle"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: TeamDataStore.boardFileURL(teamUuid: teamUUID).path
            )
        )
    }

    @MainActor
    func testPlaceholderBoardPrepareRejectsExistingUUIDAndUsageState() {
        let uuidTeam = "repair-prepare-uuid-\(UUID().uuidString)"
        let usageTeam = "repair-prepare-usage-\(UUID().uuidString)"
        let existingUUID = UUID().uuidString
        let requestedUUID = UUID().uuidString
        defer {
            cleanupRepairFixture(
                teamName: uuidTeam, teamUUIDs: [existingUUID, requestedUUID]
            )
            cleanupRepairFixture(
                teamName: usageTeam, teamUUIDs: [requestedUUID]
            )
        }
        TeamDataStore.shared.updateBoardUuids([uuidTeam: existingUUID])
        XCTAssertFalse(TeamDataStore.shared.preparePlaceholderBoardRegistration(
            teamName: uuidTeam, teamUUID: requestedUUID
        ))

        TeamDataStore.shared.updateUsage(teamName: usageTeam, agents: [])
        XCTAssertFalse(TeamDataStore.shared.preparePlaceholderBoardRegistration(
            teamName: usageTeam, teamUUID: requestedUUID
        ))
    }

    @MainActor
    func testOrdinaryBoardLoadKeepsEmptyContextAndRequestMergeSemantics() throws {
        let teamName = "ordinary-board-merge-\(UUID().uuidString)"
        let teamUUID = UUID().uuidString
        let url = TeamDataStore.boardFileURL(teamUuid: teamUUID)
        defer {
            cleanupRepairFixture(teamName: teamName, teamUUIDs: [teamUUID])
        }
        TeamDataStore.shared.registerTeam(teamName, agents: [])
        XCTAssertNotNil(TeamDataStore.shared.contextSet(
            teamName: teamName, key: "keep", value: "context", setBy: "test"
        ))
        _ = TeamDataStore.shared.loadBoard(teamName: teamName, teamUuid: teamUUID)
        let request = TeamDataStore.shared.enqueueLeaderRequest(
            teamName: teamName, content: "keep request", requestId: "keep-request"
        )
        guard case .created = request else {
            return XCTFail("durable request fixture was not created")
        }
        TeamDataStore.shared.drainBoardIOForTests()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let empty = TeamDataStore.PersistedBoard(
            schema: TeamDataStore.boardSchemaVersion, teamUuid: teamUUID,
            teamName: teamName, savedAt: Date(), tasks: [], context: [:],
            leaderRequests: [], leaderRequestToken: nil
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(empty).write(to: url, options: .atomic)

        _ = TeamDataStore.shared.loadBoard(teamName: teamName, teamUuid: teamUUID)
        XCTAssertEqual(
            TeamDataStore.shared.contextGet(teamName: teamName, key: "keep")?["value"]
                as? String,
            "context"
        )
        XCTAssertEqual(
            TeamDataStore.shared.listLeaderRequests(
                teamName: teamName, includeCompleted: true
            )?.map(\.id),
            ["keep-request"]
        )
    }

    func testRemoteRepairPlaceholderGenerationRejectsMaterializedState() throws {
        let remote = RemoteTeamSummary(
            name: "guard-\(UUID().uuidString)", teamUUID: "old-team",
            workingDirectory: "/work/old", projectRootPath: nil,
            agentNames: ["executor"], projectID: "team:old",
            leaderSurfaceID: Data(repeating: 0x77, count: 16),
            members: [.init(
                name: "executor", agentInstanceID: "old-worker",
                cli: "claude", model: "sonnet", agentType: "executor",
                color: "blue", workingDirectory: "/work/old",
                surfaceID: Data(repeating: 0x78, count: 16), surfaceType: "agent"
            )],
            presentationOwnedByRequester: true,
            leaderProcessActive: false, leaderProcessActiveKnown: true
        )
        var placeholder = try XCTUnwrap(
            TeamOrchestrator.remoteProjectRepairPlaceholder(
                remote: remote, hostKey: "ssh:old"
            )
        )
        XCTAssertNotNil(
            TeamOrchestrator.remoteRepairPlaceholderGeneration(team: placeholder)
        )

        placeholder.leaderReady = true
        XCTAssertNil(
            TeamOrchestrator.remoteRepairPlaceholderGeneration(team: placeholder)
        )
        placeholder.leaderReady = false
        placeholder.pairPanelId = UUID()
        XCTAssertNil(
            TeamOrchestrator.remoteRepairPlaceholderGeneration(team: placeholder)
        )
        placeholder.pairPanelId = nil
        placeholder.agents[0].panelId = UUID()
        XCTAssertNil(
            TeamOrchestrator.remoteRepairPlaceholderGeneration(team: placeholder)
        )
        placeholder.agents[0].panelId = nil
        placeholder.agents[0].remoteSurfaceOwnerRemoteSockPath = "/tmp/owner.sock"
        XCTAssertNil(
            TeamOrchestrator.remoteRepairPlaceholderGeneration(team: placeholder)
        )
        placeholder.agents[0].remoteSurfaceOwnerRemoteSockPath = nil
        placeholder.remoteProjectLocations = [
            .init(hostKey: "ssh:old", path: "/work/old")
        ]
        XCTAssertNil(
            TeamOrchestrator.remoteRepairPlaceholderGeneration(team: placeholder)
        )
    }

    @MainActor
    func testExactRepairCanCASReplaceOnlyPristineInertPlaceholder() throws {
        let teamName = "exact-cas-\(UUID().uuidString)"
        let oldUUID = UUID().uuidString
        let newUUID = UUID().uuidString
        let thirdUUID = UUID().uuidString
        defer {
            cleanupRepairFixture(
                teamName: teamName, teamUUIDs: [oldUUID, newUUID, thirdUUID]
            )
        }
        // `surfaceByte` is passed, not derived. Deriving it from `uuid.count`
        // gave every placeholder the same 16 bytes — a UUID string is always
        // 36 characters — so a swap that kept the consumed placeholder's
        // surfaces produced identical routing and no assertion could see it.
        func placeholder(
            host: String, uuid: String, project: String, worker: String,
            delegation: String, surfaceByte: UInt8
        ) throws -> TeamOrchestrator.Team {
            let remote = RemoteTeamSummary(
                name: teamName, teamUUID: uuid, workingDirectory: "/work/\(uuid)",
                projectRootPath: nil, agentNames: ["executor"], projectID: project,
                leaderSurfaceID: Data(repeating: surfaceByte, count: 16),
                members: [.init(
                    name: "executor", agentInstanceID: worker, cli: "claude",
                    model: "sonnet", agentType: "executor", color: "blue",
                    workingDirectory: "/work/\(uuid)",
                    surfaceID: Data(repeating: surfaceByte &+ 1, count: 16),
                    surfaceType: "agent"
                )],
                presentationOwnedByRequester: true,
                leaderProcessActive: false, leaderProcessActiveKnown: true,
                delegationState: .init(
                    configuredRaw: delegation, effectiveRaw: delegation, pendingRaw: ""
                )
            )
            return try XCTUnwrap(TeamOrchestrator.remoteProjectRepairPlaceholder(
                remote: remote, hostKey: host
            ))
        }

        let old = try placeholder(
            host: "ssh:old", uuid: oldUUID, project: "team:\(oldUUID)",
            worker: "old-worker", delegation: "leaderFirst", surfaceByte: 0x10
        )
        let replacement = try placeholder(
            host: "ssh:new", uuid: newUUID, project: "team:\(newUUID)",
            worker: "new-worker", delegation: "parallel", surfaceByte: 0x20
        )
        XCTAssertTrue(
            TeamOrchestrator.shared.installRemoteProjectRepairPlaceholder(old)
        )
        let expected = try XCTUnwrap(
            TeamOrchestrator.shared.inertRemoteRepairPlaceholderGeneration(
                teamName: teamName
            )
        )
        XCTAssertTrue(
            TeamOrchestrator.shared.replaceInertRemoteProjectRepairPlaceholder(
                expected: expected, replacement: replacement
            )
        )
        XCTAssertEqual(
            TeamOrchestrator.shared.teams[teamName]?.teamUuid, newUUID
        )
        XCTAssertEqual(
            TeamOrchestrator.shared.teams[teamName]?.remotePresentationProjectID,
            "team:\(newUUID)"
        )
        XCTAssertEqual(
            TeamDataStore.shared.agentInstanceId(
                teamName: teamName, agentName: "executor"
            ),
            "new-worker"
        )
        XCTAssertEqual(
            TeamDataStore.shared.projectDelegationState(teamName: teamName),
            replacement.delegationState
        )
        XCTAssertEqual(
            TeamOrchestrator.shared.teams[teamName]?.remoteLeaderSurfaceID,
            Data(repeating: 0x20, count: 16),
            "the swap must route the leader to B's surface, not keep A's"
        )
        XCTAssertEqual(
            TeamOrchestrator.shared.teams[teamName]?.agents
                .first { $0.name == "executor" }?.remoteSurfaceID,
            Data(repeating: 0x21, count: 16),
            "the swap must route the worker to B's surface, not keep A's"
        )
        XCTAssertFalse(
            TeamOrchestrator.shared.replaceInertRemoteProjectRepairPlaceholder(
                expected: expected, replacement: old
            ),
            "a consumed placeholder generation must never win a second CAS"
        )
        let replacementGeneration = try XCTUnwrap(
            TeamOrchestrator.shared.inertRemoteRepairPlaceholderGeneration(
                teamName: teamName
            )
        )
        let third = try placeholder(
            host: "ssh:third", uuid: thirdUUID, project: "team:\(thirdUUID)",
            worker: "third-worker", delegation: "guarded", surfaceByte: 0x30
        )
        XCTAssertTrue(
            TeamOrchestrator.shared.replaceInertRemoteProjectRepairPlaceholder(
                expected: replacementGeneration, replacement: third
            ),
            "a successful swap must install B's board token for the next CAS"
        )
        XCTAssertEqual(TeamOrchestrator.shared.teams[teamName]?.teamUuid, thirdUUID)
    }

    @MainActor
    func testExactRepairGenerationRejectsDelegationAndAgentRoutingChanges() throws {
        let teamName = "exact-generation-\(UUID().uuidString)"
        let oldUUID = UUID().uuidString
        let newUUID = UUID().uuidString
        defer {
            cleanupRepairFixture(
                teamName: teamName, teamUUIDs: [oldUUID, newUUID]
            )
        }
        func placeholder(uuid: String, host: String, worker: String) throws
            -> TeamOrchestrator.Team {
            let remote = RemoteTeamSummary(
                name: teamName, teamUUID: uuid, workingDirectory: "/work/\(uuid)",
                projectRootPath: nil, agentNames: ["executor"],
                projectID: "team:\(uuid)",
                leaderSurfaceID: Data(repeating: 0x55, count: 16),
                members: [.init(
                    name: "executor", agentInstanceID: worker, cli: "claude",
                    model: "sonnet", agentType: "executor", color: "blue",
                    workingDirectory: "/work/\(uuid)",
                    surfaceID: Data(repeating: 0x56, count: 16), surfaceType: "agent"
                )], presentationOwnedByRequester: true,
                leaderProcessActive: false, leaderProcessActiveKnown: true
            )
            return try XCTUnwrap(TeamOrchestrator.remoteProjectRepairPlaceholder(
                remote: remote, hostKey: host
            ))
        }
        let old = try placeholder(uuid: oldUUID, host: "ssh:old", worker: "old-worker")
        let replacement = try placeholder(
            uuid: newUUID, host: "ssh:new", worker: "new-worker"
        )
        XCTAssertTrue(TeamOrchestrator.shared.installRemoteProjectRepairPlaceholder(old))
        let delegationGeneration = try XCTUnwrap(
            TeamOrchestrator.shared.inertRemoteRepairPlaceholderGeneration(
                teamName: teamName
            )
        )
        TeamOrchestrator.shared.teams[teamName]?.delegationState = .init(
            configuredRaw: "delegated", effectiveRaw: "delegated", pendingRaw: ""
        )
        XCTAssertFalse(TeamOrchestrator.shared.replaceInertRemoteProjectRepairPlaceholder(
            expected: delegationGeneration, replacement: replacement
        ))

        TeamOrchestrator.shared.teams[teamName] = old
        TeamDataStore.shared.registerTeam(
            teamName, agents: old.agents.map {
                .init(name: $0.name, instanceId: $0.agentInstanceId)
            }, delegationState: old.delegationState
        )
        let routingGeneration = try XCTUnwrap(
            TeamOrchestrator.shared.inertRemoteRepairPlaceholderGeneration(
                teamName: teamName
            )
        )
        TeamOrchestrator.shared.teams[teamName]?.agents[0].hostKey = "ssh:moved"
        XCTAssertFalse(TeamOrchestrator.shared.replaceInertRemoteProjectRepairPlaceholder(
            expected: routingGeneration, replacement: replacement
        ))
        XCTAssertEqual(TeamOrchestrator.shared.teams[teamName]?.teamUuid, oldUUID)
    }

    @MainActor
    func testExactRepairRefusesPlaceholderWithNameKeyedWork() throws {
        let teamName = "exact-busy-\(UUID().uuidString)"
        let oldUUID = UUID().uuidString
        let newUUID = UUID().uuidString
        defer {
            cleanupRepairFixture(
                teamName: teamName, teamUUIDs: [oldUUID, newUUID]
            )
        }
        func placeholder(uuid: String, worker: String) throws -> TeamOrchestrator.Team {
            let remote = RemoteTeamSummary(
                name: teamName, teamUUID: uuid, workingDirectory: "/work/\(uuid)",
                projectRootPath: nil, agentNames: ["executor"],
                projectID: "team:\(uuid)",
                leaderSurfaceID: Data(repeating: 0x79, count: 16),
                members: [.init(
                    name: "executor", agentInstanceID: worker, cli: "claude",
                    model: "sonnet", agentType: "executor", color: "blue",
                    workingDirectory: "/work/\(uuid)",
                    surfaceID: Data(repeating: 0x7a, count: 16), surfaceType: "agent"
                )],
                presentationOwnedByRequester: true,
                leaderProcessActive: false, leaderProcessActiveKnown: true
            )
            return try XCTUnwrap(TeamOrchestrator.remoteProjectRepairPlaceholder(
                remote: remote, hostKey: "ssh:\(uuid)"
            ))
        }

        let old = try placeholder(uuid: oldUUID, worker: "old-worker")
        let replacement = try placeholder(uuid: newUUID, worker: "new-worker")
        XCTAssertTrue(
            TeamOrchestrator.shared.installRemoteProjectRepairPlaceholder(old)
        )
        let expected = try XCTUnwrap(
            TeamOrchestrator.shared.inertRemoteRepairPlaceholderGeneration(
                teamName: teamName
            )
        )
        XCTAssertNotNil(TeamDataStore.shared.createTask(
            teamName: teamName, title: "preserve me", assignee: "executor",
            assigneeInstanceId: "old-worker"
        ))

        XCTAssertFalse(
            TeamOrchestrator.shared.replaceInertRemoteProjectRepairPlaceholder(
                expected: expected, replacement: replacement
            )
        )
        XCTAssertEqual(TeamOrchestrator.shared.teams[teamName]?.teamUuid, oldUUID)
        XCTAssertEqual(TeamDataStore.shared.listTasks(teamName: teamName).count, 1)
    }

    @MainActor
    func testExactRepairAtomicallySwapsDurableBoardsWithoutRewritingEitherFile() throws {
        let teamName = "exact-board-swap-\(UUID().uuidString)"
        let oldUUID = UUID().uuidString
        let newUUID = UUID().uuidString
        let oldURL = TeamDataStore.boardFileURL(teamUuid: oldUUID)
        let newURL = TeamDataStore.boardFileURL(teamUuid: newUUID)
        defer {
            cleanupRepairFixture(
                teamName: teamName, teamUUIDs: [oldUUID, newUUID]
            )
        }
        func writeBoard(uuid: String, url: URL, key: String, value: String) throws {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let moment = Date(timeIntervalSince1970: 1_700_000_000)
            let board = TeamDataStore.PersistedBoard(
                schema: TeamDataStore.boardSchemaVersion, teamUuid: uuid,
                teamName: teamName, savedAt: moment, tasks: [],
                context: [key: .init(value: value, setBy: "test", updatedAt: moment)],
                leaderRequests: [], leaderRequestToken: nil
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(board).write(to: url, options: .atomic)
        }
        func placeholder(uuid: String, host: String, worker: String) throws
            -> TeamOrchestrator.Team {
            let remote = RemoteTeamSummary(
                name: teamName, teamUUID: uuid, workingDirectory: "/work/\(uuid)",
                projectRootPath: nil, agentNames: ["executor"],
                projectID: "team:\(uuid)",
                leaderSurfaceID: Data(repeating: UInt8(worker.count), count: 16),
                members: [.init(
                    name: "executor", agentInstanceID: worker, cli: "claude",
                    model: "sonnet", agentType: "executor", color: "blue",
                    workingDirectory: "/work/\(uuid)",
                    surfaceID: Data(repeating: UInt8(uuid.count), count: 16),
                    surfaceType: "agent"
                )],
                presentationOwnedByRequester: true,
                leaderProcessActive: false, leaderProcessActiveKnown: true
            )
            return try XCTUnwrap(TeamOrchestrator.remoteProjectRepairPlaceholder(
                remote: remote, hostKey: host
            ))
        }

        try writeBoard(uuid: oldUUID, url: oldURL, key: "old", value: "preserve-a")
        try writeBoard(uuid: newUUID, url: newURL, key: "new", value: "restore-b")
        let oldBytes = try Data(contentsOf: oldURL)
        let newBytes = try Data(contentsOf: newURL)
        let old = try placeholder(uuid: oldUUID, host: "ssh:old", worker: "old-worker")
        let replacement = try placeholder(
            uuid: newUUID, host: "ssh:new", worker: "new-worker"
        )
        XCTAssertTrue(
            TeamOrchestrator.shared.installRemoteProjectRepairPlaceholder(old)
        )
        XCTAssertEqual(
            TeamDataStore.shared.contextGet(teamName: teamName, key: "old")?[
                "value"
            ] as? String,
            "preserve-a"
        )
        let expected = try XCTUnwrap(
            TeamOrchestrator.shared.inertRemoteRepairPlaceholderGeneration(
                teamName: teamName
            )
        )
        XCTAssertTrue(
            TeamOrchestrator.shared.replaceInertRemoteProjectRepairPlaceholder(
                expected: expected, replacement: replacement
            )
        )
        XCTAssertNil(
            TeamDataStore.shared.contextGet(teamName: teamName, key: "old")
        )
        XCTAssertEqual(
            TeamDataStore.shared.contextGet(teamName: teamName, key: "new")?[
                "value"
            ] as? String,
            "restore-b"
        )
        TeamDataStore.shared.drainBoardIOForTests()
        XCTAssertEqual(try Data(contentsOf: oldURL), oldBytes)
        XCTAssertEqual(try Data(contentsOf: newURL), newBytes)
    }

    @MainActor
    func testExactRepairImmediatelySwapsAnInProgressRestoredBoard() throws {
        let teamName = "exact-in-progress-\(UUID().uuidString)"
        let oldUUID = UUID().uuidString
        let newUUID = UUID().uuidString
        let oldURL = TeamDataStore.boardFileURL(teamUuid: oldUUID)
        let newURL = TeamDataStore.boardFileURL(teamUuid: newUUID)
        defer {
            cleanupRepairFixture(
                teamName: teamName, teamUUIDs: [oldUUID, newUUID]
            )
        }
        try FileManager.default.createDirectory(
            at: oldURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let savedAt = Date(timeIntervalSince1970: 1_700_000_123)
        let task = TeamOrchestrator.TeamTask(
            id: "in-flight", title: "preserve", details: nil,
            acceptanceCriteria: [], labels: [], estimatedSize: nil,
            assignee: "executor", assigneeInstanceId: "old-worker",
            status: "in_progress", priority: 2, dependsOn: [],
            parentTaskId: nil, childTaskIds: [], reassignmentCount: 0,
            createdBy: "leader", result: nil, createdAt: savedAt,
            updatedAt: savedAt.addingTimeInterval(-10), startedAt: savedAt
        )
        func write(_ board: TeamDataStore.PersistedBoard, to url: URL) throws {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(board).write(to: url, options: .atomic)
        }
        try write(.init(
            schema: TeamDataStore.boardSchemaVersion, teamUuid: oldUUID,
            teamName: teamName, savedAt: savedAt, tasks: [task], context: [:],
            leaderRequests: [], leaderRequestToken: nil
        ), to: oldURL)
        try write(.init(
            schema: TeamDataStore.boardSchemaVersion, teamUuid: newUUID,
            teamName: teamName, savedAt: savedAt, tasks: [],
            context: ["new": .init(
                value: "target", setBy: "test", updatedAt: savedAt
            )], leaderRequests: [], leaderRequestToken: nil
        ), to: newURL)
        let oldBytes = try Data(contentsOf: oldURL)
        let newBytes = try Data(contentsOf: newURL)
        func placeholder(uuid: String, host: String, worker: String) throws
            -> TeamOrchestrator.Team {
            let remote = RemoteTeamSummary(
                name: teamName, teamUUID: uuid, workingDirectory: "/work/\(uuid)",
                projectRootPath: nil, agentNames: ["executor"],
                projectID: "team:\(uuid)",
                leaderSurfaceID: Data(repeating: 0x61, count: 16),
                members: [.init(
                    name: "executor", agentInstanceID: worker, cli: "claude",
                    model: "sonnet", agentType: "executor", color: "blue",
                    workingDirectory: "/work/\(uuid)",
                    surfaceID: Data(repeating: 0x62, count: 16), surfaceType: "agent"
                )], presentationOwnedByRequester: true,
                leaderProcessActive: false, leaderProcessActiveKnown: true
            )
            return try XCTUnwrap(TeamOrchestrator.remoteProjectRepairPlaceholder(
                remote: remote, hostKey: host
            ))
        }
        let old = try placeholder(uuid: oldUUID, host: "ssh:old", worker: "old-worker")
        let replacement = try placeholder(
            uuid: newUUID, host: "ssh:new", worker: "new-worker"
        )
        XCTAssertTrue(
            TeamOrchestrator.shared.installRemoteProjectRepairPlaceholder(old)
        )
        XCTAssertEqual(
            TeamDataStore.shared.listTasks(teamName: teamName).first?.status, "assigned"
        )
        XCTAssertGreaterThan(
            try XCTUnwrap(
                TeamDataStore.shared.listTasks(teamName: teamName).first?.updatedAt
            ),
            savedAt,
            "restore uses the current domain time, not the CAS fingerprint sentinel"
        )
        let expected = try XCTUnwrap(
            TeamOrchestrator.shared.inertRemoteRepairPlaceholderGeneration(
                teamName: teamName
            )
        )
        // Do not wait for the 0.5s normalization save. CAS uses the exact
        // in-memory token captured at install, so the immediate swap succeeds.
        XCTAssertTrue(
            TeamOrchestrator.shared.replaceInertRemoteProjectRepairPlaceholder(
                expected: expected, replacement: replacement
            )
        )
        XCTAssertTrue(TeamDataStore.shared.listTasks(teamName: teamName).isEmpty)
        XCTAssertEqual(
            TeamDataStore.shared.contextGet(teamName: teamName, key: "new")?[
                "value"
            ] as? String, "target"
        )
        // Install schedules a normalization save 0.5s out. Comparing the files
        // straight after the CAS only proved the assertion outran that timer,
        // so it could not fail whatever the swap did to the pending save.
        // Draining first makes it prove the swap cancelled or redirected it.
        TeamDataStore.shared.drainBoardIOForTests()
        XCTAssertEqual(try Data(contentsOf: oldURL), oldBytes)
        XCTAssertEqual(try Data(contentsOf: newURL), newBytes)
    }

    @MainActor
    func testExactRepairRejectsTimestampOnlyMutationAfterRestore() throws {
        let teamName = "exact-updated-at-\(UUID().uuidString)"
        let oldUUID = UUID().uuidString
        let newUUID = UUID().uuidString
        let oldURL = TeamDataStore.boardFileURL(teamUuid: oldUUID)
        defer {
            cleanupRepairFixture(
                teamName: teamName, teamUUIDs: [oldUUID, newUUID]
            )
        }
        let savedAt = Date(timeIntervalSince1970: 1_700_000_456)
        let task = TeamOrchestrator.TeamTask(
            id: "timestamp-only", title: "preserve", details: nil,
            acceptanceCriteria: [], labels: [], estimatedSize: nil,
            assignee: "executor", assigneeInstanceId: "old-worker",
            status: "in_progress", priority: 2, dependsOn: [],
            parentTaskId: nil, childTaskIds: [], reassignmentCount: 0,
            createdBy: "leader", result: nil, createdAt: savedAt,
            updatedAt: savedAt.addingTimeInterval(-10), startedAt: savedAt
        )
        try FileManager.default.createDirectory(
            at: oldURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let board = TeamDataStore.PersistedBoard(
            schema: TeamDataStore.boardSchemaVersion, teamUuid: oldUUID,
            teamName: teamName, savedAt: savedAt, tasks: [task], context: [:],
            leaderRequests: [], leaderRequestToken: nil
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(board).write(to: oldURL, options: .atomic)
        func placeholder(uuid: String, host: String, worker: String) throws
            -> TeamOrchestrator.Team {
            let remote = RemoteTeamSummary(
                name: teamName, teamUUID: uuid, workingDirectory: "/work/\(uuid)",
                projectRootPath: nil, agentNames: ["executor"],
                projectID: "team:\(uuid)",
                leaderSurfaceID: Data(repeating: 0x64, count: 16),
                members: [.init(
                    name: "executor", agentInstanceID: worker, cli: "claude",
                    model: "sonnet", agentType: "executor", color: "blue",
                    workingDirectory: "/work/\(uuid)",
                    surfaceID: Data(repeating: 0x65, count: 16), surfaceType: "agent"
                )], presentationOwnedByRequester: true,
                leaderProcessActive: false, leaderProcessActiveKnown: true
            )
            return try XCTUnwrap(TeamOrchestrator.remoteProjectRepairPlaceholder(
                remote: remote, hostKey: host
            ))
        }
        let old = try placeholder(uuid: oldUUID, host: "ssh:old", worker: "old-worker")
        let replacement = try placeholder(
            uuid: newUUID, host: "ssh:new", worker: "new-worker"
        )
        XCTAssertTrue(TeamOrchestrator.shared.installRemoteProjectRepairPlaceholder(old))
        let generation = try XCTUnwrap(
            TeamOrchestrator.shared.inertRemoteRepairPlaceholderGeneration(
                teamName: teamName
            )
        )
        let restoredUpdatedAt = try XCTUnwrap(
            TeamDataStore.shared.getTask(
                teamName: teamName, taskId: "timestamp-only"
            )?.updatedAt
        )
        XCTAssertTrue(TeamDataStore.shared.setTaskUpdatedAtForTests(
            teamName: teamName, taskID: "timestamp-only",
            updatedAt: restoredUpdatedAt.addingTimeInterval(0.000_001)
        ))
        TeamDataStore.shared.drainBoardIOForTests()
        XCTAssertFalse(TeamOrchestrator.shared.replaceInertRemoteProjectRepairPlaceholder(
            expected: generation, replacement: replacement
        ))
        XCTAssertEqual(TeamOrchestrator.shared.teams[teamName]?.teamUuid, oldUUID)
    }

    @MainActor
    func testExactRepairRejectsExpectedBoardChangedOnDiskAfterInstall() throws {
        let teamName = "exact-disk-generation-\(UUID().uuidString)"
        let oldUUID = UUID().uuidString
        let newUUID = UUID().uuidString
        let oldURL = TeamDataStore.boardFileURL(teamUuid: oldUUID)
        defer {
            cleanupRepairFixture(
                teamName: teamName, teamUUIDs: [oldUUID, newUUID]
            )
        }
        let savedAt = Date(timeIntervalSince1970: 1_700_000_789)
        func writeBoard(context: String) throws {
            try FileManager.default.createDirectory(
                at: oldURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let board = TeamDataStore.PersistedBoard(
                schema: TeamDataStore.boardSchemaVersion, teamUuid: oldUUID,
                teamName: teamName, savedAt: savedAt, tasks: [],
                context: ["value": .init(
                    value: context, setBy: "test", updatedAt: savedAt
                )], leaderRequests: [], leaderRequestToken: nil
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(board).write(to: oldURL, options: .atomic)
        }
        func placeholder(uuid: String, host: String) throws -> TeamOrchestrator.Team {
            let remote = RemoteTeamSummary(
                name: teamName, teamUUID: uuid, workingDirectory: "/work/\(uuid)",
                projectRootPath: nil, agentNames: [], projectID: "team:\(uuid)",
                leaderSurfaceID: Data(repeating: 0x66, count: 16),
                presentationOwnedByRequester: true,
                leaderProcessActive: false, leaderProcessActiveKnown: true
            )
            return try XCTUnwrap(TeamOrchestrator.remoteProjectRepairPlaceholder(
                remote: remote, hostKey: host
            ))
        }

        try writeBoard(context: "installed")
        let old = try placeholder(uuid: oldUUID, host: "ssh:old")
        let replacement = try placeholder(uuid: newUUID, host: "ssh:new")
        XCTAssertTrue(TeamOrchestrator.shared.installRemoteProjectRepairPlaceholder(old))
        let generation = try XCTUnwrap(
            TeamOrchestrator.shared.inertRemoteRepairPlaceholderGeneration(
                teamName: teamName
            )
        )
        try writeBoard(context: "external-update")
        XCTAssertFalse(TeamOrchestrator.shared.replaceInertRemoteProjectRepairPlaceholder(
            expected: generation, replacement: replacement
        ))
        XCTAssertEqual(TeamOrchestrator.shared.teams[teamName]?.teamUuid, oldUUID)
    }

    @MainActor
    func testRepairPlaceholderNeverOverwritesCorruptDurableBoards() throws {
        let teamName = "exact-corrupt-\(UUID().uuidString)"
        let oldUUID = UUID().uuidString
        let newUUID = UUID().uuidString
        let oldURL = TeamDataStore.boardFileURL(teamUuid: oldUUID)
        let newURL = TeamDataStore.boardFileURL(teamUuid: newUUID)
        defer {
            cleanupRepairFixture(
                teamName: teamName, teamUUIDs: [oldUUID, newUUID]
            )
        }
        try FileManager.default.createDirectory(
            at: oldURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let corruptA = Data("{not-json-a".utf8)
        try corruptA.write(to: oldURL, options: .atomic)
        func placeholder(uuid: String, host: String) throws -> TeamOrchestrator.Team {
            let remote = RemoteTeamSummary(
                name: teamName, teamUUID: uuid, workingDirectory: "/work/\(uuid)",
                projectRootPath: nil, agentNames: [], projectID: "team:\(uuid)",
                leaderSurfaceID: Data(repeating: 0x63, count: 16),
                presentationOwnedByRequester: true,
                leaderProcessActive: false, leaderProcessActiveKnown: true
            )
            return try XCTUnwrap(TeamOrchestrator.remoteProjectRepairPlaceholder(
                remote: remote, hostKey: host
            ))
        }
        XCTAssertFalse(TeamOrchestrator.shared.installRemoteProjectRepairPlaceholder(
            try placeholder(uuid: oldUUID, host: "ssh:old")
        ))
        XCTAssertNil(TeamOrchestrator.shared.teams[teamName])
        XCTAssertEqual(try Data(contentsOf: oldURL), corruptA)

        // A valid empty board may install, but a corrupt B must make the CAS
        // fail before either the local model or either file changes.
        let validA = TeamDataStore.PersistedBoard(
            schema: TeamDataStore.boardSchemaVersion, teamUuid: oldUUID,
            teamName: teamName, savedAt: Date(), tasks: [], context: [:],
            leaderRequests: [], leaderRequestToken: nil
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(
            at: oldURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try encoder.encode(validA).write(to: oldURL, options: .atomic)
        let validABytes = try Data(contentsOf: oldURL)
        let corruptB = Data("{not-json-b".utf8)
        try FileManager.default.createDirectory(
            at: newURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try corruptB.write(to: newURL, options: .atomic)
        XCTAssertTrue(TeamOrchestrator.shared.installRemoteProjectRepairPlaceholder(
            try placeholder(uuid: oldUUID, host: "ssh:old")
        ))
        let expected = try XCTUnwrap(
            TeamOrchestrator.shared.inertRemoteRepairPlaceholderGeneration(
                teamName: teamName
            )
        )
        XCTAssertFalse(
            TeamOrchestrator.shared.replaceInertRemoteProjectRepairPlaceholder(
                expected: expected,
                replacement: try placeholder(uuid: newUUID, host: "ssh:new")
            )
        )
        XCTAssertEqual(TeamOrchestrator.shared.teams[teamName]?.teamUuid, oldUUID)
        XCTAssertEqual(try Data(contentsOf: oldURL), validABytes)
        XCTAssertEqual(try Data(contentsOf: newURL), corruptB)
    }

    @MainActor
    func testInertPlaceholderGuardRejectsStaleRoutesAndPendingRecovery() throws {
        let teamName = "exact-runtime-guard-\(UUID().uuidString)"
        let oldUUID = UUID().uuidString
        let staleID = "stale-worker-\(UUID().uuidString)"
        defer {
            TeamOrchestrator.shared.remoteAgentRouteLeases.removeValue(forKey: staleID)
            TeamOrchestrator.shared.remoteAgentRouteKeepalives
                .removeValue(forKey: staleID)?.task.cancel()
            cleanupRepairFixture(teamName: teamName, teamUUIDs: [oldUUID])
        }
        let remote = RemoteTeamSummary(
            name: teamName, teamUUID: oldUUID, workingDirectory: "/work/old",
            projectRootPath: nil, agentNames: [], projectID: "team:\(oldUUID)",
            leaderSurfaceID: Data(repeating: 0x7c, count: 16),
            presentationOwnedByRequester: true,
            leaderProcessActive: false, leaderProcessActiveKnown: true
        )
        let placeholder = try XCTUnwrap(
            TeamOrchestrator.remoteProjectRepairPlaceholder(
                remote: remote, hostKey: "ssh:old"
            )
        )
        XCTAssertTrue(
            TeamOrchestrator.shared.installRemoteProjectRepairPlaceholder(placeholder)
        )
        XCTAssertNotNil(
            TeamOrchestrator.shared.inertRemoteRepairPlaceholderGeneration(
                teamName: teamName
            )
        )

        TeamOrchestrator.shared.remoteAgentRouteLeases[staleID] = .init(
            teamName: teamName, grantID: Data(repeating: 0x7d, count: 16)
        )
        XCTAssertNil(
            TeamOrchestrator.shared.inertRemoteRepairPlaceholderGeneration(
                teamName: teamName
            )
        )
        TeamOrchestrator.shared.remoteAgentRouteLeases.removeValue(forKey: staleID)
        TeamOrchestrator.shared.remoteAgentRouteKeepalives[staleID] = .init(
            teamName: teamName, task: Task {}
        )
        XCTAssertNil(
            TeamOrchestrator.shared.inertRemoteRepairPlaceholderGeneration(
                teamName: teamName
            )
        )
        TeamOrchestrator.shared.remoteAgentRouteKeepalives
            .removeValue(forKey: staleID)?.task.cancel()

        let pending = PeerAgentPaneRecoveryCoordinator.Request(
            teamName: teamName, agentInstanceID: staleID, closedPanelID: UUID(),
            surfaceID: Data(repeating: 0x7e, count: 16)
        )
        PeerAgentPaneRecoveryCoordinator.shared.remember(pending)
        defer { PeerAgentPaneRecoveryCoordinator.shared.forget(pending) }
        XCTAssertNil(
            TeamOrchestrator.shared.inertRemoteRepairPlaceholderGeneration(
                teamName: teamName
            )
        )
    }

    @MainActor
    func testFinishedRepairPlaceholderReschedulesManifestPublication() throws {
        let teamName = "repair-publish-\(UUID().uuidString)"
        let teamUUID = UUID().uuidString
        defer {
            TeamOrchestrator.shared.remoteProjectManifestTasks
                .removeValue(forKey: teamName)?.cancel()
            TeamOrchestrator.shared.remoteProjectManifestSignatures
                .removeValue(forKey: teamName)
            cleanupRepairFixture(teamName: teamName, teamUUIDs: [teamUUID])
        }
        let remote = RemoteTeamSummary(
            name: teamName, teamUUID: teamUUID,
            workingDirectory: "/work/publish", projectRootPath: nil,
            agentNames: [], projectID: "team:\(teamUUID)",
            leaderSurfaceID: Data(repeating: 0x7f, count: 16),
            presentationOwnedByRequester: true,
            leaderProcessActive: false, leaderProcessActiveKnown: true
        )
        let placeholder = try XCTUnwrap(
            TeamOrchestrator.remoteProjectRepairPlaceholder(
                remote: remote, hostKey: "ssh:publish"
            )
        )
        XCTAssertTrue(
            TeamOrchestrator.shared.installRemoteProjectRepairPlaceholder(placeholder)
        )
        XCTAssertNil(TeamOrchestrator.shared.remoteProjectManifestTasks[teamName])

        TeamOrchestrator.shared.finishRemoteRepairPlaceholderMaterialization(
            teamName: teamName
        )
        XCTAssertFalse(
            try XCTUnwrap(TeamOrchestrator.shared.teams[teamName])
                .isRemoteRepairPlaceholder
        )
        XCTAssertNotNil(TeamOrchestrator.shared.remoteProjectManifestTasks[teamName])
    }

    @MainActor
    func testInstallingRepairPlaceholderLoadsDurableBoardBeforeRegistration() throws {
        let teamName = "repair-board-\(UUID().uuidString)"
        let teamUUID = UUID().uuidString
        let url = TeamDataStore.boardFileURL(teamUuid: teamUUID)
        defer {
            cleanupRepairFixture(teamName: teamName, teamUUIDs: [teamUUID])
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let board = TeamDataStore.PersistedBoard(
            schema: TeamDataStore.boardSchemaVersion, teamUuid: teamUUID,
            teamName: teamName, savedAt: Date(), tasks: [],
            context: ["durable": .init(
                value: "preserved", setBy: "test", updatedAt: Date()
            )],
            leaderRequests: [], leaderRequestToken: nil
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(board).write(to: url, options: .atomic)

        let remote = RemoteTeamSummary(
            name: teamName, teamUUID: teamUUID, workingDirectory: "/work/board",
            projectRootPath: nil, agentNames: [], projectID: "team:\(teamUUID)",
            leaderSurfaceID: Data(repeating: 0x7b, count: 16),
            presentationOwnedByRequester: true,
            leaderProcessActive: false, leaderProcessActiveKnown: true
        )
        let placeholder = try XCTUnwrap(
            TeamOrchestrator.remoteProjectRepairPlaceholder(
                remote: remote, hostKey: "ssh:board"
            )
        )
        XCTAssertTrue(
            TeamOrchestrator.shared.installRemoteProjectRepairPlaceholder(placeholder)
        )
        XCTAssertEqual(
            TeamDataStore.shared.contextGet(teamName: teamName, key: "durable")?[
                "value"
            ] as? String,
            "preserved"
        )
    }

    func testAutomaticRestoreFailureKeyChangesWithSocketOrRevision() {
        let base = TeamOrchestrator.automaticProjectRestoreFailureKey(
            hostID: "host", activeSockPath: "/tmp/one.sock",
            projectID: "team:one", revision: 7
        )
        XCTAssertEqual(base, TeamOrchestrator.automaticProjectRestoreFailureKey(
            hostID: "host", activeSockPath: "/tmp/one.sock",
            projectID: "team:one", revision: 7
        ))
        XCTAssertNotEqual(base, TeamOrchestrator.automaticProjectRestoreFailureKey(
            hostID: "host", activeSockPath: "/tmp/two.sock",
            projectID: "team:one", revision: 7
        ))
        XCTAssertNotEqual(base, TeamOrchestrator.automaticProjectRestoreFailureKey(
            hostID: "host", activeSockPath: "/tmp/one.sock",
            projectID: "team:one", revision: 8
        ))
    }

    func testAutomaticRestoreRetriesWithBoundedBackoff() {
        XCTAssertEqual(
            TeamOrchestrator.automaticProjectRestoreRetryDelayNanoseconds(afterFailureCount: 1),
            1_000_000_000
        )
        XCTAssertEqual(
            TeamOrchestrator.automaticProjectRestoreRetryDelayNanoseconds(afterFailureCount: 2),
            2_000_000_000
        )
        XCTAssertEqual(
            TeamOrchestrator.automaticProjectRestoreRetryDelayNanoseconds(afterFailureCount: 3),
            4_000_000_000
        )
        XCTAssertNil(
            TeamOrchestrator.automaticProjectRestoreRetryDelayNanoseconds(afterFailureCount: 4)
        )
    }

    func testRemoteProjectPresentationIDUsesStableUUIDInsteadOfDisplayName() {
        XCTAssertEqual(
            TeamOrchestrator.remoteProjectPresentationID(teamUUID: "uuid-a"),
            "team:uuid-a"
        )
        XCTAssertNotEqual(
            TeamOrchestrator.remoteProjectPresentationID(teamUUID: "uuid-a"),
            TeamOrchestrator.remoteProjectPresentationID(teamUUID: "uuid-b")
        )
    }

    func testProjectLayoutCapturesSurfaceIDsAndDividerTree() throws {
        let leader = Data(repeating: 0x11, count: 16)
        let worker = Data(repeating: 0x22, count: 16)
        let leaderTab = UUID().uuidString
        let workerTab = UUID().uuidString
        let frame = PixelRect(x: 0, y: 0, width: 100, height: 100)
        let tree = ExternalTreeNode.split(ExternalSplitNode(
            id: UUID().uuidString,
            orientation: "horizontal",
            dividerPosition: 0.37,
            first: .pane(ExternalPaneNode(
                id: UUID().uuidString, frame: frame,
                tabs: [ExternalTab(id: leaderTab, title: "Leader")],
                selectedTabId: leaderTab
            )),
            second: .pane(ExternalPaneNode(
                id: UUID().uuidString, frame: frame,
                tabs: [ExternalTab(id: workerTab, title: "Worker")],
                selectedTabId: workerTab
            ))
        ))

        let snapshot = try XCTUnwrap(ProjectPresentationLayoutSnapshot.capture(
            projectID: "team:layout",
            tree: tree,
            surfaceIDByTabID: [leaderTab: leader, workerTab: worker],
            focusedSurfaceID: worker
        ))
        let roundTrip = try JSONDecoder().decode(
            ProjectPresentationLayoutSnapshot.self,
            from: JSONEncoder().encode(snapshot)
        )

        XCTAssertEqual(roundTrip, snapshot)
        XCTAssertEqual(roundTrip.surfaceIDs, [leader, worker])
        XCTAssertTrue(roundTrip.canApply(to: [leader, worker]))
        XCTAssertFalse(roundTrip.canApply(to: [leader]))
        guard case .split(let orientation, let divider, _, _) = roundTrip.root else {
            return XCTFail("expected split root")
        }
        XCTAssertEqual(orientation, .horizontal)
        XCTAssertEqual(divider, 0.37, accuracy: 0.0001)
    }

    func testProjectLayoutRejectsPartialAndMultiTabLeaves() {
        let first = Data([0x01])
        let second = Data([0x02])
        let duplicate = ProjectPresentationLayoutSnapshot(
            projectID: "team:duplicate",
            root: .split(
                orientation: .vertical, dividerPosition: 0.5,
                first: .pane(.init(surfaceID: first)),
                second: .pane(.init(surfaceID: first))
            ),
            focusedSurfaceID: first
        )
        XCTAssertFalse(duplicate.isValid)

        let badGeometry = ProjectPresentationLayoutSnapshot(
            projectID: "team:bad-geometry",
            root: .split(
                orientation: .horizontal, dividerPosition: 1.5,
                first: .pane(.init(surfaceID: first)),
                second: .pane(.init(surfaceID: second))
            ),
            focusedSurfaceID: first
        )
        XCTAssertFalse(badGeometry.isValid)
    }

    func testProjectLayoutDividerValidationMatchesRestoreRange() {
        let first = Data([0x01])
        let second = Data([0x02])
        let snapshot: (Double) -> ProjectPresentationLayoutSnapshot = { dividerPosition in
            ProjectPresentationLayoutSnapshot(
                projectID: "team:divider-boundary",
                root: .split(
                    orientation: .horizontal, dividerPosition: dividerPosition,
                    first: .pane(.init(surfaceID: first)),
                    second: .pane(.init(surfaceID: second))
                ),
                focusedSurfaceID: first
            )
        }

        XCTAssertFalse(snapshot(0).isValid)
        XCTAssertTrue(snapshot(0.1).isValid)
        XCTAssertTrue(snapshot(0.9).isValid)
        XCTAssertFalse(snapshot(1).isValid)
    }

    @MainActor
    func testCanonicalProjectFallbackBuildsLeaderAndAgentGrid() throws {
        let workspace = Workspace(title: "canonical-project-grid")
        let leader = try XCTUnwrap(workspace.focusedPanelId)
        var agents: [UUID] = []
        var splitFrom = leader
        for _ in 0..<4 {
            let panel = try XCTUnwrap(workspace.newTerminalSplit(
                from: splitFrom, orientation: .horizontal, focus: false
            )?.id)
            agents.append(panel)
            splitFrom = panel
        }

        XCTAssertTrue(workspace.applyCanonicalProjectPresentationGrid(
            leaderPanelID: leader, agentPanelIDs: agents,
            columnCount: 2, focusedSurfaceID: nil, restoreFocus: false
        ))
        guard case .split(let root) = workspace.bonsplitController.treeSnapshot(),
              case .pane = root.first,
              case .split(let agentColumns) = root.second,
              case .split(let firstColumn) = agentColumns.first,
              case .split(let secondColumn) = agentColumns.second
        else {
            return XCTFail("expected leader | 2x2 agent grid")
        }
        XCTAssertEqual(root.orientation, "horizontal")
        XCTAssertEqual(root.dividerPosition, 0.5, accuracy: 0.001)
        XCTAssertEqual(agentColumns.orientation, "horizontal")
        XCTAssertEqual(firstColumn.orientation, "vertical")
        XCTAssertEqual(secondColumn.orientation, "vertical")
    }

    @MainActor
    func testCanonicalProjectFallbackRestoresRequestedFocus() throws {
        let workspace = Workspace(title: "canonical-project-focus")
        let leader = try XCTUnwrap(workspace.focusedPanelId)
        let firstAgent = try XCTUnwrap(workspace.newTerminalSplit(
            from: leader, orientation: .horizontal, focus: false
        )?.id)
        let secondAgent = try XCTUnwrap(workspace.newTerminalSplit(
            from: firstAgent, orientation: .horizontal, focus: false
        )?.id)
        let leaderSurface = Data(repeating: 0x10, count: 16)
        let firstSurface = Data(repeating: 0x11, count: 16)
        let secondSurface = Data(repeating: 0x12, count: 16)
        workspace.debugProjectLayoutSurfaceIDs = [
            leader: leaderSurface, firstAgent: firstSurface, secondAgent: secondSurface,
        ]

        XCTAssertTrue(workspace.applyCanonicalProjectPresentationGrid(
            leaderPanelID: leader,
            agentPanelIDs: [firstAgent, secondAgent],
            columnCount: 1,
            focusedSurfaceID: secondSurface,
            restoreFocus: true
        ))
        XCTAssertEqual(workspace.focusedPanelId, secondAgent)
    }

    @MainActor
    func testCanonicalProjectFallbackSupportsLeaderOnlyProject() throws {
        let workspace = Workspace(title: "canonical-project-leader-only")
        let leader = try XCTUnwrap(workspace.focusedPanelId)
        let leaderSurface = Data(repeating: 0x13, count: 16)
        workspace.debugProjectLayoutSurfaceIDs = [leader: leaderSurface]

        XCTAssertTrue(workspace.applyCanonicalProjectPresentationGrid(
            leaderPanelID: leader,
            agentPanelIDs: [],
            columnCount: 1,
            focusedSurfaceID: leaderSurface,
            restoreFocus: true
        ))
        XCTAssertEqual(workspace.bonsplitController.allPaneIds.count, 1)
        XCTAssertEqual(workspace.focusedPanelId, leader)
    }

    @MainActor
    func testProjectRestoreRebuildsStaleRosterAfterCommitAndRestoresFocus() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-restore-test-(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProjectPresentationLayoutStore(
            fileURL: directory.appendingPathComponent("layouts.json")
        )
        let workspace = Workspace(title: "project-restore-stale-roster")
        let anchor = try XCTUnwrap(workspace.focusedPanelId)
        let leader = try XCTUnwrap(workspace.newTerminalSplit(
            from: anchor, orientation: .horizontal, focus: false
        )?.id)
        let firstAgent = try XCTUnwrap(workspace.newTerminalSplit(
            from: leader, orientation: .horizontal, focus: false
        )?.id)
        let secondAgent = try XCTUnwrap(workspace.newTerminalSplit(
            from: firstAgent, orientation: .horizontal, focus: false
        )?.id)
        let leaderSurface = Data(repeating: 0x20, count: 16)
        let firstSurface = Data(repeating: 0x21, count: 16)
        let secondSurface = Data(repeating: 0x22, count: 16)
        let retiredSurface = Data(repeating: 0x23, count: 16)
        workspace.debugProjectLayoutSurfaceIDs = [
            leader: leaderSurface, firstAgent: firstSurface, secondAgent: secondSurface,
        ]
        let projectID = "team:stale-roster"
        let stale = ProjectPresentationLayoutSnapshot(
            projectID: projectID,
            root: .split(
                orientation: .horizontal, dividerPosition: 0.4,
                first: .pane(.init(surfaceID: leaderSurface)),
                second: .split(
                    orientation: .vertical, dividerPosition: 0.6,
                    first: .pane(.init(surfaceID: firstSurface)),
                    second: .pane(.init(surfaceID: retiredSurface))
                )
            ),
            focusedSurfaceID: firstSurface
        )
        store.save(stale)

        let outcome = TeamOrchestrator.shared.finalizeRestoredProjectLayout(
            projectID: projectID,
            workspace: workspace,
            anchorPanelID: anchor,
            leaderPanelID: leader,
            agentPanelIDs: [firstAgent, secondAgent],
            restoreFocus: true,
            layoutStore: store
        )

        XCTAssertEqual(outcome, .rebuiltCanonical)
        let rebuilt = try XCTUnwrap(store.snapshot(projectID: projectID))
        XCTAssertEqual(rebuilt.surfaceIDs, [leaderSurface, firstSurface, secondSurface])
        XCTAssertEqual(rebuilt.focusedSurfaceID, firstSurface)
        XCTAssertNil(workspace.panels[anchor])
        XCTAssertEqual(workspace.focusedPanelId, firstAgent)
        XCTAssertEqual(workspace.bonsplitController.allPaneIds.count, 3)
    }

    @MainActor
    func testExplicitProjectLayoutResetReplacesBrokenSnapshot() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-layout-reset-(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProjectPresentationLayoutStore(
            fileURL: directory.appendingPathComponent("layouts.json")
        )
        let workspace = Workspace(title: "explicit-layout-reset")
        let leader = try XCTUnwrap(workspace.focusedPanelId)
        var agents: [UUID] = []
        var splitFrom = leader
        for _ in 0..<4 {
            let panel = try XCTUnwrap(workspace.newTerminalSplit(
                from: splitFrom, orientation: .horizontal, focus: false
            )?.id)
            agents.append(panel)
            splitFrom = panel
        }
        let surfaces = (0..<5).map { Data(repeating: UInt8(0x40 + $0), count: 16) }
        workspace.debugProjectLayoutSurfaceIDs = Dictionary(
            uniqueKeysWithValues: zip([leader] + agents, surfaces)
        )
        let projectID = "team:explicit-reset"
        store.save(try XCTUnwrap(workspace.projectPresentationLayoutSnapshot(projectID: projectID)))

        XCTAssertTrue(TeamOrchestrator.shared.rebuildCanonicalProjectPresentationLayout(
            projectID: projectID,
            workspace: workspace,
            leaderPanelID: leader,
            agentPanelIDs: agents,
            focusedSurfaceID: surfaces[3],
            restoreFocus: true,
            layoutStore: store
        ))
        let reset = try XCTUnwrap(store.snapshot(projectID: projectID))
        XCTAssertEqual(reset.surfaceIDs, Set(surfaces))
        XCTAssertEqual(reset.focusedSurfaceID, surfaces[3])
        guard case let .split(rootOrientation, _, rootFirst, rootSecond) = reset.root,
              case .pane = rootFirst,
              case let .split(agentOrientation, _, _, _) = rootSecond
        else { return XCTFail("expected canonical leader | agent-grid topology") }
        XCTAssertEqual(rootOrientation, .horizontal)
        XCTAssertEqual(agentOrientation, .horizontal)
    }

    @MainActor
    func testCanonicalRebuildRefusesUnknownPanelWithoutMutatingTree() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-layout-reset-refusal-(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProjectPresentationLayoutStore(
            fileURL: directory.appendingPathComponent("layouts.json")
        )
        let workspace = Workspace(title: "explicit-layout-reset-refusal")
        let leader = try XCTUnwrap(workspace.focusedPanelId)
        let before = workspace.bonsplitController.treeSnapshot()

        XCTAssertFalse(TeamOrchestrator.shared.rebuildCanonicalProjectPresentationLayout(
            projectID: "team:refused-reset",
            workspace: workspace,
            leaderPanelID: leader,
            agentPanelIDs: [UUID()],
            focusedSurfaceID: nil,
            restoreFocus: true,
            layoutStore: store
        ))
        XCTAssertEqual(workspace.bonsplitController.treeSnapshot(), before)
        XCTAssertNil(store.snapshot(projectID: "team:refused-reset"))
    }

    @MainActor
    func testProjectRestoreKeepsStaleSnapshotWhenCanonicalCommitFails() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-restore-failure-(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProjectPresentationLayoutStore(
            fileURL: directory.appendingPathComponent("layouts.json")
        )
        let workspace = Workspace(title: "project-restore-failure")
        let leader = try XCTUnwrap(workspace.focusedPanelId)
        let leaderSurface = Data(repeating: 0x30, count: 16)
        let retiredSurface = Data(repeating: 0x31, count: 16)
        workspace.debugProjectLayoutSurfaceIDs = [leader: leaderSurface]
        let projectID = "team:failed-rebuild"
        let stale = ProjectPresentationLayoutSnapshot(
            projectID: projectID,
            root: .split(
                orientation: .horizontal, dividerPosition: 0.5,
                first: .pane(.init(surfaceID: leaderSurface)),
                second: .pane(.init(surfaceID: retiredSurface))
            ),
            focusedSurfaceID: leaderSurface
        )
        store.save(stale)

        let outcome = TeamOrchestrator.shared.finalizeRestoredProjectLayout(
            projectID: projectID,
            workspace: workspace,
            anchorPanelID: nil,
            leaderPanelID: leader,
            agentPanelIDs: [UUID()],
            restoreFocus: true,
            layoutStore: store
        )

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(store.snapshot(projectID: projectID), stale)
    }

    @MainActor
    func testProjectLayoutReordersLivePanelsAndRestoresNestedDividers() throws {
        let workspace = Workspace(title: "layout-test")
        let firstPanel = try XCTUnwrap(workspace.focusedPanelId)
        let secondPanel = try XCTUnwrap(workspace.newTerminalSplit(
            from: firstPanel, orientation: .vertical, focus: false
        )?.id)
        let thirdPanel = try XCTUnwrap(workspace.newTerminalSplit(
            from: secondPanel, orientation: .horizontal, focus: false
        )?.id)
        let a = Data(repeating: 0xa1, count: 16)
        let b = Data(repeating: 0xb2, count: 16)
        let c = Data(repeating: 0xc3, count: 16)
        workspace.debugProjectLayoutSurfaceIDs = [
            firstPanel: a, secondPanel: b, thirdPanel: c,
        ]
        let pane: (Data) -> ProjectPresentationLayoutSnapshot.Node = { surfaceID in
            .pane(.init(surfaceID: surfaceID))
        }
        let desired = ProjectPresentationLayoutSnapshot(
            projectID: "team:live-layout",
            root: .split(
                orientation: .horizontal, dividerPosition: 0.31,
                first: pane(c),
                second: .split(
                    orientation: .vertical, dividerPosition: 0.64,
                    first: pane(a), second: pane(b)
                )
            ),
            focusedSurfaceID: b
        )

        XCTAssertTrue(workspace.applyProjectPresentationLayout(desired, restoreFocus: true))
        let actual = try XCTUnwrap(workspace.projectPresentationLayoutSnapshot(
            projectID: desired.projectID
        ))
        XCTAssertEqual(actual.root.surfaceIDs, [c, a, b])
        XCTAssertEqual(actual.focusedSurfaceID, b)
        guard case .split(let rootOrientation, let rootDivider, _, let second) = actual.root,
              case .split(let nestedOrientation, let nestedDivider, _, _) = second else {
            return XCTFail("expected nested split tree")
        }
        XCTAssertEqual(rootOrientation, .horizontal)
        XCTAssertEqual(rootDivider, 0.31, accuracy: 0.01)
        XCTAssertEqual(nestedOrientation, .vertical)
        XCTAssertEqual(nestedDivider, 0.64, accuracy: 0.01)
    }

    @MainActor
    func testProjectLayoutMismatchDoesNotMutateLiveTree() throws {
        let workspace = Workspace(title: "layout-mismatch")
        let firstPanel = try XCTUnwrap(workspace.focusedPanelId)
        let secondPanel = try XCTUnwrap(workspace.newTerminalSplit(
            from: firstPanel, orientation: .horizontal, focus: false
        )?.id)
        let a = Data([0x01])
        let b = Data([0x02])
        workspace.debugProjectLayoutSurfaceIDs = [firstPanel: a, secondPanel: b]
        let before = workspace.bonsplitController.treeSnapshot()
        let stale = ProjectPresentationLayoutSnapshot(
            projectID: "team:stale",
            root: .pane(.init(surfaceID: a)),
            focusedSurfaceID: a
        )

        XCTAssertFalse(workspace.applyProjectPresentationLayout(stale, restoreFocus: false))
        XCTAssertEqual(workspace.bonsplitController.treeSnapshot(), before)
    }

    @MainActor
    func testAtomicExternalTreeRejectsDuplicateTabsWithoutMutation() throws {
        let workspace = Workspace(title: "atomic-layout")
        let firstPanel = try XCTUnwrap(workspace.focusedPanelId)
        _ = try XCTUnwrap(workspace.newTerminalSplit(
            from: firstPanel, orientation: .horizontal, focus: false
        ))
        let before = workspace.bonsplitController.treeSnapshot()
        let tabID = try XCTUnwrap(workspace.bonsplitController.allTabIds.first)
        let frame = PixelRect(x: 0, y: 0, width: 0, height: 0)
        let duplicate = ExternalTreeNode.split(ExternalSplitNode(
            id: UUID().uuidString, orientation: "horizontal", dividerPosition: 0.4,
            first: .pane(ExternalPaneNode(
                id: UUID().uuidString, frame: frame,
                tabs: [ExternalTab(id: tabID.uuid.uuidString, title: "A")],
                selectedTabId: tabID.uuid.uuidString
            )),
            second: .pane(ExternalPaneNode(
                id: UUID().uuidString, frame: frame,
                tabs: [ExternalTab(id: tabID.uuid.uuidString, title: "A")],
                selectedTabId: tabID.uuid.uuidString
            ))
        ))

        XCTAssertFalse(workspace.bonsplitController.applyExternalTreeAtomically(duplicate))
        XCTAssertEqual(workspace.bonsplitController.treeSnapshot(), before)
    }

    @MainActor
    func testProjectLayoutStoreRoundTripsAndIgnoresCorruption() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-layout-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("layouts.json")
        let surface = Data(repeating: 0x33, count: 16)
        let snapshot = ProjectPresentationLayoutSnapshot(
            projectID: "team:store",
            root: .pane(.init(surfaceID: surface)),
            focusedSurfaceID: surface
        )
        let store = ProjectPresentationLayoutStore(fileURL: file)
        store.save(snapshot)
        store.waitForPendingWritesForTests()
        XCTAssertEqual(
            ProjectPresentationLayoutStore(fileURL: file).snapshot(projectID: "team:store"),
            snapshot
        )
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        try Data("not-json".utf8).write(to: file)
        XCTAssertNil(
            ProjectPresentationLayoutStore(fileURL: file).snapshot(projectID: "team:store")
        )
    }

    func testRemoteProjectManifestRetriesOnlyRecoverableHostState() {
        for code in [
            "persistence_failed",
            "leader_surface_missing",
            "member_surface_missing",
            "member_surface_mismatch",
        ] {
            XCTAssertTrue(TeamOrchestrator.remoteProjectManifestShouldRetry(errorCode: code))
        }
        for code in ["not_owner", "invalid_manifest", "invalid_member"] {
            XCTAssertFalse(TeamOrchestrator.remoteProjectManifestShouldRetry(errorCode: code))
        }
    }

    @MainActor
    func testRemotePresentationAttachNeedsAResolvedRouteButNotAnExistingTunnel() {
        let leaderID = Data(repeating: 0x42, count: 16)
        XCTAssertTrue(TeamOrchestrator.remotePresentationCanAttach(
            leaderSurfaceID: leaderID,
            isConnected: true,
            hasResolvedTeamRoute: true
        ))
        XCTAssertFalse(TeamOrchestrator.remotePresentationCanAttach(
            leaderSurfaceID: leaderID,
            isConnected: false,
            hasResolvedTeamRoute: true
        ))
        XCTAssertFalse(TeamOrchestrator.remotePresentationCanAttach(
            leaderSurfaceID: Data(),
            isConnected: true,
            hasResolvedTeamRoute: true
        ))
        XCTAssertFalse(TeamOrchestrator.remotePresentationCanAttach(
            leaderSurfaceID: leaderID,
            isConnected: true,
            hasResolvedTeamRoute: false
        ))
        XCTAssertTrue(TeamOrchestrator.shouldOfferRemoteManifest(
            hasLocalTeam: false,
            localPresentationOwnedByRequester: false,
            localRevision: 0,
            remoteRevision: 1
        ))
        XCTAssertTrue(TeamOrchestrator.shouldOfferRemoteManifest(
            hasLocalTeam: true,
            localPresentationOwnedByRequester: false,
            localRevision: 1,
            remoteRevision: 2
        ))
        XCTAssertFalse(TeamOrchestrator.shouldOfferRemoteManifest(
            hasLocalTeam: true,
            localPresentationOwnedByRequester: false,
            localRevision: 2,
            remoteRevision: 2
        ))
        XCTAssertFalse(TeamOrchestrator.shouldOfferRemoteManifest(
            hasLocalTeam: true,
            localPresentationOwnedByRequester: true,
            localRevision: 0,
            remoteRevision: 2
        ))
    }

    @MainActor
    func testRemoteManifestRefusesPartialOrMultiHostTopology() {
        func member(hostKey: String?, surfaceByte: UInt8?) -> TeamOrchestrator.AgentMember {
            TeamOrchestrator.AgentMember(
                id: UUID().uuidString,
                name: "reviewer",
                teamName: "durable-demo",
                cli: "codex",
                launchCommand: "codex",
                model: "gpt-5",
                agentType: "reviewer",
                color: "green",
                instructions: "",
                workspaceId: UUID(),
                panelId: UUID(),
                createdAt: Date(),
                remoteSurfaceID: surfaceByte.map { Data(repeating: $0, count: 16) },
                remoteSurfaceSpawned: true,
                remoteAgentSurface: true,
                hostKey: hostKey
            )
        }

        let host = "ssh:root@jw-server"
        XCTAssertTrue(TeamOrchestrator.remoteManifestCoversEveryAgent(
            [member(hostKey: host, surfaceByte: 1)],
            hostKey: host
        ))
        XCTAssertFalse(TeamOrchestrator.remoteManifestCoversEveryAgent(
            [member(hostKey: "ssh:root@another-host", surfaceByte: 2)],
            hostKey: host
        ))
        XCTAssertFalse(TeamOrchestrator.remoteManifestCoversEveryAgent(
            [member(hostKey: host, surfaceByte: nil)],
            hostKey: host
        ))
    }

    // MARK: - Remote leader foreground confirmation

    /// Gate policy: `repl`/`adopted` never launch a CLI on the remote-leader
    /// attach path, so there is nothing for a foreground-busy signal to
    /// confirm — gating on it there would fail every attach in those modes.
    func testRemoteLeaderForegroundConfirmationIsSkippedForReplAndAdopted() {
        XCTAssertFalse(TeamOrchestrator.remoteLeaderNeedsForegroundConfirmation(leaderMode: "repl"))
        XCTAssertFalse(TeamOrchestrator.remoteLeaderNeedsForegroundConfirmation(leaderMode: "adopted"))
        XCTAssertTrue(TeamOrchestrator.remoteLeaderNeedsForegroundConfirmation(leaderMode: "claude"))
        XCTAssertTrue(TeamOrchestrator.remoteLeaderNeedsForegroundConfirmation(leaderMode: "codex"))
    }

    /// Regression for the bug this gate exists to close: a plain shell that
    /// never execs the requested CLI must not read as confirmed, even though
    /// its surface exists and is otherwise ordinary.
    func testRemoteLeaderSurfaceConfirmsForegroundOnlyWhenKnownAndBusy() {
        let surfaceID = Data(repeating: 0x7, count: 16)
        func surface(known: Bool, busy: Bool, id: Data = surfaceID) -> Termmesh_Peer_V1_SurfaceInfo {
            var info = Termmesh_Peer_V1_SurfaceInfo()
            info.surfaceID = id
            info.foregroundBusyKnown = known
            info.foregroundBusy = busy
            return info
        }
        XCTAssertTrue(TeamOrchestrator.remoteLeaderSurfaceConfirmsForeground(
            surfaces: [surface(known: true, busy: true)], surfaceID: surfaceID
        ))
        // A plain shell: the surface exists, but nothing claimed the
        // foreground — exactly the observed "plain shell accepted as leader"
        // symptom this gate closes.
        XCTAssertFalse(TeamOrchestrator.remoteLeaderSurfaceConfirmsForeground(
            surfaces: [surface(known: true, busy: false)], surfaceID: surfaceID
        ))
        // A host that cannot answer the question at all must read as "not
        // yet", never as a false confirmation.
        XCTAssertFalse(TeamOrchestrator.remoteLeaderSurfaceConfirmsForeground(
            surfaces: [surface(known: false, busy: false)], surfaceID: surfaceID
        ))
        XCTAssertFalse(TeamOrchestrator.remoteLeaderSurfaceConfirmsForeground(
            surfaces: [surface(known: true, busy: true, id: Data(repeating: 0x9, count: 16))],
            surfaceID: surfaceID
        ))
        XCTAssertFalse(TeamOrchestrator.remoteLeaderSurfaceConfirmsForeground(
            surfaces: [], surfaceID: surfaceID
        ))
    }

    @MainActor
    func testRemoteManifestSignatureIgnoresTelemetryButTracksTopology() {
        var team = TeamOrchestrator.Team(
            id: "durable-demo",
            leaderSessionId: "leader",
            leaderMode: "claude",
            leaderModel: "",
            leaderCli: "claude",
            leaderPanelId: UUID(),
            leaderEndpoint: .peer(hostKey: "host-a"),
            workingDirectory: "/srv/demo",
            workspaceId: UUID(),
            agents: [],
            createdAt: Date(),
            worktreeMode: "off",
            teamUuid: "uuid-demo"
        )
        let initial = TeamOrchestrator.remoteProjectManifestSignature(team, hostKey: "host-a")
        team.leaderReady = true
        team.leaderFailureDescription = "telemetry only"
        XCTAssertEqual(
            initial,
            TeamOrchestrator.remoteProjectManifestSignature(team, hostKey: "host-a")
        )
        team.gitRepoRoot = "/srv/demo-v2"
        XCTAssertNotEqual(
            initial,
            TeamOrchestrator.remoteProjectManifestSignature(team, hostKey: "host-a")
        )
    }

    @MainActor
    func testOwnedRelayReconnectBackoffRetriesImmediatelyThenCapsAtThirtySeconds() {
        XCTAssertEqual(PeerRelaySession.reconnectDelaySeconds(attempt: 1), 0)
        XCTAssertEqual(PeerRelaySession.reconnectDelaySeconds(attempt: 2), 2)
        XCTAssertEqual(PeerRelaySession.reconnectDelaySeconds(attempt: 3), 4)
        XCTAssertEqual(PeerRelaySession.reconnectDelaySeconds(attempt: 6), 30)
        XCTAssertEqual(PeerRelaySession.reconnectDelaySeconds(attempt: 20), 30)
    }

    func testRelayPalettePrefixPreservesSourceTerminalDefaults() {
        let prefix = peerTerminalPalettePrefix(
            foreground: NSColor(
                srgbRed: CGFloat(0x12) / 255,
                green: CGFloat(0x34) / 255,
                blue: CGFloat(0x56) / 255,
                alpha: 1
            ),
            background: NSColor(
                srgbRed: CGFloat(0xAB) / 255,
                green: CGFloat(0xCD) / 255,
                blue: CGFloat(0xEF) / 255,
                alpha: 1
            )
        )

        XCTAssertEqual(
            prefix,
            Data("\u{1b}]10;rgb:1212/3434/5656\u{7}\u{1b}]11;rgb:abab/cdcd/efef\u{7}".utf8)
        )
    }

    func testTrimTrailingBlankRowsRemovesOnlyTrailingCRLF() {
        let crlf = "\r\n"
        func trim(_ text: String) -> Data {
            peerTerminalTrimTrailingBlankRows(Data(text.utf8))
        }

        XCTAssertEqual(trim("abc"), Data("abc".utf8))
        XCTAssertEqual(trim("abc\(crlf)\(crlf)\(crlf)"), Data("abc".utf8))
        XCTAssertEqual(trim("a\(crlf)\(crlf)b\(crlf)"), Data("a\(crlf)\(crlf)b".utf8))
        XCTAssertEqual(trim("\u{1b}[31mred\u{1b}[0m\(crlf)\(crlf)"), Data("\u{1b}[31mred\u{1b}[0m".utf8))
        XCTAssertEqual(trim("\(crlf)\(crlf)"), Data())
        XCTAssertEqual(trim(""), Data())
    }

    func testScrollbackWindowCutsOneScreenOffTheTopOfTheTail() {
        func window(
            _ tail: String, screenRows: Int, offset: Int, requested: UInt32? = nil, history: Int
        ) -> PeerSurfaceScrollback {
            peerScrollbackWindow(
                tail: Data(tail.utf8), screenRows: screenRows, offset: offset,
                requestedOffset: requested ?? UInt32(offset), historyRows: history
            )
        }
        let clearHome = "\u{1b}[H\u{1b}[J"
        let reset = "\u{1b}[0m"

        // Five rows read, three on screen, two rows up.
        let up = window("1\r\n2\r\n3\r\n4\r\n5", screenRows: 3, offset: 2, history: 10)
        XCTAssertEqual(up.ansi, Data("\(clearHome)1\r\n2\r\n3\(reset)".utf8))
        XCTAssertEqual(up.effectiveOffset, 2)
        XCTAssertFalse(up.atTop)
        XCTAssertEqual(up.totalRows, 10)

        // Offset 0 is the live screen alone, its trailing blank rows trimmed
        // so the cursor ends on the prompt row.
        let live = window("$ ls\r\n$ \r\n\r\n", screenRows: 4, offset: 0, history: 10)
        XCTAssertEqual(live.ansi, Data("\(clearHome)$ ls\r\n$ \(reset)".utf8))
        XCTAssertEqual(live.effectiveOffset, 0)

        // Asked past the oldest row: the caller clamped the read to history.
        let top = window("1\r\n2\r\n3\r\n4", screenRows: 2, offset: 2, requested: 9, history: 2)
        XCTAssertEqual(top.ansi, Data("\(clearHome)1\r\n2\(reset)".utf8))
        XCTAssertEqual(top.effectiveOffset, 2)
        XCTAssertTrue(top.atTop)

        // The byte cap halved the read: nothing changes on screen and the
        // offset stays where it was asked, so the view cannot jump down.
        let halved = window("7\r\n8\r\n9", screenRows: 2, offset: 6, history: 50)
        XCTAssertEqual(halved.ansi, Data())
        XCTAssertEqual(halved.effectiveOffset, 6)
        XCTAssertTrue(halved.atTop, "a window the cap cut short must stop further upward steps")
    }

    func testScrollbackBrowseContinuesAboveTheLocalScrollback() {
        typealias Outcome = ScrollbackBrowse.ChunkOutcome
        func top(_ history: UInt32) -> ScrollbackBrowse.LocalTop {
            ScrollbackBrowse.LocalTop(historyRows: history, screenRows: 24)
        }

        // Empty local scrollback (the #1327 path): enter one screen up, show
        // the window, and leave on the live screen at the bottom.
        let empty = ScrollbackBrowse()
        XCTAssertNil(empty.requestForWheel(up: true, step: 30, localTop: nil), "not at the local top")
        XCTAssertEqual(empty.requestForWheel(up: true, step: 30, localTop: top(0)), 24)
        XCTAssertEqual(empty.noteChunk(effectiveOffset: 24, atTop: false),
                       Outcome(followUp: nil, browsingAfter: true, paint: true, viewport: .bottom))
        XCTAssertEqual(empty.requestForWheel(up: false, step: 30, localTop: nil), 0)
        XCTAssertEqual(empty.noteChunk(effectiveOffset: 0, atTop: false),
                       Outcome(followUp: nil, browsingAfter: false, paint: true, viewport: nil))

        // 100 local history rows: the first window sits right above the
        // oldest local row whatever the host's step is, and coming back down
        // past it returns to the local top instead of asking for rows the
        // pane already holds.
        let held = ScrollbackBrowse()
        XCTAssertEqual(held.requestForWheel(up: true, step: 30, localTop: top(100)), 124)
        XCTAssertEqual(held.noteChunk(effectiveOffset: 124, atTop: false),
                       Outcome(followUp: nil, browsingAfter: true, paint: true, viewport: .bottom))
        XCTAssertEqual(held.requestForWheel(up: true, step: 30, localTop: nil), 154)
        XCTAssertEqual(held.noteChunk(effectiveOffset: 154, atTop: false).viewport, nil)
        XCTAssertEqual(held.requestForWheel(up: false, step: 30, localTop: nil), 124)
        _ = held.noteChunk(effectiveOffset: 124, atTop: false)
        XCTAssertEqual(held.requestForWheel(up: false, step: 30, localTop: nil), 0)
        XCTAssertEqual(held.noteChunk(effectiveOffset: 0, atTop: false),
                       Outcome(followUp: nil, browsingAfter: false, paint: true, viewport: .top))

        // Typing leaves on the live screen, not the local top.
        let typed = ScrollbackBrowse()
        _ = typed.requestForWheel(up: true, step: 30, localTop: top(100))
        _ = typed.noteChunk(effectiveOffset: 124, atTop: false)
        XCTAssertEqual(typed.requestForExit(), 0)
        XCTAssertEqual(typed.noteChunk(effectiveOffset: 0, atTop: false).viewport, nil)

        // The host has nothing older than the local rows: paint nothing, end
        // the browse, and leave the next wheel at that local top to the local
        // view. More local rows later make it worth asking again.
        let shallow = ScrollbackBrowse()
        XCTAssertEqual(shallow.requestForWheel(up: true, step: 30, localTop: top(100)), 124)
        XCTAssertEqual(shallow.noteChunk(effectiveOffset: 100, atTop: true),
                       Outcome(followUp: nil, browsingAfter: false, paint: false, viewport: nil))
        XCTAssertFalse(shallow.isBrowsing)
        XCTAssertNil(shallow.requestForWheel(up: true, step: 30, localTop: top(100)))
        XCTAssertEqual(shallow.requestForWheel(up: true, step: 30, localTop: top(130)), 154)

        // Nothing on either side: an empty local scrollback and a host with
        // no history (offset 0). The browse must not start, and the next
        // step at the same local top must stay local instead of asking the
        // host again; a new GridSnapshot makes it worth asking once more.
        let bare = ScrollbackBrowse()
        XCTAssertEqual(bare.requestForWheel(up: true, step: 30, localTop: top(0)), 24)
        XCTAssertEqual(bare.noteChunk(effectiveOffset: 0, atTop: true),
                       Outcome(followUp: nil, browsingAfter: false, paint: false, viewport: nil))
        XCTAssertNil(bare.requestForWheel(up: true, step: 30, localTop: top(0)),
                     "a host with nothing older was asked again at the same local top")
        bare.markHostCapable()
        XCTAssertEqual(bare.requestForWheel(up: true, step: 30, localTop: top(0)), 24)

        // A few older rows: show the host's top window and stop there.
        let partial = ScrollbackBrowse()
        _ = partial.requestForWheel(up: true, step: 30, localTop: top(100))
        XCTAssertEqual(partial.noteChunk(effectiveOffset: 110, atTop: true),
                       Outcome(followUp: nil, browsingAfter: true, paint: true, viewport: .bottom))
        XCTAssertNil(partial.requestForWheel(up: true, step: 30, localTop: nil))
    }

    func testDumpsShareLineStructureComparesLineCounts() {
        func share(_ styled: String, _ plain: String) -> Bool {
            peerTerminalDumpsShareLineStructure(styled: Data(styled.utf8), plain: Data(plain.utf8))
        }

        XCTAssertTrue(share("\u{1b}[31ma\u{1b}[0m\r\nb\r\nc", "a\nb\nc"))
        XCTAssertFalse(share("abcd\r\nef\r\ngh", "abcdef\ngh"))
        XCTAssertTrue(share("a\r\nb\r\n\r\n\r\n", "a\r\nb\r\n"))
        XCTAssertTrue(share("", ""))
        XCTAssertFalse(share("a", ""))
        XCTAssertFalse(share("", "a"))
        XCTAssertTrue(share("a\r\nb\r\nc", "a\r\nb\r\nc"))
    }

    // MARK: - Reconnect surface match (terminal panes only)

    private func surface(
        id: UInt8, title: String, type: String = "terminal", attachable: Bool = true
    ) -> Termmesh_Peer_V1_SurfaceInfo {
        var info = Termmesh_Peer_V1_SurfaceInfo()
        info.surfaceID = Data(repeating: id, count: 16)
        info.title = title
        info.surfaceType = type
        info.attachable = attachable
        return info
    }

    @MainActor
    func testReconnectMatchPrefersSameSurfaceIdOverSameTitle() {
        let wanted = surface(id: 1, title: "build")
        let byTitle = surface(id: 2, title: "build")
        let match = PeerClientCoordinator.reconnectSurfaceMatch(
            surfaces: [byTitle, wanted], wanted: wanted
        )
        XCTAssertEqual(match?.surfaceID, wanted.surfaceID)
    }

    /// After a host restart every fresh shell is titled `shell`. A pane whose
    /// shell is gone must report it gone, not take over another one.
    @MainActor
    func testReconnectMatchDoesNotFallBackToASurfaceWithTheSameTitle() {
        let wanted = surface(id: 1, title: "shell")
        let freshShell = surface(id: 2, title: "shell")
        XCTAssertNil(
            PeerClientCoordinator.reconnectSurfaceMatch(
                surfaces: [freshShell], wanted: wanted
            )
        )
    }

    /// Reconnect replaces a TERMINAL pane — attaching an agent would pick
    /// callback delivery only for `openRemotePane` to refuse it, tearing the
    /// fresh session down behind a "Reconnect Failed" alert. The reconnect
    /// must say "Surface Gone" instead.
    @MainActor
    func testReconnectMatchSkipsAgentSurfaces() {
        let wanted = surface(id: 1, title: "reviewer")
        let agentSameID = surface(id: 1, title: "reviewer", type: "agent")
        XCTAssertNil(
            PeerClientCoordinator.reconnectSurfaceMatch(
                surfaces: [agentSameID], wanted: wanted
            )
        )
    }

    @MainActor
    func testReconnectMatchSkipsUnattachableSurfaces() {
        let wanted = surface(id: 1, title: "build")
        let unattachable = surface(id: 1, title: "build", attachable: false)
        XCTAssertNil(
            PeerClientCoordinator.reconnectSurfaceMatch(
                surfaces: [unattachable], wanted: wanted
            )
        )
    }

    private final class RunnerMockHost: @unchecked Sendable {
        enum Failure: Error {
            case syscall(String, Int32)
            case unexpectedMessage(String)
            case timedOut(String)
            case stopped(String)
        }

        let socketPath: String
        let surfaceID = Data(repeating: 0xA5, count: 16)
        private let lock = NSLock()
        private var listenerFD: Int32 = -1
        private var attachedSurfaceIDs: [Data] = []
        /// Set when the listener starts, not when this object is built, and
        /// generous on purpose. Its job is to stop a wedged test hanging
        /// forever — not to assert how fast the machine is. At eight seconds
        /// from construction it was doing the latter: the XCTest host here is
        /// the whole term-mesh app, a passing run already spent ~6s of the
        /// budget, and on a loaded machine the host gave up mid-handshake and
        /// closed the listener, which the client then saw as ENOTCONN.
        private var deadline: Date = .distantFuture
        private static let listenerBudget: TimeInterval = 120
        private static let pollSliceMS: Double = 50
        private var stopped = false
        private var isStopped: Bool { lock.withLock { stopped } }

        init(socketPath: String) {
            self.socketPath = socketPath
        }

        func start() throws -> Task<Void, Error> {
            deadline = Date().addingTimeInterval(Self.listenerBudget)
            unlink(socketPath)
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw Failure.syscall("socket", errno) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let path = Array(socketPath.utf8)
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            guard path.count < capacity else {
                close(fd)
                throw Failure.syscall("socket path", ENAMETOOLONG)
            }
            withUnsafeMutablePointer(to: &address.sun_path) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { bytes in
                    for (offset, byte) in path.enumerated() {
                        bytes[offset] = CChar(bitPattern: byte)
                    }
                }
            }
            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0 else {
                let code = errno
                close(fd)
                throw Failure.syscall("bind", code)
            }
            guard listen(fd, 2) == 0 else {
                let code = errno
                close(fd)
                throw Failure.syscall("listen", code)
            }
            listenerFD = fd
            return Task.detached { [self] in
                defer {
                    finishListener(fd)
                }
                for launchIndex in 0..<2 {
                    try waitForEvent(fd: fd, event: Int16(POLLIN), operation: "accept")
                    let client = Darwin.accept(fd, nil, nil)
                    guard client >= 0 else { throw Failure.syscall("accept", errno) }
                    defer { close(client) }
                    try handle(client: client, launchIndex: launchIndex)
                }
            }
        }

        /// Asks the serving task to end; it closes its own descriptors within
        /// one poll slice (see `waitForEvent`).
        func stop() {
            lock.withLock { stopped = true }
            unlink(socketPath)
        }

        private func finishListener(_ fd: Int32) {
            lock.lock()
            let ownsListener = listenerFD == fd
            if ownsListener { listenerFD = -1 }
            lock.unlock()
            if ownsListener { close(fd) }
            unlink(socketPath)
        }

        func attachedIDs() -> [Data] {
            lock.lock()
            defer { lock.unlock() }
            return attachedSurfaceIDs
        }

        func remainingDeadlineNanoseconds() -> UInt64 {
            UInt64(max(deadline.timeIntervalSinceNow, 0) * 1_000_000_000)
        }

        /// Polls in slices and checks `isStopped` between them. On macOS neither
        /// `shutdown` nor `close` wakes a thread already parked in `poll` on a
        /// listening socket, so a single poll for the whole budget kept its
        /// cooperative-pool thread until the budget ran out, long after `stop()`.
        /// With a pool's worth of those parked, a later test's host did not get a
        /// thread before its client timed out.
        private func waitForEvent(fd: Int32, event: Int16, operation: String) throws {
            while true {
                guard !isStopped else { throw Failure.stopped(operation) }
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else { throw Failure.timedOut(operation) }
                var descriptor = pollfd(fd: fd, events: event, revents: 0)
                let timeoutMS = Int32(min(remaining * 1_000, Self.pollSliceMS))
                let result = Darwin.poll(&descriptor, 1, timeoutMS)
                if result < 0 && errno == EINTR { continue }
                if result == 0 { continue }
                guard result > 0 else {
                    throw Failure.syscall("poll \(operation)", errno)
                }
                guard descriptor.revents & event != 0 else {
                    throw Failure.syscall("poll \(operation)", ECONNRESET)
                }
                return
            }
        }

        private func handle(client: Int32, launchIndex: Int) throws {
            guard case .hello = try readEnvelope(client).payload else {
                throw Failure.unexpectedMessage("expected Hello")
            }
            var hello = Termmesh_Peer_V1_Hello()
            hello.protocolVersion = "1.0.0"
            hello.peerID = Data(repeating: 0x11, count: 16)
            hello.displayName = "runner-mock"
            hello.appVersion = "test"
            hello.capabilities = [PeerCapability.surfaceEnsureV1]
            try send(client) { $0.hello = hello }

            var challenge = Termmesh_Peer_V1_AuthChallenge()
            challenge.nonce = Data(repeating: 0x22, count: 32)
            challenge.supportedMethods = ["ssh-passthrough"]
            try send(client) { $0.authChallenge = challenge }
            guard case .auth = try readEnvelope(client).payload else {
                throw Failure.unexpectedMessage("expected Auth")
            }
            var authResult = Termmesh_Peer_V1_AuthResult()
            authResult.accepted = true
            authResult.sessionID = Data(repeating: UInt8(launchIndex + 1), count: 16)
            try send(client) { $0.authResult = authResult }

            guard case .ensureSurfaceRequest(let ensure) = try readEnvelope(client).payload else {
                throw Failure.unexpectedMessage("expected EnsureSurfaceRequest")
            }
            guard ensure.key == "runner:build:SECRET_KEY", ensure.cwd == "/app/runner" else {
                throw Failure.unexpectedMessage("unexpected runner spec")
            }
            var ensured = Termmesh_Peer_V1_EnsureSurfaceResponse()
            ensured.requestID = ensure.requestID
            ensured.result = launchIndex == 0 ? .created : .reused
            ensured.surfaceID = surfaceID
            ensured.instanceID = Data(repeating: 0xB6, count: 16)
            ensured.generation = 1
            ensured.pid = 4242
            ensured.specHash = Data(repeating: 0xC7, count: 32)
            try send(client) { $0.ensureSurfaceResponse = ensured }

            guard case .attachSurface(let attach) = try readEnvelope(client).payload else {
                throw Failure.unexpectedMessage("expected AttachSurface")
            }
            lock.lock()
            attachedSurfaceIDs.append(attach.surfaceID)
            lock.unlock()
            var attached = Termmesh_Peer_V1_AttachResult()
            attached.accepted = true
            attached.surfaceID = attach.surfaceID
            attached.grantedMode = attach.mode
            try send(client) { $0.attachResult = attached }
        }

        private func send(
            _ fd: Int32,
            configure: (inout Termmesh_Peer_V1_Envelope) -> Void
        ) throws {
            var envelope = Termmesh_Peer_V1_Envelope()
            configure(&envelope)
            try writeAll(fd, try encodeFrame(envelope))
        }

        private func readEnvelope(_ fd: Int32) throws -> Termmesh_Peer_V1_Envelope {
            var prefix = Data(count: 4)
            try readAll(fd, into: &prefix)
            let length = Int(prefix.withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
            })
            var payload = Data(count: length)
            try readAll(fd, into: &payload)
            var frame = prefix + payload
            guard let envelope = try decodeFrame(from: &frame) else {
                throw Failure.unexpectedMessage("incomplete frame")
            }
            return envelope
        }

        private func readAll(_ fd: Int32, into data: inout Data) throws {
            var offset = 0
            let totalCount = data.count
            while offset < totalCount {
                try waitForEvent(fd: fd, event: Int16(POLLIN), operation: "read")
                let count = data.withUnsafeMutableBytes {
                    Darwin.read(fd, $0.baseAddress! + offset, totalCount - offset)
                }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Failure.syscall("read", errno) }
                offset += count
            }
        }

        private func writeAll(_ fd: Int32, _ data: Data) throws {
            var offset = 0
            while offset < data.count {
                try waitForEvent(fd: fd, event: Int16(POLLOUT), operation: "write")
                let count = data.withUnsafeBytes {
                    Darwin.write(fd, $0.baseAddress! + offset, data.count - offset)
                }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Failure.syscall("write", errno) }
                offset += count
            }
        }
    }

    private func awaitHostCompletion(
        _ task: Task<Void, Error>,
        host: RunnerMockHost
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await task.value }
            group.addTask {
                try await Task.sleep(nanoseconds: host.remainingDeadlineNanoseconds())
                throw RunnerMockHost.Failure.timedOut("host task")
            }
            defer { group.cancelAll() }
            do {
                _ = try await group.next()
            } catch {
                host.stop()
                task.cancel()
                throw error
            }
        }
    }

    // MARK: - Host key identity

    func test_hostKey_identityAndLabels() {
        let ssh = PeerPaneHostSpec.ssh(target: "root@jw-server", remoteSockPath: "/run/user/0/tm-peer.sock", port: nil, identityFile: nil)
        XCTAssertEqual(ssh.hostKey, .ssh(target: "root@jw-server", remoteSockPath: "/run/user/0/tm-peer.sock", port: nil))
        XCTAssertEqual(ssh.hostKey.description, "ssh:root@jw-server:/run/user/0/tm-peer.sock")
        XCTAssertEqual(ssh.hostKey.shortLabel, "jw-server")
        XCTAssertEqual(ssh.hostKey.sshTarget, "root@jw-server")

        let direct = PeerPaneHostSpec.direct(sockPath: "/tmp/term-mesh-peer-501/peer.sock")
        XCTAssertEqual(direct.hostKey, .direct(sockPath: "/tmp/term-mesh-peer-501/peer.sock"))
        XCTAssertEqual(direct.hostKey.shortLabel, "peer.sock")
        XCTAssertNil(direct.hostKey.sshTarget)
    }

    func test_hostKey_sshDistinguishesRemoteSockPaths() {
        // One machine can host several daemons on different sockets —
        // pooling them onto one tunnel would connect a pane to the wrong
        // peer (cross-vendor panel finding, 2026-07-15). Same target +
        // same remote socket still pools.
        let a = PeerPaneHostSpec.ssh(target: "root@jw-server", remoteSockPath: "/run/user/0/a.sock", port: nil, identityFile: nil)
        let b = PeerPaneHostSpec.ssh(target: "root@jw-server", remoteSockPath: "/run/user/0/b.sock", port: nil, identityFile: nil)
        let a2 = PeerPaneHostSpec.ssh(target: "root@jw-server", remoteSockPath: "/run/user/0/a.sock", port: nil, identityFile: nil)
        XCTAssertNotEqual(a.hostKey, b.hostKey)
        XCTAssertEqual(a.hostKey, a2.hostKey)
    }

    // MARK: - Host accent determinism

    func test_hostAccent_isDeterministicPerHost() {
        let key = PeerPaneHostKey.ssh(target: "root@jw-server", remoteSockPath: "/run/user/0/tm-peer.sock", port: nil)
        XCTAssertEqual(PeerHostAccent.colors(for: key), PeerHostAccent.colors(for: key))
        XCTAssertEqual(
            PeerHostAccent.primaryColor(for: key),
            PeerHostAccent.primaryColor(for: key)
        )
    }

    private func savedHost(_ target: String, sock: String, daemonSock: String? = nil, port: Int? = nil) -> HostEntry {
        var host = HostEntry(
            id: "ssh:\(target)", displayName: target, connectionState: .connected,
            workspaces: [], activeSockPath: "", sshTarget: target, remoteSockPath: sock
        )
        host.sshPort = port
        host.sessionHostRemoteSockPath = daemonSock
        return host
    }

    func test_aPaneOnTheHostsDaemonTakesTheColorOfItsSidebarRow() {
        let row = savedHost("jinwoo@mac-sub", sock: "/tmp/term-mesh.sock", daemonSock: "/tmp/term-meshd-peer.sock")
        let other = savedHost("jinwoo@mac-sub2", sock: "/tmp/term-mesh.sock")
        let daemonKey = PeerPaneHostKey.ssh(target: "jinwoo@mac-sub", remoteSockPath: "/tmp/term-meshd-peer.sock", port: nil)
        XCTAssertNotEqual(daemonKey, row.paneHostSpec.hostKey)
        XCTAssertEqual(PeerHostAccent.sidebarColorKey(for: daemonKey, among: [other, row]), row.paneHostSpec.hostKey)
    }

    func test_aPaneOnAnotherSocketOfTheSameMachineTakesTheRowColor() {
        let row = savedHost("jinwoo@mac-sub", sock: "/tmp/term-mesh.sock")
        let key = PeerPaneHostKey.ssh(target: "jinwoo@mac-sub", remoteSockPath: "/tmp/other.sock", port: nil)
        XCTAssertEqual(PeerHostAccent.sidebarColorKey(for: key, among: [row]), row.paneHostSpec.hostKey)
    }

    func test_aPaneKeepsItsOwnColorWhenNoRowOrSeveralRowsClaimItsMachine() {
        let key = PeerPaneHostKey.ssh(target: "jinwoo@mac-sub", remoteSockPath: "/tmp/other.sock", port: nil)
        XCTAssertEqual(PeerHostAccent.sidebarColorKey(for: key, among: []), key)
        let onOtherPort = savedHost("jinwoo@mac-sub", sock: "/tmp/term-mesh.sock", port: 2222)
        XCTAssertEqual(PeerHostAccent.sidebarColorKey(for: key, among: [onOtherPort]), key)
        let a = savedHost("jinwoo@mac-sub", sock: "/tmp/a.sock")
        let b = savedHost("jinwoo@mac-sub", sock: "/tmp/b.sock")
        XCTAssertEqual(PeerHostAccent.sidebarColorKey(for: key, among: [a, b]), key)
        let direct = PeerPaneHostKey.direct(sockPath: "/tmp/x.sock")
        XCTAssertEqual(PeerHostAccent.sidebarColorKey(for: direct, among: [a]), direct)
    }

    // MARK: - Registry refcount (direct lease — no tunnel process)

    @MainActor
    func test_registry_refcountLifecycle() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-refcount.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        XCTAssertNil(registry.activeLease(forKey: key))

        let lease1 = try await registry.acquire(spec)
        XCTAssertTrue(registry.activeLease(forKey: key) === lease1)
        XCTAssertEqual(lease1.hostSockPath, sockPath)

        // Second acquire pools the same lease.
        let lease2 = try await registry.acquire(spec)
        XCTAssertTrue(lease1 === lease2)

        // First release keeps the lease alive (refcount 2 → 1)…
        registry.release(lease1)
        XCTAssertTrue(registry.activeLease(forKey: key) === lease1)

        // …retain bumps it back, so two releases are needed…
        registry.retain(lease1)
        registry.release(lease1)
        XCTAssertNotNil(registry.activeLease(forKey: key))

        // …and the final release removes it from the pool.
        registry.release(lease1)
        XCTAssertNil(registry.activeLease(forKey: key))
    }

    /// Disconnect retires the transport even while panes still hold refs.
    /// Their delayed teardown must not evict a replacement lease acquired by
    /// Reconnect for the same host key.
    @MainActor
    func test_registry_disconnectKeepsOldRefsButProtectsReplacementLease() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-disconnect.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        XCTAssertNil(registry.activeLease(forKey: key))
        let teardownsBefore = registry.teardownCountForTests

        let retired = try await registry.acquire(spec)
        registry.retain(retired) // sidebar + preserved pane
        XCTAssertEqual(registry.disconnectTransport(for: key), sockPath)
        XCTAssertNil(registry.activeLease(forKey: key))
        XCTAssertEqual(registry.teardownCountForTests, teardownsBefore + 1)

        let replacement = try await registry.acquire(spec)
        XCTAssertFalse(replacement === retired)
        XCTAssertTrue(registry.activeLease(forKey: key) === replacement)

        registry.release(retired)
        registry.release(retired)
        XCTAssertTrue(
            registry.activeLease(forKey: key) === replacement,
            "a retired pane lease must not remove the reconnect lease"
        )
        XCTAssertEqual(
            registry.teardownCountForTests,
            teardownsBefore + 1,
            "the retired transport must stop exactly once"
        )

        registry.release(replacement)
        XCTAssertNil(registry.activeLease(forKey: key))
        XCTAssertEqual(registry.teardownCountForTests, teardownsBefore + 2)
    }

    // MARK: - leaseVerdict (pooled lease liveness)

    func test_leaseVerdict_directLeaseIsAlwaysUsable() {
        // No process to replace; the daemon behind it is the consumer's
        // connect to judge.
        XCTAssertEqual(
            PeerPaneHostLease.leaseVerdict(state: nil, isTornDown: false, localSocketAccepts: false),
            .usable
        )
        XCTAssertEqual(
            PeerPaneHostLease.leaseVerdict(state: nil, isTornDown: false, localSocketAccepts: true),
            .usable
        )
    }

    func test_leaseVerdict_tornDownWinsOverAnyState() {
        XCTAssertEqual(
            PeerPaneHostLease.leaseVerdict(state: nil, isTornDown: true, localSocketAccepts: true),
            .dead
        )
        XCTAssertEqual(
            PeerPaneHostLease.leaseVerdict(state: .up, isTornDown: true, localSocketAccepts: true),
            .dead
        )
    }

    func test_leaseVerdict_failedOrStoppedTunnelIsDead() {
        XCTAssertEqual(
            PeerPaneHostLease.leaseVerdict(
                state: .failed(reason: "gave up"), isTornDown: false, localSocketAccepts: true
            ),
            .dead
        )
        XCTAssertEqual(
            PeerPaneHostLease.leaseVerdict(state: .stopped, isTornDown: false, localSocketAccepts: true),
            .dead
        )
    }

    func test_leaseVerdict_restartingTunnelIsWaitedFor() {
        let restarting: [PeerSSHTunnelState] = [
            .starting, .down(reason: "eof"), .reconnecting(attempt: 1), .reconnecting(attempt: 12),
        ]
        for state in restarting {
            for accepts in [false, true] {
                XCTAssertEqual(
                    PeerPaneHostLease.leaseVerdict(
                        state: state, isTornDown: false, localSocketAccepts: accepts
                    ),
                    .waitForRestart,
                    "\(state) accepts=\(accepts)"
                )
            }
        }
    }

    /// The 15-second reconnect pass asks only "is it dead?", and must not dial
    /// the host to find out: a connect-only probe of an ssh-forwarded socket
    /// reaches the host as a session that ends without a hello. That is safe
    /// only if the socket never changes the `.dead` answer, so check that for
    /// every state.
    func test_leaseIsDead_matchesTheDeadVerdictWhateverTheSocketSays() {
        let states: [PeerSSHTunnelState?] = [
            nil, .stopped, .starting, .up, .down(reason: "eof"),
            .reconnecting(attempt: 3), .failed(reason: "gave up"),
        ]
        for state in states {
            for tornDown in [false, true] {
                let dead = PeerPaneHostLease.leaseIsDead(state: state, isTornDown: tornDown)
                for accepts in [false, true] {
                    XCTAssertEqual(
                        dead,
                        PeerPaneHostLease.leaseVerdict(
                            state: state, isTornDown: tornDown, localSocketAccepts: accepts
                        ) == .dead,
                        "\(String(describing: state)) tornDown=\(tornDown) accepts=\(accepts)"
                    )
                }
            }
        }
    }

    /// The reconnect pass's tests steer leases through the liveness override;
    /// the probe-free check must answer from the same override.
    @MainActor
    func test_registry_isDeadFollowsTheLivenessOverride() async throws {
        let registry = PeerPaneHostRegistry.shared
        let spec = PeerPaneHostSpec.direct(sockPath: "/tmp/psp-unit-\(getpid())-isdead.sock")
        let lease = try await registry.acquire(spec)
        defer {
            registry.livenessOverrideForTests = nil
            registry.release(lease)
        }
        XCTAssertFalse(registry.isDead(lease), "a direct lease has no tunnel to give up")
        registry.livenessOverrideForTests = { _ in .dead }
        XCTAssertTrue(registry.isDead(lease))
        registry.livenessOverrideForTests = { _ in .waitForRestart }
        XCTAssertFalse(registry.isDead(lease))
    }

    func test_leaseVerdict_upTunnelNeedsAnAcceptingSocket() {
        XCTAssertEqual(
            PeerPaneHostLease.leaseVerdict(state: .up, isTornDown: false, localSocketAccepts: true),
            .usable
        )
        // ssh just exited and `.down` has not been emitted yet, or the socket
        // file is a ghost: the restart in flight settles both.
        XCTAssertEqual(
            PeerPaneHostLease.leaseVerdict(state: .up, isTornDown: false, localSocketAccepts: false),
            .waitForRestart
        )
    }

    /// A pooled lease whose tunnel gave up is the state a long sleep leaves
    /// behind. Handing it out again strands the caller on a socket nothing
    /// listens on; acquire must retire it and build a replacement.
    @MainActor
    func test_registry_acquireReplacesADeadPooledLease() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-deadlease.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        XCTAssertNil(registry.activeLease(forKey: key))
        let teardownsBefore = registry.teardownCountForTests

        let dead = try await registry.acquire(spec)
        registry.retain(dead) // a pane still holds it
        registry.livenessOverrideForTests = { $0 === dead ? .dead : .usable }
        defer { registry.livenessOverrideForTests = nil }

        let replacement = try await registry.acquire(spec)
        XCTAssertFalse(replacement === dead, "a dead pooled lease must not be handed out again")
        XCTAssertTrue(registry.activeLease(forKey: key) === replacement)
        XCTAssertEqual(
            registry.teardownCountForTests, teardownsBefore + 1,
            "retiring the dead lease stops its transport exactly once"
        )

        // The pane's refs on the dead lease come back later and must not
        // touch the replacement.
        registry.release(dead)
        registry.release(dead)
        XCTAssertTrue(registry.activeLease(forKey: key) === replacement)
        XCTAssertEqual(registry.teardownCountForTests, teardownsBefore + 1)

        registry.release(replacement)
        XCTAssertNil(registry.activeLease(forKey: key))
        XCTAssertEqual(registry.teardownCountForTests, teardownsBefore + 2)
    }

    /// The retirement reaches the coordinator before the teardown lands, and
    /// the replacement reaches it once it is pooled — each exactly once.
    @MainActor
    func test_registry_replacementFiresHooksAroundTheTeardown() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-hooks.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        let teardownsBefore = registry.teardownCountForTests
        let replacementsBefore = registry.replacementCountForTests
        let savedRetire = registry.hostTransportWillRetire
        let savedReplace = registry.hostTransportDidReplace
        defer {
            registry.livenessOverrideForTests = nil
            registry.hostTransportWillRetire = savedRetire
            registry.hostTransportDidReplace = savedReplace
        }

        let dead = try await registry.acquire(spec)
        registry.livenessOverrideForTests = { $0 === dead ? .dead : .usable }
        var events: [String] = []
        registry.hostTransportWillRetire = { retired in
            XCTAssertEqual(retired, key)
            XCTAssertEqual(
                registry.teardownCountForTests, teardownsBefore,
                "the flag must go out before the tunnel stops"
            )
            events.append("retire")
        }
        registry.hostTransportDidReplace = { replaced, lease in
            XCTAssertEqual(replaced, key)
            XCTAssertTrue(registry.activeLease(forKey: key) === lease, "the replacement is pooled when it fires")
            events.append("replace")
        }

        let replacement = try await registry.acquire(spec)
        XCTAssertFalse(replacement === dead)
        XCTAssertEqual(events, ["retire", "replace"])
        XCTAssertEqual(registry.replacementCountForTests, replacementsBefore + 1)

        registry.release(dead)
        registry.release(replacement)
        XCTAssertNil(registry.activeLease(forKey: key))
    }

    /// A tunnel restarting on its own is joined, not raced with a second ssh.
    @MainActor
    func test_registry_waitForRestartKeepsTheLeaseThatComesBack() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-restart-ok.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        let teardownsBefore = registry.teardownCountForTests
        defer {
            registry.livenessOverrideForTests = nil
            registry.restartWaitOverrideForTests = nil
        }

        let lease = try await registry.acquire(spec)
        registry.livenessOverrideForTests = { $0 === lease ? .waitForRestart : .usable }
        var joined = 0
        registry.restartWaitOverrideForTests = { _ in joined += 1; return true }

        let again = try await registry.acquire(spec)
        XCTAssertTrue(again === lease, "a restart that came back keeps the pooled lease")
        XCTAssertEqual(joined, 1)
        XCTAssertEqual(registry.teardownCountForTests, teardownsBefore)

        registry.release(lease)
        registry.release(lease)
        XCTAssertNil(registry.activeLease(forKey: key))
    }

    @MainActor
    func test_registry_restartCompletedBeforeTaskKeepsTheRecoveredLease() async throws {
        let registry = PeerPaneHostRegistry.shared
        let spec = PeerPaneHostSpec.direct(sockPath: "/tmp/psp-unit-\(getpid())-restart-hop.sock")
        let lease = try await registry.acquire(spec)
        let teardownsBefore = registry.teardownCountForTests
        registry.livenessOverrideForTests = { $0 === lease ? .waitForRestart : .usable }
        registry.restartDelayForTests = { recovering in
            let generation = await recovering.transportRecoveryForTests.refresh(
                after: recovering.transportGeneration
            ) { true }
            XCTAssertEqual(generation, 1)
        }
        defer {
            registry.livenessOverrideForTests = nil
            registry.restartDelayForTests = nil
        }

        let joined = try await registry.acquire(spec)
        XCTAssertTrue(joined === lease, "a recovery completed during the Task hop must keep its lease")
        XCTAssertEqual(registry.teardownCountForTests, teardownsBefore)
        XCTAssertEqual(lease.transportGeneration, 1)
        registry.release(lease)
        registry.release(joined)
        XCTAssertNil(registry.activeLease(forKey: spec.hostKey))
    }

    @MainActor
    func test_registry_restartObservationCanFinishBeforeTheAcquireDeadline() async throws {
        let registry = PeerPaneHostRegistry.shared
        let spec = PeerPaneHostSpec.direct(sockPath: "/tmp/psp-unit-\(getpid())-restart-budget.sock")
        let lease = try await registry.acquire(spec)
        registry.livenessOverrideForTests = { $0 === lease ? .waitForRestart : .usable }
        registry.restartWaitOverrideForTests = { _ in
            try? await Task.sleep(for: .seconds(18.1))
            return true
        }
        defer {
            registry.livenessOverrideForTests = nil
            registry.restartWaitOverrideForTests = nil
            registry.release(lease)
        }
        let joined = try await registry.acquire(spec)
        XCTAssertTrue(joined === lease)
        registry.release(joined)
    }

    @MainActor
    func test_registry_reentrantRetainsKeepAllReplacementConsumersAlive() async throws {
        let registry = PeerPaneHostRegistry.shared
        let coordinator = PeerClientCoordinator.shared
        let spec = PeerPaneHostSpec.direct(sockPath: "/tmp/psp-unit-\(getpid())-retarget-refs.sock")
        let consumers = 3
        let dead = try await registry.acquire(spec)
        for _ in 1..<consumers { registry.retain(dead) }
        var holders = Array(repeating: dead, count: consumers)
        let savedRetire = registry.hostTransportWillRetire
        let savedReplace = registry.hostTransportDidReplace
        let savedAbandon = registry.hostTransportReplacementAbandoned
        let teardownsBefore = registry.teardownCountForTests
        var startEntered = false
        var openStart = false
        var replacements = 0
        registry.livenessOverrideForTests = { $0 === dead ? .dead : .usable }
        registry.startDelayForTests = { _ in
            startEntered = true
            let deadline = Date().addingTimeInterval(2)
            while !openStart, !Task.isCancelled, Date() < deadline { await Task.yield() }
            XCTAssertTrue(openStart)
            XCTAssertFalse(Task.isCancelled, "a replacement survives cancellation of its last waiter")
        }
        coordinator.replacementConsumersForTests[spec.hostKey] = (0..<consumers).map { index in
            { replacement in
                if index == 0 {
                    replacements += 1
                    if replacements == 1 {
                        XCTAssertEqual(registry.pendingWaiterCountForTests(for: spec.hostKey), 0)
                        registry.disconnectTransport(for: spec.hostKey, replacementFollows: true)
                    }
                }
                registry.retain(replacement)
                registry.release(holders[index])
                holders[index] = replacement
            }
        }
        coordinator.installHostTransportReplacementHooks()
        defer {
            registry.livenessOverrideForTests = nil
            registry.startDelayForTests = nil
            registry.hostTransportWillRetire = savedRetire
            registry.hostTransportDidReplace = savedReplace
            registry.hostTransportReplacementAbandoned = savedAbandon
            coordinator.replacementConsumersForTests[spec.hostKey] = nil
            for held in holders { registry.release(held) }
        }

        let caller = Task { @MainActor in try await registry.acquire(spec) }
        let enteredBy = Date().addingTimeInterval(2)
        while !startEntered, Date() < enteredBy { await Task.yield() }
        XCTAssertTrue(startEntered)
        caller.cancel()
        do {
            _ = try await caller.value
            XCTFail("the triggering waiter must be cancelled")
        } catch is CancellationError {}
        openStart = true
        let replacedBy = Date().addingTimeInterval(2)
        while replacements == 0, Date() < replacedBy { await Task.yield() }
        XCTAssertEqual(replacements, 1)
        let interrupted = holders[0]
        XCTAssertTrue(holders.allSatisfy { $0 === interrupted })
        XCTAssertFalse(interrupted.canReconnectTransport)
        XCTAssertNil(registry.activeLease(forKey: spec.hostKey))
        let token = try XCTUnwrap(registry.pendingReplacementToken(for: spec.hostKey))
        let replacement = try await registry.acquire(spec, waiter: UUID(), token: token)
        XCTAssertEqual(replacements, 2, "reservations must carry every consumer into a reentrant reconnect")
        XCTAssertTrue(holders.allSatisfy { $0 === replacement })
        registry.release(replacement)
        XCTAssertTrue(registry.activeLease(forKey: spec.hostKey) === replacement)
        XCTAssertEqual(registry.teardownCountForTests, teardownsBefore + 2)
        while !holders.isEmpty {
            registry.release(holders.removeLast())
            if !holders.isEmpty {
                XCTAssertTrue(registry.activeLease(forKey: spec.hostKey) === replacement)
            }
        }
        XCTAssertNil(registry.activeLease(forKey: spec.hostKey))
        XCTAssertEqual(registry.teardownCountForTests, teardownsBefore + 3)
    }

    /// The wake sweep waits on a restarting tunnel with nobody asking. If the
    /// user disconnects the host during that wait, the sweep must give up
    /// rather than build a lease that announces itself as the replacement —
    /// that would reattach the panes the user just disconnected.
    @MainActor
    func test_registry_restartWaiterDoesNotUndoADisconnectDuringTheWait() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-restart-disconnect.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        let savedReplace = registry.hostTransportDidReplace
        defer {
            registry.livenessOverrideForTests = nil
            registry.restartWaitOverrideForTests = nil
            registry.hostTransportDidReplace = savedReplace
        }
        var announced = 0
        registry.hostTransportDidReplace = { _, _ in announced += 1 }

        let restarting = try await registry.acquire(spec)
        registry.livenessOverrideForTests = { $0 === restarting ? .waitForRestart : .usable }
        registry.restartWaitOverrideForTests = { _ in
            XCTAssertEqual(registry.disconnectTransport(for: key), sockPath)
            return false
        }

        do {
            let lease = try await registry.acquire(spec)
            registry.release(lease)
            XCTFail("an acquire waiting through a Disconnect Host must not build a new lease")
        } catch PeerPaneHostAcquireError.hostDisconnected(let disconnected) {
            XCTAssertEqual(disconnected, key)
        }
        XCTAssertEqual(announced, 0, "no replacement may be announced against the disconnect")
        XCTAssertNil(registry.activeLease(forKey: key))
        registry.release(restarting)
    }

    /// Reconnect Host retires the lease and then starts the replacement. An
    /// acquire that was joining the old lease's restart — a pane's banner
    /// Reconnect, a team spawn — must end up on that replacement, and must not
    /// start one itself: its spec may predate the change that retired the
    /// lease (a repaired identity, an invalidated socket).
    @MainActor
    func test_registry_restartWaiterJoinsTheReconnectHostReplacementWithoutStartingOne() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-restart-reconnect.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        let savedReplace = registry.hostTransportDidReplace
        defer {
            registry.livenessOverrideForTests = nil
            registry.restartWaitOverrideForTests = nil
            registry.startDelayForTests = nil
            registry.hostTransportDidReplace = savedReplace
        }
        var announced = 0
        registry.hostTransportDidReplace = { _, _ in announced += 1 }

        let restarting = try await registry.acquire(spec)
        var starts = 0
        registry.startDelayForTests = { _ in starts += 1 }
        var retired = false
        registry.livenessOverrideForTests = { $0 === restarting ? .waitForRestart : .usable }
        registry.restartWaitOverrideForTests = { _ in
            XCTAssertEqual(
                registry.disconnectTransport(for: key, replacementFollows: true),
                sockPath
            )
            retired = true
            return false
        }

        let waiter = Task { @MainActor in try await registry.acquire(spec) }
        while !retired { await Task.yield() }
        // Long enough for a waiter that wrongly starts its own lease to have
        // done so; the follower below must be the first and only start.
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(starts, 0, "the waiter must not start the replacement")
        XCTAssertNil(registry.activeLease(forKey: key))

        let follower = try await registry.acquire(spec, waiter: UUID(), token: registry.pendingReplacementToken(for: key))
        let joined = try await waiter.value
        XCTAssertTrue(joined === follower, "the waiter must end up on the follower's lease")
        XCTAssertEqual(starts, 1, "only the follower may start a lease")
        XCTAssertEqual(announced, 1)

        registry.release(joined)
        registry.release(follower)
        registry.release(restarting)
        XCTAssertNil(registry.activeLease(forKey: key))
    }

    /// Disconnect Host while the Reconnect Host replacement is still coming
    /// up. Nothing is pooled yet, so the disconnect used to go unrecorded and
    /// the start, kept alive by a joined waiter, pooled itself and reattached
    /// the panes. Every caller of that start must now fail and nothing pool.
    @MainActor
    func test_registry_disconnectDuringAReplacementStartPoolsNothing() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-disconnect-midstart.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        let savedReplace = registry.hostTransportDidReplace
        let teardownsBefore = registry.teardownCountForTests
        defer {
            registry.livenessOverrideForTests = nil
            registry.restartWaitOverrideForTests = nil
            registry.startDelayForTests = nil
            registry.hostTransportDidReplace = savedReplace
        }
        var announced = 0
        registry.hostTransportDidReplace = { _, _ in announced += 1 }

        let restarting = try await registry.acquire(spec)
        var retired = false
        registry.livenessOverrideForTests = { $0 === restarting ? .waitForRestart : .usable }
        registry.restartWaitOverrideForTests = { _ in
            registry.disconnectTransport(for: key, replacementFollows: true)
            retired = true
            return false
        }
        var startHeld = false
        var releaseStart = false
        registry.startDelayForTests = { _ in
            startHeld = true
            while !releaseStart { await Task.yield() }
        }

        let waiter = Task { @MainActor in try await registry.acquire(spec) }
        while !retired { await Task.yield() }
        let follower = Task { @MainActor in
            try await registry.acquire(spec, waiter: UUID(), token: registry.pendingReplacementToken(for: key))
        }
        while !startHeld { await Task.yield() }

        XCTAssertNil(
            registry.disconnectTransport(for: key),
            "nothing is pooled mid-start, but the disconnect must still count"
        )
        releaseStart = true

        for task in [waiter, follower] {
            do {
                let lease = try await task.value
                registry.release(lease)
                XCTFail("a start overtaken by Disconnect Host must not be handed out")
            } catch PeerPaneHostAcquireError.hostDisconnected(let disconnected) {
                XCTAssertEqual(disconnected, key)
            }
        }
        XCTAssertNil(registry.activeLease(forKey: key))
        XCTAssertEqual(announced, 0, "no replacement may be announced against the disconnect")
        XCTAssertEqual(
            registry.teardownCountForTests, teardownsBefore + 1,
            "the retired lease is stopped; the cancelled start never made one"
        )
        registry.release(restarting)
    }

    /// A Connect made after Disconnect Host must not join the start the
    /// disconnect overtook: that start is doomed, and joining it failed the
    /// user's fresh Connect with "disconnected" for as long as the old ssh
    /// took to come up. The callers already awaiting it still fail.
    @MainActor
    func test_registry_acquireAfterADisconnectDoesNotJoinTheOvertakenStart() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-disconnect-fresh.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        let teardownsBefore = registry.teardownCountForTests
        defer { registry.startDelayForTests = nil }
        var startsSeen = 0
        var releaseFirstStart = false
        registry.startDelayForTests = { _ in
            startsSeen += 1
            if startsSeen == 1 {
                while !releaseFirstStart { await Task.yield() }
            }
        }

        let first = Task { @MainActor in try await registry.acquire(spec) }
        while startsSeen == 0 { await Task.yield() }
        let joined = Task { @MainActor in try await registry.acquire(spec) }
        while registry.pendingWaiterCountForTests(for: key) < 2 { await Task.yield() }

        XCTAssertNil(registry.disconnectTransport(for: key))
        let freshTask = Task { @MainActor in try await registry.acquire(spec) }
        // A Connect that wrongly joins the overtaken start would wait on it
        // forever here, so look for its own start with a deadline instead.
        let deadline = Date().addingTimeInterval(2)
        while startsSeen < 2, Date() < deadline { await Task.yield() }
        XCTAssertEqual(startsSeen, 2, "the Connect after the disconnect must start its own lease")
        releaseFirstStart = startsSeen < 2
        let fresh: PeerPaneHostLease
        do {
            fresh = try await freshTask.value
        } catch {
            releaseFirstStart = true
            for task in [first, joined] { _ = try? await task.value }
            return XCTFail("the Connect after the disconnect failed: \(error)")
        }
        XCTAssertTrue(registry.activeLease(forKey: key) === fresh)

        releaseFirstStart = true
        for task in [first, joined] {
            do {
                let lease = try await task.value
                registry.release(lease)
                XCTFail("callers of the overtaken start must still fail")
            } catch PeerPaneHostAcquireError.hostDisconnected {}
        }
        XCTAssertTrue(
            registry.activeLease(forKey: key) === fresh,
            "the overtaken start landing late must not evict the fresh lease"
        )
        XCTAssertEqual(
            registry.teardownCountForTests, teardownsBefore,
            "the cancelled overtaken start never made a lease, and the fresh one is not stopped"
        )
        registry.release(fresh)
        XCTAssertNil(registry.activeLease(forKey: key))
    }

    /// Nothing retired the lease a restart waiter was waiting on — its last
    /// holder released it. Its spec is therefore not stale, so the waiter
    /// starts a lease as an ordinary acquire would, instead of failing.
    @MainActor
    func test_registry_restartWaiterStartsFreshWhenTheLeaseWasOnlyReleased() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-restart-released.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        defer {
            registry.livenessOverrideForTests = nil
            registry.restartWaitOverrideForTests = nil
        }

        let released = try await registry.acquire(spec)
        registry.livenessOverrideForTests = { $0 === released ? .waitForRestart : .usable }
        registry.restartWaitOverrideForTests = { lease in
            registry.release(lease)
            return false
        }
        let fresh = try await registry.acquire(spec)
        XCTAssertFalse(fresh === released)
        XCTAssertTrue(registry.activeLease(forKey: key) === fresh)
        registry.release(fresh)
        XCTAssertNil(registry.activeLease(forKey: key))
    }

    /// A pending replacement belongs to one Reconnect Host attempt. A start
    /// from before it failing — here cancelled — must not withdraw it, and
    /// only the announcing attempt's token may.
    @MainActor
    func test_registry_pendingReplacementIsWithdrawnOnlyByItsOwnAttempt() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-pending-token.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        defer { registry.startDelayForTests = nil }
        var held = false
        registry.startDelayForTests = { _ in
            held = true
            let until = Date().addingTimeInterval(2)
            while !Task.isCancelled, Date() < until { await Task.yield() }
        }

        let older = Task { @MainActor in try await registry.acquire(spec) }
        while !held { await Task.yield() }
        registry.disconnectTransport(for: key, replacementFollows: true)
        let token = try XCTUnwrap(registry.pendingReplacementToken(for: key))

        XCTAssertTrue(registry.cancelPendingAcquire(for: key))
        let olderLease = try? await older.value
        if let olderLease { registry.release(olderLease) }
        XCTAssertEqual(
            registry.pendingReplacementToken(for: key), token,
            "a start made before the Reconnect Host must not withdraw its announcement"
        )

        registry.abandonPendingReplacement(for: key, token: UUID())
        XCTAssertEqual(registry.pendingReplacementToken(for: key), token)
        registry.abandonPendingReplacement(for: key, token: token)
        XCTAssertNil(registry.pendingReplacementToken(for: key))
    }

    @MainActor
    func test_registry_backgroundWaiterEndsWhenReconnectReplacesTheHost() async throws {
        let registry = PeerPaneHostRegistry.shared
        let spec = PeerPaneHostSpec.direct(sockPath: "/tmp/psp-unit-\(getpid())-background-reconnect.sock")
        let key = spec.hostKey
        let lease = try await registry.acquire(spec)
        var restartEntered = false
        var finishRestart = false
        var starts = 0
        registry.livenessOverrideForTests = { $0 === lease ? .waitForRestart : .usable }
        registry.restartWaitOverrideForTests = { _ in
            restartEntered = true
            let deadline = Date().addingTimeInterval(2)
            while !finishRestart, Date() < deadline { await Task.yield() }
            XCTAssertTrue(finishRestart)
            return false
        }
        registry.startDelayForTests = { _ in starts += 1 }
        defer {
            registry.livenessOverrideForTests = nil
            registry.restartWaitOverrideForTests = nil
            registry.startDelayForTests = nil
        }
        let background = Task { @MainActor in
            try await registry.acquire(spec, waiter: UUID(), background: true)
        }
        let enteredBy = Date().addingTimeInterval(2)
        while !restartEntered, Date() < enteredBy { await Task.yield() }
        XCTAssertTrue(restartEntered)
        registry.disconnectTransport(for: key, replacementFollows: true)
        do {
            _ = try await background.value
            XCTFail("background waiters must not join a user reconnect")
        } catch PeerPaneHostAcquireError.replacementUnavailable {}
        XCTAssertEqual(starts, 0)
        let token = try XCTUnwrap(registry.pendingReplacementToken(for: key))
        let replacement = try await registry.acquire(spec, waiter: UUID(), token: token)
        XCTAssertEqual(starts, 1)
        finishRestart = true
        registry.release(lease)
        registry.release(replacement)
        XCTAssertNil(registry.activeLease(forKey: key))
    }

    @MainActor
    func test_registry_rejectsAStaleReconnectTokenWithoutStarting() async throws {
        let registry = PeerPaneHostRegistry.shared
        let spec = PeerPaneHostSpec.direct(sockPath: "/tmp/psp-unit-\(getpid())-stale-token.sock")
        registry.disconnectTransport(for: spec.hostKey, replacementFollows: true)
        let stale = try XCTUnwrap(registry.pendingReplacementToken(for: spec.hostKey))
        registry.disconnectTransport(for: spec.hostKey, replacementFollows: true)
        let current = try XCTUnwrap(registry.pendingReplacementToken(for: spec.hostKey))
        var starts = 0
        registry.startDelayForTests = { _ in starts += 1 }
        defer { registry.startDelayForTests = nil }
        do {
            _ = try await registry.acquire(spec, waiter: UUID(), token: stale)
            XCTFail("a stale reconnect must not acquire a lease")
        } catch PeerHostMachine<PeerPaneHostSpec, UUID>.Failure.reconnectSuperseded {}
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(registry.pendingReplacementToken(for: spec.hostKey), current)
        let lease = try await registry.acquire(spec, waiter: UUID(), token: current)
        XCTAssertEqual(starts, 1)
        registry.release(lease)
    }

    @MainActor
    func test_registry_deadlineDoesNotCancelTheReplacementStart() async throws {
        let registry = PeerPaneHostRegistry.shared
        let spec = PeerPaneHostSpec.direct(sockPath: "/tmp/psp-unit-\(getpid())-deadline-start.sock")
        let lease = try await registry.acquire(spec)
        var started = false
        var open = false
        let savedReplace = registry.hostTransportDidReplace
        registry.replacementJoinDeadlineForTests = 0.03
        registry.livenessOverrideForTests = { $0 === lease ? .dead : .usable }
        registry.startDelayForTests = { _ in
            started = true
            let deadline = Date().addingTimeInterval(2)
            while !open, Date() < deadline { await Task.yield() }
            XCTAssertTrue(open)
            XCTAssertFalse(Task.isCancelled)
        }
        var adopted: PeerPaneHostLease?
        registry.hostTransportDidReplace = { _, replacement in
            registry.retain(replacement)
            adopted = replacement
        }
        defer {
            registry.startDelayForTests = nil
            registry.livenessOverrideForTests = nil
            registry.replacementJoinDeadlineForTests = nil
            registry.hostTransportDidReplace = savedReplace
        }
        do {
            _ = try await registry.acquire(spec)
            XCTFail("the waiter must have a deadline")
        } catch PeerPaneHostAcquireError.replacementUnavailable {}
        XCTAssertTrue(started)
        open = true
        let deadline = Date().addingTimeInterval(2)
        while adopted == nil, Date() < deadline { await Task.yield() }
        XCTAssertNotNil(adopted)
        registry.release(lease)
        if let adopted { registry.release(adopted) }
        XCTAssertNil(registry.activeLease(forKey: spec.hostKey))
    }

    @MainActor
    func test_registry_abandonsParkAfterTheReconnectDeadline() async throws {
        let registry = PeerPaneHostRegistry.shared
        let spec = PeerPaneHostSpec.direct(sockPath: "/tmp/psp-unit-\(getpid())-abandon-deadline.sock")
        let lease = try await registry.acquire(spec)
        let saved = registry.hostTransportReplacementAbandoned
        var abandoned = 0
        registry.hostTransportReplacementAbandoned = { key in
            if key == spec.hostKey { abandoned += 1 }
        }
        registry.replacementJoinDeadlineForTests = 0.03
        defer {
            registry.hostTransportReplacementAbandoned = saved
            registry.replacementJoinDeadlineForTests = nil
        }
        registry.disconnectTransport(for: spec.hostKey, replacementFollows: true)
        let deadline = Date().addingTimeInterval(2)
        while abandoned == 0, Date() < deadline { await Task.yield() }
        XCTAssertEqual(abandoned, 1)
        XCTAssertNil(registry.pendingReplacementToken(for: spec.hostKey))
        registry.release(lease)
    }

    /// The start a Disconnect Host overtakes is cancelled at once, not left
    /// to finish: its ssh would otherwise overlap the next Connect's tunnel
    /// and race it for the dashboard port.
    @MainActor
    func test_registry_disconnectCancelsTheStartItOvertakes() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-disconnect-cancel.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        defer { registry.startDelayForTests = nil }
        var held = false
        var sawCancel = false
        registry.startDelayForTests = { _ in
            held = true
            // Bounded so a start that is never cancelled fails this test
            // instead of holding it open forever.
            let until = Date().addingTimeInterval(2)
            while !Task.isCancelled, Date() < until { await Task.yield() }
            sawCancel = Task.isCancelled
        }

        let first = Task { @MainActor in try await registry.acquire(spec) }
        let joined = Task { @MainActor in
            while !held { await Task.yield() }
            return try await registry.acquire(spec)
        }
        while registry.pendingWaiterCountForTests(for: key) < 2 { await Task.yield() }

        registry.disconnectTransport(for: key)
        for task in [first, joined] {
            do {
                let lease = try await task.value
                registry.release(lease)
                XCTFail("an overtaken start must not be handed out")
            } catch PeerPaneHostAcquireError.hostDisconnected {}
        }
        XCTAssertTrue(sawCancel, "the overtaken start must be cancelled, not left to finish")
        XCTAssertNil(registry.activeLease(forKey: key))
    }

    /// Reconnect Host that starts nothing (it declined, or the replacement
    /// came up under another key) must not leave a waiter to build one.
    @MainActor
    func test_registry_restartWaiterGivesUpWhenNoReplacementStarts() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-restart-nofollower.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        let savedReplace = registry.hostTransportDidReplace
        defer {
            registry.livenessOverrideForTests = nil
            registry.restartWaitOverrideForTests = nil
            registry.startDelayForTests = nil
            registry.replacementJoinDeadlineForTests = nil
            registry.hostTransportDidReplace = savedReplace
        }
        registry.hostTransportDidReplace = { _, _ in }
        registry.replacementJoinDeadlineForTests = 0.3

        let first = try await registry.acquire(spec)
        var starts = 0
        registry.startDelayForTests = { _ in starts += 1 }
        registry.livenessOverrideForTests = { $0 === first ? .waitForRestart : .usable }
        registry.restartWaitOverrideForTests = { _ in
            registry.disconnectTransport(for: key, replacementFollows: true)
            return false
        }
        do {
            let lease = try await registry.acquire(spec)
            registry.release(lease)
            XCTFail("a waiter with no replacement to join must give up")
        } catch PeerPaneHostAcquireError.replacementUnavailable(let unavailable) {
            XCTAssertEqual(unavailable, key)
        }

        registry.restartWaitOverrideForTests = { _ in
            registry.disconnectTransport(for: key, replacementFollows: true)
            registry.abandonPendingReplacement(for: key)
            return false
        }
        let second = try await registry.acquire(spec)
        registry.livenessOverrideForTests = { $0 === second ? .waitForRestart : .usable }
        let abandonedAt = Date()
        do {
            let lease = try await registry.acquire(spec)
            registry.release(lease)
            XCTFail("an abandoned replacement must not be built by the waiter")
        } catch PeerPaneHostAcquireError.replacementUnavailable {
            XCTAssertLessThan(
                Date().timeIntervalSince(abandonedAt), 0.25,
                "an abandoned replacement ends the wait at once, not at the deadline"
            )
        }
        XCTAssertEqual(starts, 1, "only the test's own acquire of `second` may start a lease")
        XCTAssertNil(registry.activeLease(forKey: key))
        registry.release(first)
        registry.release(second)
    }

    /// A restart that does not come back is a dead lease.
    @MainActor
    func test_registry_waitForRestartReplacesTheLeaseThatDoesNot() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-restart-fail.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        let teardownsBefore = registry.teardownCountForTests
        defer {
            registry.livenessOverrideForTests = nil
            registry.restartWaitOverrideForTests = nil
        }

        let stuck = try await registry.acquire(spec)
        registry.livenessOverrideForTests = { $0 === stuck ? .waitForRestart : .usable }
        registry.restartWaitOverrideForTests = { _ in false }

        let replacement = try await registry.acquire(spec)
        XCTAssertFalse(replacement === stuck)
        XCTAssertTrue(registry.activeLease(forKey: key) === replacement)
        XCTAssertEqual(registry.teardownCountForTests, teardownsBefore + 1)

        registry.release(stuck)
        registry.release(replacement)
        XCTAssertNil(registry.activeLease(forKey: key))
    }

    /// A caller cancelled while joining a restart takes no ref and leaves
    /// the pool alone.
    @MainActor
    func test_registry_cancelledWaitForRestartTakesNoRef() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-restart-cancel.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        let teardownsBefore = registry.teardownCountForTests
        defer {
            registry.livenessOverrideForTests = nil
            registry.restartWaitOverrideForTests = nil
        }

        let lease = try await registry.acquire(spec)
        registry.livenessOverrideForTests = { $0 === lease ? .waitForRestart : .usable }
        let task = Task { @MainActor in try await registry.acquire(spec) }
        registry.restartWaitOverrideForTests = { _ in
            task.cancel()
            return true
        }
        do {
            _ = try await task.value
            XCTFail("a cancelled acquire must throw")
        } catch is CancellationError {}
        XCTAssertTrue(registry.activeLease(forKey: key) === lease)
        XCTAssertEqual(registry.teardownCountForTests, teardownsBefore)

        // Exactly the one ref from the first acquire remains.
        registry.release(lease)
        XCTAssertNil(registry.activeLease(forKey: key))
    }

    /// `retain` joins a lease the caller already holds; it never judges it.
    @MainActor
    func test_registry_retainDoesNotJudgeTheLease() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-retain.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        let teardownsBefore = registry.teardownCountForTests
        defer { registry.livenessOverrideForTests = nil }

        let lease = try await registry.acquire(spec)
        registry.livenessOverrideForTests = { _ in .dead }
        registry.retain(lease)
        XCTAssertTrue(registry.activeLease(forKey: key) === lease)
        XCTAssertEqual(registry.teardownCountForTests, teardownsBefore)

        registry.release(lease)
        registry.release(lease)
        XCTAssertNil(registry.activeLease(forKey: key))
    }

    /// Two callers finding the same dead lease produce one replacement.
    @MainActor
    func test_registry_concurrentAcquiresReplaceADeadLeaseOnce() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-concurrent.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        let teardownsBefore = registry.teardownCountForTests
        let replacementsBefore = registry.replacementCountForTests
        defer { registry.livenessOverrideForTests = nil }

        let dead = try await registry.acquire(spec)
        registry.livenessOverrideForTests = { $0 === dead ? .dead : .usable }

        async let first = registry.acquire(spec)
        async let second = registry.acquire(spec)
        let (a, b) = try await (first, second)
        XCTAssertTrue(a === b, "the second caller joins the first replacement")
        XCTAssertFalse(a === dead)
        XCTAssertEqual(registry.teardownCountForTests, teardownsBefore + 1)
        XCTAssertEqual(registry.replacementCountForTests, replacementsBefore + 1)

        registry.release(dead)
        registry.release(a)
        registry.release(b)
        XCTAssertNil(registry.activeLease(forKey: key))
    }

    /// The wake sweep replaces a dead pooled lease and leaves a usable one
    /// alone. With no consumer to adopt it, the replacement is released
    /// again at once — that is the sweep taking one temporary ref, not a
    /// leak.
    @MainActor
    func test_wakeRecovery_replacesDeadLeasesAndLeavesUsableOnes() async throws {
        let registry = PeerPaneHostRegistry.shared
        let deadPath = "/tmp/psp-unit-\(getpid())-wake-dead.sock"
        let livePath = "/tmp/psp-unit-\(getpid())-wake-live.sock"
        let deadSpec = PeerPaneHostSpec.direct(sockPath: deadPath)
        let liveSpec = PeerPaneHostSpec.direct(sockPath: livePath)
        let teardownsBefore = registry.teardownCountForTests
        let replacementsBefore = registry.replacementCountForTests
        defer { registry.livenessOverrideForTests = nil }

        let dead = try await registry.acquire(deadSpec)
        let live = try await registry.acquire(liveSpec)
        registry.livenessOverrideForTests = { $0 === dead ? .dead : .usable }

        let replaced = await PeerClientCoordinator.shared.recoverPeerTransportsAfterWake()
        XCTAssertEqual(replaced, 1)
        XCTAssertTrue(registry.activeLease(forKey: liveSpec.hostKey) === live, "a usable lease is left alone")
        XCTAssertEqual(registry.replacementCountForTests, replacementsBefore + 1)
        // dead retired, replacement pooled then released by the sweep.
        XCTAssertEqual(registry.teardownCountForTests, teardownsBefore + 2)
        XCTAssertNil(registry.activeLease(forKey: deadSpec.hostKey))

        registry.release(dead)
        registry.release(live)
        XCTAssertNil(registry.activeLease(forKey: liveSpec.hostKey))
        XCTAssertEqual(registry.teardownCountForTests, teardownsBefore + 3)
    }

    /// A consumer that adopts the replacement through the hook keeps it
    /// alive past the sweep's own release.
    @MainActor
    func test_wakeRecovery_replacementSurvivesWhenAHookAdoptsIt() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-wake-adopt.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        let savedReplace = registry.hostTransportDidReplace
        defer {
            registry.livenessOverrideForTests = nil
            registry.hostTransportDidReplace = savedReplace
        }

        let dead = try await registry.acquire(spec)
        registry.livenessOverrideForTests = { $0 === dead ? .dead : .usable }
        var adopted: PeerPaneHostLease?
        registry.hostTransportDidReplace = { _, lease in
            registry.retain(lease)   // what the sidebar does in adoptReplacementTransport
            adopted = lease
        }

        _ = await PeerClientCoordinator.shared.recoverPeerTransportsAfterWake()
        XCTAssertNotNil(adopted)
        XCTAssertTrue(registry.activeLease(forKey: key) === adopted)

        registry.release(dead)
        if let adopted { registry.release(adopted) }
        XCTAssertNil(registry.activeLease(forKey: key))
    }

    func test_networkPathRecovery_ignoresLaunchReportAndUnchangedPath() {
        let wifi = PeerNetworkPathSnapshot(isSatisfied: true, interfaces: ["en0"], gateways: ["192.168.0.1"])
        XCTAssertFalse(PeerClientCoordinator.shouldRecoverTransports(afterNetworkPath: nil, changedTo: wifi))
        XCTAssertFalse(PeerClientCoordinator.shouldRecoverTransports(afterNetworkPath: wifi, changedTo: wifi))
        let offline = PeerNetworkPathSnapshot(isSatisfied: false, interfaces: [], gateways: [])
        XCTAssertFalse(
            PeerClientCoordinator.shouldRecoverTransports(afterNetworkPath: wifi, changedTo: offline),
            "nothing can be replaced while there is no route"
        )
    }

    func test_networkPathRecovery_firesWhenPathReturnsOrRouteChanges() {
        let offline = PeerNetworkPathSnapshot(isSatisfied: false, interfaces: [], gateways: [])
        let wifi = PeerNetworkPathSnapshot(isSatisfied: true, interfaces: ["en0"], gateways: ["192.168.0.1"])
        let wifiWithVPN = PeerNetworkPathSnapshot(isSatisfied: true, interfaces: ["en0", "utun4"], gateways: ["192.168.0.1"])
        let otherWifi = PeerNetworkPathSnapshot(isSatisfied: true, interfaces: ["en0"], gateways: ["10.0.0.1"])
        XCTAssertTrue(PeerClientCoordinator.shouldRecoverTransports(afterNetworkPath: offline, changedTo: wifi))
        XCTAssertTrue(PeerClientCoordinator.shouldRecoverTransports(afterNetworkPath: wifi, changedTo: wifiWithVPN))
        XCTAssertTrue(PeerClientCoordinator.shouldRecoverTransports(afterNetworkPath: wifiWithVPN, changedTo: wifi))
        XCTAssertTrue(PeerClientCoordinator.shouldRecoverTransports(afterNetworkPath: wifi, changedTo: otherWifi))
    }

    func test_automaticReconnectPass_pausesWhileAsleepOrOffline() {
        let online = PeerNetworkPathSnapshot(isSatisfied: true, interfaces: ["en0"], gateways: [])
        let offline = PeerNetworkPathSnapshot(isSatisfied: false, interfaces: [], gateways: [])
        XCTAssertTrue(PeerClientCoordinator.shouldRunAutomaticReconnectPass(isSystemAsleep: false, networkPath: online))
        XCTAssertTrue(
            PeerClientCoordinator.shouldRunAutomaticReconnectPass(isSystemAsleep: false, networkPath: nil),
            "before the first path report the network is assumed present"
        )
        XCTAssertFalse(PeerClientCoordinator.shouldRunAutomaticReconnectPass(isSystemAsleep: false, networkPath: offline))
        XCTAssertFalse(PeerClientCoordinator.shouldRunAutomaticReconnectPass(isSystemAsleep: true, networkPath: online))
    }

    /// Retry is pressed only for a host that was connected and lost, never
    /// for one the user left or one whose tunnel came back by itself.
    func test_automaticReconnect_tracksOnlyAFailedRowOnADeadSidebarLease() {
        func disposition(
            _ state: HostConnectionState, lease: Bool, dead: Bool, tracked: Bool
        ) -> RemoteHostStore.AutomaticReconnectDisposition {
            RemoteHostStore.automaticReconnectDisposition(
                state: state, holdsSidebarLease: lease, sidebarLeaseIsDead: dead, isTracked: tracked
            )
        }
        let failed = HostConnectionState.failed("unreachable")
        XCTAssertEqual(disposition(failed, lease: true, dead: true, tracked: false), .track)
        XCTAssertEqual(disposition(failed, lease: true, dead: false, tracked: false), .drop,
                       "a tunnel still restarting, or back on its own, needs no Retry")
        XCTAssertEqual(disposition(failed, lease: false, dead: false, tracked: false), .drop,
                       "never connected this run, or the user let go of it")
        XCTAssertEqual(disposition(failed, lease: false, dead: false, tracked: true), .keep,
                       "a failed Retry gave the old lease up and must not end tracking")
        XCTAssertEqual(disposition(.connecting, lease: false, dead: false, tracked: true), .keep)
        XCTAssertEqual(disposition(.connecting, lease: false, dead: false, tracked: false), .drop)
        XCTAssertEqual(disposition(.connected, lease: true, dead: false, tracked: true), .drop)
        XCTAssertEqual(disposition(.saved, lease: false, dead: false, tracked: true), .drop,
                       "Disconnect while failed ends the automatic retries")
    }

    /// A row whose roster read failed while its tunnel stayed up is re-read
    /// on that tunnel; anything else stays with Retry or the user.
    func test_staleRosterReread_onlyForAnUnreachableRowOnALiveMatchingLease() {
        func reread(
            _ state: HostConnectionState, lease: Bool = true, dead: Bool = false, matches: Bool = true
        ) -> Bool {
            RemoteHostStore.shouldRereadStaleRoster(
                state: state, holdsSidebarLease: lease, sidebarLeaseIsDead: dead, leaseServesActivePath: matches
            )
        }
        let stale = HostConnectionState.failed(RemoteHostStore.unreachableReason)
        XCTAssertTrue(reread(stale))
        XCTAssertFalse(reread(stale, dead: true), "a dead tunnel belongs to Retry")
        XCTAssertFalse(reread(stale, lease: false), "no lease means the user let go or never connected")
        XCTAssertFalse(reread(stale, matches: false), "a lease for another path cannot serve this row")
        XCTAssertFalse(reread(.failed("Timed out after 45s: Connecting")), "a failed connect is not a lost roster")
        XCTAssertFalse(reread(.connected))
        XCTAssertFalse(reread(.connecting))
        XCTAssertFalse(reread(.saved))
    }

    /// A re-read that is still running at the next pass must not cost the row
    /// its backoff, or a host that fails slowly is re-read every 30 s forever.
    func test_staleRosterReread_keepsItsBackoffWhileTheReadIsStillRunning() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let first = RemoteHostStore.staleRosterRereadStep(
            nil, isCandidate: true, fetchInFlight: false, now: start
        )
        XCTAssertTrue(first.rereads)
        XCTAssertEqual(first.progress?.attempts, 1)

        let running = RemoteHostStore.staleRosterRereadStep(
            first.progress, isCandidate: false, fetchInFlight: true, now: start.addingTimeInterval(15)
        )
        XCTAssertFalse(running.rereads)
        XCTAssertEqual(running.progress, first.progress, "the read started by this backoff is still running")

        let failedAgain = RemoteHostStore.staleRosterRereadStep(
            running.progress, isCandidate: true, fetchInFlight: false, now: start.addingTimeInterval(31)
        )
        XCTAssertTrue(failedAgain.rereads)
        XCTAssertEqual(failedAgain.progress?.attempts, 2)
        XCTAssertEqual(
            failedAgain.progress?.notBefore,
            start.addingTimeInterval(31 + RemoteHostStore.automaticReconnectBackoffSeconds(afterAttempts: 2))
        )

        let recovered = RemoteHostStore.staleRosterRereadStep(
            failedAgain.progress, isCandidate: false, fetchInFlight: false, now: start.addingTimeInterval(40)
        )
        XCTAssertNil(recovered.progress, "a finished read that left the row connected ends the backoff")
        XCTAssertFalse(recovered.rereads)
    }

    func test_staleRosterReread_waitsOutItsBackoff() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let first = RemoteHostStore.staleRosterRereadStep(
            nil, isCandidate: true, fetchInFlight: false, now: start
        )
        let early = RemoteHostStore.staleRosterRereadStep(
            first.progress, isCandidate: true, fetchInFlight: false, now: start.addingTimeInterval(10)
        )
        XCTAssertFalse(early.rereads)
        XCTAssertEqual(early.progress, first.progress)
    }

    func test_automaticReconnect_backsOffAReachableHostThatStillFails() {
        XCTAssertEqual(RemoteHostStore.automaticReconnectBackoffSeconds(afterAttempts: 0), 0)
        XCTAssertEqual(RemoteHostStore.automaticReconnectBackoffSeconds(afterAttempts: 1), 30)
        XCTAssertEqual(RemoteHostStore.automaticReconnectBackoffSeconds(afterAttempts: 2), 60)
        XCTAssertEqual(RemoteHostStore.automaticReconnectBackoffSeconds(afterAttempts: 5), 480)
        XCTAssertEqual(RemoteHostStore.automaticReconnectBackoffSeconds(afterAttempts: 6), 600)
        XCTAssertEqual(RemoteHostStore.automaticReconnectBackoffSeconds(afterAttempts: 40), 600)
    }

    /// A wake, a network change or the session-owner probe can retire the
    /// dead tunnel a pane parked on. Only a user's disconnect may take the
    /// pane's claim to the automatic reattach away.
    func test_tunnelRecoveryMark_survivesRegistryRetireButNotUserDisconnect() {
        XCTAssertTrue(PeerClientCoordinator.keepsTunnelRecoveryMark(
            awaitsTunnelRecovery: true, preparationIsAutomatic: true
        ))
        XCTAssertFalse(
            PeerClientCoordinator.keepsTunnelRecoveryMark(
                awaitsTunnelRecovery: true, preparationIsAutomatic: false
            ),
            "Disconnect Host ends the automatic reattach"
        )
        XCTAssertFalse(
            PeerClientCoordinator.keepsTunnelRecoveryMark(
                awaitsTunnelRecovery: false, preparationIsAutomatic: true
            ),
            "a retire never grants the mark to a pane that did not park on a failed tunnel"
        )
    }

    /// Once a pane's own attempts are spent: wait for a restarting tunnel,
    /// park on one that gave up, and end only on a tunnel that is up (the
    /// host refused the pane) or stopped on purpose.
    func test_circuitOpen_waitsParksOrEndsByTunnelState() {
        func disposition(_ state: PeerSSHTunnelState?, canPark: Bool = true) -> PeerRelaySession.CircuitOpenDisposition {
            PeerRelaySession.circuitOpenDisposition(tunnelState: state, canPark: canPark)
        }
        XCTAssertEqual(disposition(.reconnecting(attempt: 9)), .waitForTunnel)
        XCTAssertEqual(disposition(.down(reason: "ssh exited")), .waitForTunnel)
        XCTAssertEqual(disposition(.starting), .waitForTunnel)
        XCTAssertEqual(disposition(.failed(reason: "gave up after 12 attempts")), .parkUntilHostAnswers)
        XCTAssertEqual(
            disposition(.failed(reason: "gave up after 12 attempts"), canPark: false), .end,
            "a pane with no owner to preserve it ends as before"
        )
        XCTAssertEqual(disposition(.up), .end, "an up tunnel means the host refused this pane")
        XCTAssertEqual(disposition(.stopped), .end, "a stopped tunnel was ended on purpose")
        XCTAssertEqual(disposition(nil), .end, "a direct host has no tunnel to wait for")
    }

    func test_reconnectReplacementKeepsTheDeadPanesDelivery() {
        XCTAssertTrue(PeerPaneSession.replacementUsesManualIO(previous: .manualSurface))
        XCTAssertFalse(PeerPaneSession.replacementUsesManualIO(previous: .relaySocket))
        XCTAssertFalse(PeerPaneSession.replacementUsesManualIO(previous: .callback))
    }

    @MainActor
    private func attachWithManualIO(surfaceType: String?) async throws -> PeerRelaySession.PtyDelivery {
        try await attachPane(surfaceType: surfaceType, manualIO: true) { $0.relaySession.ptyDelivery }
    }

    @MainActor
    private func attachPane<T>(
        surfaceType: String?,
        manualIO: Bool,
        read: (PeerPaneSession) -> T
    ) async throws -> T {
        let socketPath = "/tmp/peer-manual-io-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(socketPath: socketPath, capabilities: [])
        _ = try host.start()
        defer { host.stop() }
        let registry = PeerPaneHostRegistry.shared
        let spec = PeerPaneHostSpec.direct(sockPath: socketPath)
        let lease = try await registry.acquire(spec)
        defer { registry.release(lease) }

        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = host.surfaceID
        surface.cols = 80
        surface.rows = 24
        if let surfaceType { surface.surfaceType = surfaceType }
        let pane = try await PeerPaneSession.attach(
            lease: lease, surface: surface, title: "manual", spec: spec, manualIO: manualIO
        )
        defer { pane.teardown() }
        return read(pane)
    }

    /// A pane for a manual-surface session is a shell-less manual-IO surface;
    /// one for a helper session runs the helper. Every pane-creating path
    /// builds its panel from `makePaneIO`.
    @MainActor
    func test_paneIOForAManualSurfaceSessionHasNoShell() async throws {
        let io = try await attachPane(surfaceType: nil, manualIO: true) { $0.makePaneIO() }
        XCTAssertNotNil(io.manualIO)
        XCTAssertNil(io.command)
        XCTAssertTrue(io.environment.isEmpty)
    }

    /// A torn-off copy follows the pane it copies even when the default
    /// (manual IO, unless the environment says `0`) differs.
    @MainActor
    func test_copyOfAPaneKeepsItsDelivery() async throws {
        let helperCopy = try await attachPane(surfaceType: nil, manualIO: false) { $0.copyUsesManualIO }
        XCTAssertFalse(helperCopy)
        let manualCopy = try await attachPane(surfaceType: nil, manualIO: true) { $0.copyUsesManualIO }
        XCTAssertTrue(manualCopy)
    }

    @MainActor
    func test_paneIOForAHelperSessionRunsTheHelper() async throws {
        let (io, launch) = try await attachPane(surfaceType: nil, manualIO: false) {
            ($0.makePaneIO(), $0.relayLaunchCommand)
        }
        XCTAssertNil(io.manualIO)
        XCTAssertEqual(io.command, launch)
        XCTAssertNotNil(io.environment["TERMMESH_PEER_RELAY_SOCKET"])
    }

    @MainActor
    func test_attachWithManualIOUsesTheManualSurfaceForATerminal() async throws {
        let delivery = try await attachWithManualIO(surfaceType: nil)
        guard case .manualSurface = delivery else {
            return XCTFail("a terminal surface attached with manualIO got \(delivery)")
        }
    }

    @MainActor
    func test_attachWithManualIOKeepsTheCallbackForAnAgent() async throws {
        let delivery = try await attachWithManualIO(surfaceType: SessionHostPanes.agentSurfaceType)
        guard case .callback = delivery else {
            return XCTFail("an agent surface must keep the callback delivery, got \(delivery)")
        }
    }

    /// The wiring, not just the predicates: a pane parked because its tunnel
    /// gave up survives a failed replacement and an automatic retire through
    /// the coordinator's own registry hooks, and only a user disconnect takes
    /// its claim to the automatic reattach away.
    @MainActor
    func test_tunnelRecoveryPark_survivesAutomaticRetireAndFailedReplacement() async throws {
        let socketPath = "/tmp/peer-park-wiring-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(socketPath: socketPath, capabilities: [])
        let hostTask = try host.start()
        defer { host.stop() }
        let registry = PeerPaneHostRegistry.shared
        let coordinator = PeerClientCoordinator.shared
        let spec = PeerPaneHostSpec.direct(sockPath: socketPath)
        let key = spec.hostKey
        let savedRetire = registry.hostTransportWillRetire
        let savedReplace = registry.hostTransportDidReplace
        let savedAbandon = registry.hostTransportReplacementAbandoned
        defer {
            registry.hostTransportWillRetire = savedRetire
            registry.hostTransportDidReplace = savedReplace
            registry.hostTransportReplacementAbandoned = savedAbandon
        }
        coordinator.installHostTransportReplacementHooks()

        let lease = try await registry.acquire(spec)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = host.surfaceID
        surface.cols = 80
        surface.rows = 24
        surface.surfaceType = SessionHostPanes.agentSurfaceType
        let pane = try await PeerPaneSession.attach(lease: lease, surface: surface, title: "park", spec: spec)
        registry.release(lease)
        coordinator.registerPaneSession(pane)
        defer {
            coordinator.deregisterPaneSession(pane)
            pane.teardown()
        }

        pane.prepareForHostTransportDisconnect(stopRelay: false, tunnelGaveUp: true)
        pane.relaySession.awaitTransportReplacementForTesting()
        XCTAssertTrue(pane.awaitsTunnelRecovery)

        registry.hostTransportReplacementAbandoned?(key)
        XCTAssertTrue(
            pane.relaySession.isAwaitingTransportReplacement,
            "a replacement that failed while the host was away must not end the park"
        )

        registry.hostTransportWillRetire?(key)
        XCTAssertTrue(pane.awaitsTunnelRecovery, "an automatic retire keeps the claim to the reattach")

        _ = coordinator.preparePanesForHostDisconnect(key)
        XCTAssertFalse(pane.awaitsTunnelRecovery, "Disconnect Host ends the automatic reattach")
        _ = hostTask
    }

    func test_parkedReattach_backsOffAReachableHostAndForgetsIdleOnes() {
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(PeerClientCoordinator.mayAttemptParkedReattach(nil, at: start))
        let first = PeerClientCoordinator.parkedReattachBackoff(afterFailureFollowing: nil, at: start)
        XCTAssertEqual(first.attempts, 1)
        XCTAssertEqual(first.notBefore, start.addingTimeInterval(30))
        XCTAssertFalse(PeerClientCoordinator.mayAttemptParkedReattach(first, at: start.addingTimeInterval(29)))
        XCTAssertTrue(PeerClientCoordinator.mayAttemptParkedReattach(first, at: start.addingTimeInterval(30)))
        let second = PeerClientCoordinator.parkedReattachBackoff(
            afterFailureFollowing: first, at: start.addingTimeInterval(30)
        )
        XCTAssertEqual(second.attempts, 2)
        XCTAssertEqual(second.notBefore, start.addingTimeInterval(90))

        let parked = PeerPaneHostSpec.direct(sockPath: "/tmp/psp-unit-parked.sock").hostKey
        let idle = PeerPaneHostSpec.direct(sockPath: "/tmp/psp-unit-idle.sock").hostKey
        XCTAssertEqual(
            PeerClientCoordinator.hostKeysToForget(remembered: [parked, idle], waiting: [parked]),
            [idle]
        )
    }

    /// A ProxyCommand host stays unprobeable for the whole incident; asking
    /// `ssh -G` again every pass spawned a process for nothing. Only a failed
    /// lookup is asked again.
    func test_probeResolution_remembersUnprobeableButNotAFailedLookup() {
        let target = PeerHostProbeTarget(host: "100.64.60.4", port: 22)
        XCTAssertTrue(PeerClientCoordinator.remembersProbeResolution(.target(target)))
        XCTAssertTrue(PeerClientCoordinator.remembersProbeResolution(.unprobeable))
        XCTAssertFalse(PeerClientCoordinator.remembersProbeResolution(.unresolved))
        XCTAssertEqual(PeerHostReachabilityProbe.Resolution.target(target).target, target)
        XCTAssertNil(PeerHostReachabilityProbe.Resolution.unprobeable.target)
    }

    /// A replacement that fails while the host is still away must not end a
    /// pane parked on its failed tunnel; that was the Project leader the
    /// park exists to keep.
    func test_failedReplacement_keepsTunnelRecoveryParks() {
        XCTAssertFalse(PeerClientCoordinator.abandonsParkOnFailedReplacement(awaitsTunnelRecovery: true))
        XCTAssertTrue(PeerClientCoordinator.abandonsParkOnFailedReplacement(awaitsTunnelRecovery: false))
    }

    /// A pane whose own attempts ran out keeps waiting only while its tunnel
    /// is still trying; a tunnel that is up or has given up decides at once.
    func test_reconnectCircuit_waitsOnlyForARestartingTunnel() {
        XCTAssertTrue(PeerRelaySession.isRestarting(.starting))
        XCTAssertTrue(PeerRelaySession.isRestarting(.down(reason: "ssh exited")))
        XCTAssertTrue(PeerRelaySession.isRestarting(.reconnecting(attempt: 4)))
        XCTAssertFalse(PeerRelaySession.isRestarting(.up))
        XCTAssertFalse(PeerRelaySession.isRestarting(.failed(reason: "gave up after 12 attempts")))
        XCTAssertFalse(PeerRelaySession.isRestarting(.stopped))
        XCTAssertGreaterThan(
            PeerRelaySession.tunnelVerdictWaitSeconds, 420,
            "the wait must outlast the tunnel's own restart budget (about seven minutes)"
        )
    }

    func test_rosterRecovery_reusesProvenanceOnlyForTheSameTunnel() {
        let endpoint = PeerHostEndpointProvenance(
            sshTarget: "jinwoo@100.64.60.4", port: nil, identityFile: nil, remoteSocket: ""
        )
        let saved = (path: "/tmp/tm-peer-ssh-1-a.sock", provenance: endpoint)
        XCTAssertEqual(
            RemoteHostStore.rosterRecoveryProvenance(saved: saved, path: "/tmp/tm-peer-ssh-1-a.sock"),
            endpoint
        )
        XCTAssertNil(
            RemoteHostStore.rosterRecoveryProvenance(saved: saved, path: "/tmp/tm-peer-ssh-1-b.sock"),
            "launch metadata read over another tunnel must not inherit the lost one's endpoint"
        )
        XCTAssertNil(RemoteHostStore.rosterRecoveryProvenance(saved: nil, path: "/tmp/tm-peer-ssh-1-a.sock"))
    }

    func test_reachabilityProbe_readsTheHopSSHWouldDial() {
        XCTAssertEqual(
            PeerHostReachabilityProbe.hop(fromSSHConfig: "user jinwoo\nhostname 100.64.60.4\nport 22\n"),
            .direct(PeerHostProbeTarget(host: "100.64.60.4", port: 22))
        )
        XCTAssertEqual(
            PeerHostReachabilityProbe.hop(fromSSHConfig: "hostname box.example\nport 2222\nproxycommand none\n"),
            .direct(PeerHostProbeTarget(host: "box.example", port: 2222))
        )
        XCTAssertEqual(
            PeerHostReachabilityProbe.hop(fromSSHConfig: "hostname inner\nport 22\nproxyjump ops@bastion:2200,mid\n"),
            .jump("ops@bastion:2200")
        )
        XCTAssertEqual(
            PeerHostReachabilityProbe.hop(fromSSHConfig: "hostname inner\nport 22\nproxycommand nc -X 5 -x p:1080 %h %p\n"),
            .unprobeable
        )
        XCTAssertEqual(
            PeerHostReachabilityProbe.jumpDestination("ops@bastion:2200").destination, "ops@bastion"
        )
        XCTAssertEqual(PeerHostReachabilityProbe.jumpDestination("ops@bastion:2200").port, 2200)
        XCTAssertNil(PeerHostReachabilityProbe.jumpDestination("bastion").port)
    }

    @MainActor
    func test_transportRecovery_coalescesStaleGenerationAndAllowsNextIncident() async {
        let recovery = PeerPaneTransportRecovery()
        var refreshCount = 0

        let first = await recovery.refresh(after: 0) { refreshCount += 1; return true }
        XCTAssertEqual(first, 1)
        XCTAssertEqual(refreshCount, 1)

        // A sibling attached through generation 0 reports the same outage
        // after the first pane already refreshed it. It must join generation
        // 1 without restarting the replacement transport.
        let sibling = await recovery.refresh(after: 0) { refreshCount += 100; return true }
        XCTAssertEqual(sibling, 1)
        XCTAssertEqual(refreshCount, 1)

        // A later failure of generation 1 is a new incident and gets one new
        // refresh of its own.
        let next = await recovery.refresh(after: first) { refreshCount += 1; return true }
        XCTAssertEqual(next, 2)
        XCTAssertEqual(refreshCount, 2)
    }

    /// Pane, live mirror and sidebar roster all report the same pooled SSH
    /// generation when one tunnel stalls. Every consumer must join the first
    /// refresh; otherwise the second heartbeat kills the replacement tunnel.
    @MainActor
    func test_transportRecovery_coalescesPaneMirrorAndSidebarFailure() async {
        let recovery = PeerPaneTransportRecovery()
        var refreshCount = 0

        async let pane = recovery.refresh(after: 0) { refreshCount += 1; return true }
        async let mirror = recovery.refresh(after: 0) { refreshCount += 1; return true }
        async let sidebar = recovery.refresh(after: 0) { refreshCount += 1; return true }
        let generations = await [pane, mirror, sidebar]

        XCTAssertEqual(generations, [1, 1, 1])
        XCTAssertEqual(refreshCount, 1)
    }

    /// A consumer can attach after the generation counter advances but before
    /// that transport restart finishes. Reporting its failure with the current
    /// generation must join the in-flight restart, not start another one.
    @MainActor
    func test_transportRecovery_currentGenerationJoinsInFlightRefresh() async {
        let recovery = PeerPaneTransportRecovery()
        var refreshCount = 0
        var releaseRefresh: CheckedContinuation<Void, Never>?

        let firstTask = Task { @MainActor in
            await recovery.refresh(after: 0) {
                refreshCount += 1
                await withCheckedContinuation { releaseRefresh = $0 }
                return true
            }
        }
        while releaseRefresh == nil { await Task.yield() }

        let observedGeneration = recovery.generation
        let siblingTask = Task { @MainActor in
            await recovery.refresh(after: observedGeneration) { refreshCount += 100; return true }
        }
        await Task.yield()
        XCTAssertEqual(refreshCount, 1)

        releaseRefresh?.resume()
        let generations = await [firstTask.value, siblingTask.value]
        XCTAssertEqual(generations, [1, 1])
        XCTAssertEqual(refreshCount, 1)
    }

    @MainActor
    func test_transportRecovery_failureKeepsGenerationRetryable() async {
        let recovery = PeerPaneTransportRecovery()
        var refreshCount = 0

        let failed = await recovery.refresh(after: 0) {
            refreshCount += 1
            return false
        }
        XCTAssertEqual(failed, 0)
        XCTAssertEqual(recovery.generation, 0)

        let retried = await recovery.refresh(after: 0) {
            refreshCount += 1
            return true
        }
        XCTAssertEqual(retried, 1)
        XCTAssertEqual(refreshCount, 2)
    }

    func test_transportRecovery_failedStoppedAndTimeoutAreNotSuccess() {
        XCTAssertEqual(
            PeerPaneHostLease.recoveryResult(
                for: .failed(reason: "unreachable"), sawRestart: true, timedOut: false
            ),
            false
        )
        XCTAssertEqual(
            PeerPaneHostLease.recoveryResult(
                for: .stopped, sawRestart: true, timedOut: false
            ),
            false
        )
        XCTAssertEqual(
            PeerPaneHostLease.recoveryResult(
                for: .reconnecting(attempt: 1), sawRestart: true, timedOut: true
            ),
            false
        )
        XCTAssertEqual(
            PeerPaneHostLease.recoveryResult(
                for: .up, sawRestart: true, timedOut: false
            ),
            true
        )
        XCTAssertNil(
            PeerPaneHostLease.recoveryResult(
                for: .reconnecting(attempt: 1), sawRestart: true, timedOut: false
            )
        )
        // The pre-restart `.up` the poll loop exists to reject: `forceReconnect`
        // has been called but the tunnel has not left `.up` yet, so nothing has
        // been observed that could count as a completed recovery. Without this
        // row, dropping `sawRestart` from the first guard keeps every other
        // assertion above green while this input silently flips nil -> true.
        XCTAssertNil(
            PeerPaneHostLease.recoveryResult(
                for: .up, sawRestart: false, timedOut: false
            )
        )
    }

    /// PR255 follow-up regression (logic-1, Medium): `forceReconnect` can report
    /// "scheduled" for a restart that was already in flight (see
    /// `PeerSSHTunnel.forceReconnect`'s `restartTask != nil` early return). If
    /// that restart finishes before the poller in `refreshTransport` takes its
    /// first read, the tunnel reads `.up` for the entire poll window and
    /// `sawRestart` never flips true. Timing out on that state must still count
    /// as recovered, not as a failure — misclassifying it leaves the generation
    /// un-bumped, so the next sibling failure report re-runs `forceReconnect`
    /// and kills the (already healthy) replacement tunnel.
    func test_recoveryResult_joinedInFlightRestartThatWasAlreadyUpCountsAsRecovered() {
        XCTAssertEqual(
            PeerPaneHostLease.recoveryResult(for: .up, sawRestart: false, timedOut: true),
            true
        )
    }

    /// Drains queued main-actor work until `condition` holds.
    ///
    /// The cancellation tests below assert on a flag a *different* task sets,
    /// and awaiting the caller does not order that: `cancelWaiter` resumes the
    /// waiting caller BEFORE it calls `refresh.task.cancel()`, and cancelling
    /// the action task only schedules the sleeping `Task.sleep` to throw. So
    /// `await owner.value` can resolve one or more hops before the action's
    /// catch block runs. Asserting straight after the await is a coin flip —
    /// it is what made `test_transportRecovery_cancelledOwnerClearsSlotForRetry`
    /// fail on the mac-sub runner while passing under casual local reads.
    @MainActor
    private func waitFor(
        _ condition: () -> Bool,
        yields: Int = 1_000
    ) async -> Bool {
        for _ in 0..<yields {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    @MainActor
    func test_transportRecovery_cancelledOwnerClearsSlotForRetry() async {
        let recovery = PeerPaneTransportRecovery()
        var actionStarted = false
        var actionWasCancelled = false

        let owner = Task { @MainActor in
            await recovery.refresh(after: 0) {
                actionStarted = true
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                    return true
                } catch is CancellationError {
                    actionWasCancelled = true
                    return false
                } catch {
                    return false
                }
            }
        }
        while !actionStarted { await Task.yield() }
        owner.cancel()
        let cancelledGeneration = await owner.value
        XCTAssertEqual(cancelledGeneration, 0)
        let actionCancelled = await waitFor({ actionWasCancelled })
        XCTAssertTrue(
            actionCancelled,
            "owner cancellation must reach the in-flight refresh action"
        )

        let retried = await recovery.refresh(after: 0) { true }
        XCTAssertEqual(retried, 1)
    }

    @MainActor
    func test_transportRecovery_cancelledWaiterDoesNotCancelSharedOwner() async {
        let recovery = PeerPaneTransportRecovery()
        var releaseRefresh: CheckedContinuation<Void, Never>?

        let owner = Task { @MainActor in
            await recovery.refresh(after: 0) {
                await withCheckedContinuation { releaseRefresh = $0 }
                return true
            }
        }
        while releaseRefresh == nil { await Task.yield() }
        let waiter = Task { @MainActor in
            await recovery.refresh(after: 0) { XCTFail("waiter ran duplicate action"); return true }
        }
        await Task.yield()
        waiter.cancel()
        let cancelledGeneration = await waiter.value
        XCTAssertEqual(cancelledGeneration, 0)

        releaseRefresh?.resume()
        let recoveredGeneration = await owner.value
        XCTAssertEqual(recoveredGeneration, 1)
        XCTAssertEqual(recovery.generation, 1)
    }

    /// `cancel()` is wired into `PeerPaneHostLease.teardown()` so a pane closed
    /// mid-recovery releases every caller waiting on `refreshTransport()`
    /// instead of leaving them parked forever. The cancelled-owner and
    /// cancelled-waiter tests above only exercise `cancelWaiter()` via
    /// `Task.cancel()` on one caller; this drives `cancel()` itself, covering
    /// the owner, a joined waiter, that the shared refresh task is actually
    /// cancelled, that the slot is cleared for a fresh attempt, and that later
    /// recovery still works.
    @MainActor
    func test_transportRecovery_cancelResumesOwnerAndWaiterAndClearsSlotForRetry() async {
        let recovery = PeerPaneTransportRecovery()
        var actionStarted = false
        var actionWasCancelled = false

        let owner = Task { @MainActor in
            await recovery.refresh(after: 0) {
                actionStarted = true
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                    return true
                } catch is CancellationError {
                    actionWasCancelled = true
                    return false
                } catch {
                    return false
                }
            }
        }
        while !actionStarted { await Task.yield() }

        let waiter = Task { @MainActor in
            await recovery.refresh(after: 0) {
                XCTFail("waiter must not run a duplicate action")
                return true
            }
        }
        await Task.yield()

        let preCancelGeneration = recovery.generation
        recovery.cancel()

        let ownerResult = await owner.value
        let waiterResult = await waiter.value
        XCTAssertEqual(
            ownerResult, preCancelGeneration,
            "cancel() must resume the owner with the pre-cancel generation"
        )
        XCTAssertEqual(
            waiterResult, preCancelGeneration,
            "cancel() must resume every waiter with the pre-cancel generation"
        )
        XCTAssertEqual(recovery.generation, preCancelGeneration, "cancel() must not advance the generation")

        var retryCount = 0
        let retried = await recovery.refresh(after: preCancelGeneration) {
            retryCount += 1
            return true
        }
        XCTAssertEqual(
            retryCount, 1,
            "a later report must start a fresh refresh, not join the cancelled slot"
        )
        XCTAssertEqual(
            retried, preCancelGeneration + 1,
            "recovery after cancel() must still be able to advance the generation"
        )
        let actionCancelled = await waitFor({ actionWasCancelled })
        XCTAssertTrue(
            actionCancelled,
            "cancel() must cancel the shared in-flight refresh task"
        )
    }

    func test_forceReconnectDoesNotRearmStoppedTunnel() {
        let tunnel = PeerSSHTunnel(
            sshTarget: "example.invalid",
            remoteSockPath: "/tmp/peer.sock"
        )

        XCTAssertFalse(tunnel.forceReconnect(reason: "late failure"))
        XCTAssertEqual(tunnel.currentState, .stopped)
    }

    /// The case above only proves `forceReconnect` refuses a tunnel that was
    /// never started — `wantsRunning` is false there for the trivial reason
    /// that nothing ever set it. The regression the guard exists for is the
    /// armed-then-retired one named in its own source comment: "a late
    /// pane/mirror heartbeat must never re-arm a tunnel its lease retired."
    ///
    /// `retry()` arms the tunnel without touching the network: it sets
    /// `wantsRunning` and installs a restart task whose first attempt sleeps a
    /// second before it would ever call `spawnOnce()`, and `stop()` cancels
    /// that task well inside the second.
    func test_forceReconnectDoesNotRearmRetiredTunnel() {
        let tunnel = PeerSSHTunnel(
            sshTarget: "example.invalid",
            remoteSockPath: "/tmp/peer.sock"
        )

        tunnel.retry()
        XCTAssertTrue(
            tunnel.forceReconnect(reason: "live failure"),
            "an armed tunnel must accept a reconnect, otherwise the case below proves nothing"
        )

        tunnel.stop()

        XCTAssertFalse(
            tunnel.forceReconnect(reason: "late failure after stop"),
            "a heartbeat landing after stop() must not re-arm a retired tunnel"
        )
        // Idempotent: a retired tunnel stays retired however often it is asked.
        XCTAssertFalse(tunnel.forceReconnect(reason: "later failure after stop"))

        // `currentState` is deliberately not asserted here. `stop()` does emit
        // `.stopped` synchronously, but the restart task `retry()` armed can
        // still deliver its own queued `.down` afterwards, so the state read is
        // ordering-dependent in a way the return value is not.
    }

    /// Reattach-on-reconnect is for panes a person chose to disconnect. An
    /// accidental transport loss has recovery of its own, and reattaching it
    /// here too would rebuild the pane twice for one failure.
    @MainActor
    func test_reattachAfterHostReconnect_onlyForPanesADeliberateDisconnectKept() {
        let host = PeerPaneHostSpec.direct(sockPath: "/tmp/psp-unit-reattach.sock").hostKey
        let otherHost = PeerPaneHostSpec.direct(sockPath: "/tmp/psp-unit-other.sock").hostKey

        XCTAssertTrue(
            PeerClientCoordinator.shouldReattachAfterHostReconnect(
                leaseKey: host, reconnectedHost: host,
                hostTransportWasDisconnected: true, isTorndown: false
            )
        )
        XCTAssertFalse(
            PeerClientCoordinator.shouldReattachAfterHostReconnect(
                leaseKey: otherHost, reconnectedHost: host,
                hostTransportWasDisconnected: true, isTorndown: false
            ),
            "another host coming back says nothing about this pane"
        )
        XCTAssertFalse(
            PeerClientCoordinator.shouldReattachAfterHostReconnect(
                leaseKey: host, reconnectedHost: host,
                hostTransportWasDisconnected: false, isTorndown: false
            ),
            "an accidental drop already recovers on its own"
        )
        XCTAssertFalse(
            PeerClientCoordinator.shouldReattachAfterHostReconnect(
                leaseKey: host, reconnectedHost: host,
                hostTransportWasDisconnected: true, isTorndown: true
            ),
            "a torn-down pane has nothing to reattach"
        )
    }

    func test_ownedSessionReconnectStopsWhenHostLeaseWasRetired() {
        XCTAssertTrue(PeerRelaySession.shouldReconnectOwnedSession(
            ownsSession: true, isTorndown: false,
            isCurrentSession: true, hostLeaseIsActive: true
        ))
        XCTAssertFalse(PeerRelaySession.shouldReconnectOwnedSession(
            ownsSession: true, isTorndown: false,
            isCurrentSession: true, hostLeaseIsActive: false
        ))
    }

    func test_ownedReconnectParksOnRetiredLeaseOnlyWhileAReplacementIsAwaited() {
        func step(
            ownsSession: Bool = true, isTorndown: Bool = false,
            isCurrentSession: Bool = true, hostLeaseIsActive: Bool,
            awaiting: Bool
        ) -> PeerRelaySession.OwnedReconnectStep {
            PeerRelaySession.ownedReconnectStep(
                ownsSession: ownsSession, isTorndown: isTorndown,
                isCurrentSession: isCurrentSession,
                hostLeaseIsActive: hostLeaseIsActive,
                awaitingTransportReplacement: awaiting
            )
        }
        XCTAssertEqual(step(hostLeaseIsActive: true, awaiting: false), .proceed)
        XCTAssertEqual(step(hostLeaseIsActive: true, awaiting: true), .proceed)
        XCTAssertEqual(
            step(hostLeaseIsActive: false, awaiting: true), .park,
            "a deliberately retired lease with a replacement expected must keep the helper alive"
        )
        XCTAssertEqual(
            step(hostLeaseIsActive: false, awaiting: false), .stop,
            "a retired lease nobody is replacing still ends the pane"
        )
        XCTAssertEqual(step(isTorndown: true, hostLeaseIsActive: false, awaiting: true), .stop)
        XCTAssertEqual(step(isCurrentSession: false, hostLeaseIsActive: false, awaiting: true), .stop)
        XCTAssertEqual(step(ownsSession: false, hostLeaseIsActive: false, awaiting: true), .stop)
    }

    func test_onlyRelayHelperPanesWaitForATransportReplacement() {
        XCTAssertTrue(PeerRelaySession.mayAwaitTransportReplacement(
            ownsSession: true, rendersTerminal: true, isTorndown: false
        ))
        XCTAssertFalse(
            PeerRelaySession.mayAwaitTransportReplacement(
                ownsSession: true, rendersTerminal: false, isTorndown: false
            ),
            "callback (agent) panes rebuild through their own reattach and must not park"
        )
        XCTAssertFalse(PeerRelaySession.mayAwaitTransportReplacement(
            ownsSession: false, rendersTerminal: true, isTorndown: false
        ))
        XCTAssertFalse(PeerRelaySession.mayAwaitTransportReplacement(
            ownsSession: true, rendersTerminal: true, isTorndown: true
        ))
    }

    func test_hostReconnectLeavesARefusedPaneOnItsBanner() {
        XCTAssertEqual(
            PeerPaneSession.hostReconnectReattach(retargeted: true, surfaceWasRejected: false),
            .moved
        )
        XCTAssertEqual(
            PeerPaneSession.hostReconnectReattach(retargeted: false, surfaceWasRejected: false),
            .rebuild,
            "a preserved pane whose relay ended (a direct host) is still rebuilt on Connect"
        )
        XCTAssertEqual(
            PeerPaneSession.hostReconnectReattach(retargeted: false, surfaceWasRejected: true),
            .leaveBanner,
            "an unattended rebuild of a refused pane would match a surface by title"
        )
    }

    func test_paneRetargetRequiresALiveReplacementForTheSameHost() {
        XCTAssertTrue(PeerPaneSession.mayRetarget(
            isTorndown: false, sameHost: true, sameLease: false, replacementIsActive: true
        ))
        XCTAssertFalse(PeerPaneSession.mayRetarget(
            isTorndown: true, sameHost: true, sameLease: false, replacementIsActive: true
        ))
        XCTAssertFalse(PeerPaneSession.mayRetarget(
            isTorndown: false, sameHost: false, sameLease: false, replacementIsActive: true
        ))
        XCTAssertFalse(PeerPaneSession.mayRetarget(
            isTorndown: false, sameHost: true, sameLease: true, replacementIsActive: true
        ))
        XCTAssertFalse(PeerPaneSession.mayRetarget(
            isTorndown: false, sameHost: true, sameLease: false, replacementIsActive: false
        ))
    }

    @MainActor
    func test_registry_concurrentFirstAcquireYieldsOneLease() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-race.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)

        async let a = registry.acquire(spec)
        async let b = registry.acquire(spec)
        let (leaseA, leaseB) = try await (a, b)
        XCTAssertTrue(leaseA === leaseB, "concurrent first-acquires must pool one lease")

        registry.release(leaseA)
        registry.release(leaseB)
        XCTAssertNil(registry.activeLease(forKey: spec.hostKey))
    }

    @MainActor
    func test_cancelPendingAcquire_cancelsOnlyTheSelectedWaiter() async throws {
        let registry = PeerPaneHostRegistry.shared
        let spec = PeerPaneHostSpec.direct(sockPath: "/tmp/psp-unit-\(getpid())-shared-cancel.sock")
        let key = spec.hostKey
        let waiterA = UUID()
        let waiterB = UUID()
        var open = false
        registry.startDelayForTests = { _ in
            let deadline = Date().addingTimeInterval(2)
            while !open, !Task.isCancelled, Date() < deadline { await Task.yield() }
            XCTAssertTrue(open || Task.isCancelled)
        }
        defer { registry.startDelayForTests = nil }
        let paneA = Task { @MainActor in try await registry.acquire(spec, waiter: waiterA) }
        let paneB = Task { @MainActor in try await registry.acquire(spec, waiter: waiterB) }
        let deadline = Date().addingTimeInterval(2)
        while registry.pendingWaiterCountForTests(for: key) < 2, Date() < deadline { await Task.yield() }
        XCTAssertEqual(registry.pendingWaiterCountForTests(for: key), 2)
        XCTAssertTrue(registry.cancelPendingAcquire(for: key, waiter: waiterA))
        XCTAssertEqual(registry.pendingWaiterCountForTests(for: key), 1)
        do {
            _ = try await paneA.value
            XCTFail("the selected waiter must be cancelled")
        } catch is CancellationError {}
        open = true
        let lease = try await paneB.value
        XCTAssertTrue(registry.activeLease(forKey: key) === lease)
        registry.release(lease)
        XCTAssertNil(registry.activeLease(forKey: key))
        XCTAssertEqual(registry.pendingWaiterCountForTests(for: key), 0)
    }

    /// A caller cancelled *after* the start task already produced a lease must
    /// not leave that lease unowned: `makeLease` has spawned the tunnel by then,
    /// and nothing else would ever stop it.
    @MainActor
    func test_registry_cancelledAcquireTearsDownInsteadOfOrphaning() async throws {
        let registry = PeerPaneHostRegistry.shared
        let sockPath = "/tmp/psp-unit-\(getpid())-cancel.sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        XCTAssertNil(registry.activeLease(forKey: key))
        let teardownsBefore = registry.teardownCountForTests

        var acquisition: Task<PeerPaneHostLease, Error>?
        registry.leaseMadeForTests = { _ in acquisition?.cancel() }
        defer { registry.leaseMadeForTests = nil }
        let task = Task { @MainActor in try await registry.acquire(spec) }
        acquisition = task

        do {
            _ = try await task.value
            XCTFail("a cancelled acquire must not return a lease")
        } catch is CancellationError {
            // expected
        }

        XCTAssertNil(registry.activeLease(forKey: key), "cancelled acquire must leave the pool empty")
        XCTAssertEqual(
            registry.teardownCountForTests,
            teardownsBefore + 1,
            "the already-created lease must be torn down, not orphaned"
        )
    }

    @MainActor
    func test_savedRunnerRepeatedLaunchReusesExactEnsuredSurfaceID() async throws {
        // This is intentionally a bare-xcodebuild regression test. Debug apps
        // do not run reload.sh's binary-copy step, but they must still attach
        // terminal surfaces through a checkout or installed release helper.
        // The old bundle-only check skipped this test and hid project restore
        // failures behind an opaque noRelayBinary error.
        let relay = PeerRelaySession.findRelayBinary()
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: relay),
            "needs a checkout, bundled, or installed term-mesh-peer-relay"
        )

        let socketPath = "/tmp/peer-runner-test-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = RunnerMockHost(socketPath: socketPath)
        let hostTask = try host.start()
        defer { host.stop() }

        let hostSpec = PeerPaneHostSpec.direct(sockPath: socketPath)
        let lease = try await PeerPaneHostRegistry.shared.acquire(hostSpec)
        defer { PeerPaneHostRegistry.shared.release(lease) }
        let surface = PeerRunnerSurfaceSpec(
            key: "runner:build:SECRET_KEY",
            cwd: "/app/runner",
            executable: "/SECRET_EXECUTABLE/bin/sh",
            args: ["-lc", "exec make test --token=SECRET_ARGUMENT"]
        )
        let attachment = PeerRunnerAttachment(title: "Build Runner", cols: 120, rows: 36)

        // The mock host runs in a detached Task nobody awaits, so when it
        // rejects a step it just closes the socket and the client reports
        // ENOTCONN — the same opaque symptom no matter what actually went
        // wrong. Report the host's own reason alongside the client's.
        func mockHostReason() async -> String {
            do {
                try await hostTask.value
                return "host finished without error"
            } catch {
                return String(describing: error)
            }
        }

        let first: (session: PeerPaneSession, outcome: PeerEnsureSurfaceOutcome)
        do {
            first = try await PeerPaneSession.ensureAndAttach(
                lease: lease,
                surfaceSpec: surface,
                attachment: attachment,
                hostSpec: hostSpec
            )
        } catch {
            XCTFail("first ensureAndAttach failed: \(error) — mock host: \(await mockHostReason())")
            return
        }
        defer { first.session.teardown() }
        let second = try await PeerPaneSession.ensureAndAttach(
            lease: lease,
            surfaceSpec: surface,
            attachment: attachment,
            hostSpec: hostSpec
        )
        defer { second.session.teardown() }

        XCTAssertEqual(first.outcome.result, .created)
        XCTAssertEqual(second.outcome.result, .reused)
        XCTAssertEqual(first.outcome.surfaceID, host.surfaceID)
        XCTAssertEqual(second.outcome.surfaceID, host.surfaceID)
        XCTAssertEqual(first.session.originSurface.surfaceID, host.surfaceID)
        XCTAssertEqual(second.session.originSurface.surfaceID, host.surfaceID)
        XCTAssertEqual(host.attachedIDs(), [host.surfaceID, host.surfaceID])
        for visible in [
            first.session.surfaceTitle,
            first.session.originSurface.title,
            first.session.connectionInfo.targetTitle,
            second.session.surfaceTitle,
            second.session.originSurface.title,
            second.session.connectionInfo.targetTitle,
        ] {
            XCTAssertFalse(visible.contains("SECRET_KEY"))
            XCTAssertFalse(visible.contains("SECRET_EXECUTABLE"))
            XCTAssertFalse(visible.contains("SECRET_ARGUMENT"))
        }

        try await awaitHostCompletion(hostTask, host: host)
    }

    func test_bareDebugBuildCanFindCheckoutOrInstalledRelayHelper() {
        let candidates = PeerRelaySession.relayBinaryCandidates(
            bundlePath: "/DerivedData/Build/Products/Debug/term-mesh DEV.app",
            sourceFilePath: "/work/term-mesh/Sources/PeerRelaySession.swift",
            currentDirectoryPath: "/tmp/unrelated",
            installedAppPath: "/Applications/term-mesh.app"
        )

        XCTAssertEqual(
            candidates.prefix(2),
            [
                "/DerivedData/Build/Products/Debug/term-mesh DEV.app/Contents/Resources/bin/term-mesh-peer-relay",
                "/DerivedData/Build/Products/Debug/term-mesh DEV.app/Contents/MacOS/term-mesh-peer-relay",
            ]
        )
#if DEBUG
        XCTAssertTrue(candidates.contains(
            "/work/term-mesh/daemon/target/release/term-mesh-peer-relay"
        ))
        XCTAssertTrue(candidates.contains(
            "/Applications/term-mesh.app/Contents/Resources/bin/term-mesh-peer-relay"
        ))
        XCTAssertTrue(candidates.contains(
            "/tmp/unrelated/daemon/target/release/term-mesh-peer-relay"
        ))
#else
        // A release app must never execute a binary out of its launch
        // directory: every non-bundle candidate is a development shape.
        XCTAssertEqual(candidates.count, 2)
#endif
    }

    func test_savedRunnerProfileKeepsExecutionIdentitySeparateFromProjectBinding() throws {
        let profile = PeerHostProfile(
            displayName: "jw-server",
            sshTarget: "root@jw-server",
            savedRunner: PeerSavedRunnerProfile(
                surface: PeerRunnerSurfaceSpec(
                    key: "runner:cargo",
                    cwd: "/app/runner",
                    executable: "/usr/bin/cargo",
                    args: ["test"]
                )
            )
        )

        let json = try JSONEncoder().encode(profile)
        let text = try XCTUnwrap(String(data: json, encoding: .utf8))
        XCTAssertTrue(text.contains("runner:cargo"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("projectBinding"))
    }

    func test_plainSavedHostRemainsPickerOnly() throws {
        let profile = PeerHostProfile(
            displayName: "ARM builder",
            sshTarget: "builder-arm",
            remoteSocket: "/run/user/1000/term-mesh.sock"
        )

        XCTAssertNil(profile.savedRunner)
        let restored = try JSONDecoder().decode(
            PeerHostProfile.self,
            from: JSONEncoder().encode(profile)
        )
        XCTAssertNil(restored.savedRunner)
        XCTAssertEqual(restored.effectiveDisplayName, "ARM builder")
    }

    @MainActor
    func test_savedRunnerFailureConversionDropsPeerProvidedSecrets() {
        let secretMarkers = [
            "SECRET_EXECUTABLE",
            "SECRET_ARGUMENT",
            "SECRET_SSH_STDERR",
            "SECRET_ERROR_CONTEXT",
        ]
        let untrustedContext = """
            executable=/SECRET_EXECUTABLE/bin/tool
            args=--token=SECRET_ARGUMENT
            ssh_stderr=SECRET_SSH_STDERR
            detail=SECRET_ERROR_CONTEXT
            """
        let converted = PeerClientCoordinator.safeRunnerError(
            RelayError.ensureRejected(
                code: "COMMAND_NOT_FOUND",
                stage: "ensure",
                safeContext: untrustedContext
            ),
            fallbackStage: .probe
        )
        let visibleStatus = PeerSavedRunnerStatus(
            stage: converted.stage,
            machine: "jw-server",
            cwd: "/app/runner",
            errorCode: converted.code,
            safeContext: converted.context
        )
        let visibleText = [
            visibleStatus.stage.rawValue,
            visibleStatus.machine,
            visibleStatus.cwd,
            visibleStatus.errorCode ?? "",
            visibleStatus.safeContext ?? "",
        ].joined(separator: "\n")

        XCTAssertEqual(visibleStatus.stage, .ensure)
        XCTAssertEqual(visibleStatus.machine, "jw-server")
        XCTAssertEqual(visibleStatus.cwd, "/app/runner")
        XCTAssertEqual(visibleStatus.errorCode, "COMMAND_NOT_FOUND")
        XCTAssertEqual(visibleStatus.safeContext, "The configured executable does not exist")
        for secret in secretMarkers {
            XCTAssertFalse(visibleText.contains(secret))
        }
    }

}

/// Force Disconnect must close a host's mirrors and relay windows before its
/// panes. While a live mirror owns the workspace,
/// `Workspace.mirrorForwardsLocalActions` converts every local close into a
/// forwardClose to the host and returns false, so a pane closed first does not
/// go away — the host never pushes a layout dropping the last surface in a
/// workspace, and exactly one pane survives the teardown. Closing mirrors first
/// flips that predicate off before any pane is asked to close.
@MainActor
final class RemoteHostForceDisconnectOrderTests: XCTestCase {
    func test_forceDisconnectCounts_distinguishMirrorsPanesAndRelayWindows() {
        let paneObject = NSObject()
        let mirrorObject = NSObject()
        let windowObject = NSObject()
        let otherObject = NSObject()
        let pane = ObjectIdentifier(paneObject)
        let mirror = ObjectIdentifier(mirrorObject)
        let window = ObjectIdentifier(windowObject)
        let other = ObjectIdentifier(otherObject)

        let counts = PeerForceDisconnectCounts.classify(
            targetIDs: [pane, mirror, window, other],
            paneIDs: [pane], mirrorIDs: [mirror], relayWindowIDs: [window]
        )

        XCTAssertEqual(
            counts,
            PeerForceDisconnectCounts(
                total: 4, panes: 1, mirrors: 1, relayWindows: 1, other: 1
            )
        )
    }


    private func connection(
        _ kind: PeerRelayConnectionInfo.Kind,
        title: String
    ) -> PeerRelayConnectionInfo {
        PeerRelayConnectionInfo(
            id: ObjectIdentifier(NSObject()),
            kind: kind,
            hostSockPath: "/tmp/tm-peer-test.sock",
            hostDisplayName: "test-host",
            sshTarget: "root@test-host",
            sshPort: nil,
            identityFile: nil,
            remoteSockPath: "/run/user/0/tm-peer.sock",
            targetTitle: title,
            connectedAt: Date()
        )
    }

    func test_forceDisconnectOrder_putsPanesLast() {
        let rows = [
            connection(.pane, title: "pane-1"),
            connection(.workspace, title: "mirror"),
            connection(.pane, title: "pane-2"),
            connection(.console, title: "console"),
        ]

        let ordered = RemoteHostStore.forceDisconnectOrder(rows)

        XCTAssertEqual(ordered.map(\.targetTitle),
                       ["mirror", "console", "pane-1", "pane-2"])
    }

    /// The regression this guards: no pane may precede a non-pane, or that pane
    /// gets forwarded to the host instead of closed.
    func test_forceDisconnectOrder_noPaneBeforeANonPane() {
        let rows = [
            connection(.pane, title: "pane-1"),
            connection(.workspace, title: "mirror"),
        ]

        let ordered = RemoteHostStore.forceDisconnectOrder(rows)
        let firstPane = ordered.firstIndex { $0.kind == .pane }
        let lastNonPane = ordered.lastIndex { $0.kind != .pane }

        XCTAssertNotNil(firstPane)
        XCTAssertNotNil(lastNonPane)
        XCTAssertGreaterThan(firstPane!, lastNonPane!)
    }

    /// A force disconnect that silently dropped a row would leave that
    /// connection open with no remaining way to reach it.
    func test_forceDisconnectOrder_preservesEveryRow() {
        let rows = [
            connection(.pane, title: "pane-1"),
            connection(.workspace, title: "mirror"),
            connection(.pane, title: "pane-2"),
        ]

        let ordered = RemoteHostStore.forceDisconnectOrder(rows)

        XCTAssertEqual(ordered.count, rows.count)
        XCTAssertEqual(Set(ordered.map(\.targetTitle)),
                       Set(rows.map(\.targetTitle)))
    }

    /// activeConnections is already sorted by connectedAt; the close sequence
    /// should stay predictable within each group.
    func test_forceDisconnectOrder_isStableWithinEachGroup() {
        let rows = [
            connection(.workspace, title: "mirror-a"),
            connection(.pane, title: "pane-a"),
            connection(.workspace, title: "mirror-b"),
            connection(.pane, title: "pane-b"),
        ]

        let ordered = RemoteHostStore.forceDisconnectOrder(rows)

        XCTAssertEqual(ordered.map(\.targetTitle),
                       ["mirror-a", "mirror-b", "pane-a", "pane-b"])
    }

    func test_forceDisconnectOrder_handlesEmptyAndPaneOnlyInput() {
        XCTAssertTrue(RemoteHostStore.forceDisconnectOrder([]).isEmpty)

        let panesOnly = [
            connection(.pane, title: "pane-1"),
            connection(.pane, title: "pane-2"),
        ]
        XCTAssertEqual(
            RemoteHostStore.forceDisconnectOrder(panesOnly).map(\.targetTitle),
            ["pane-1", "pane-2"]
        )
    }

}

/// The leftover-shell sweep: what it counts, and what it reports when part
/// of the batch refuses to close.
final class PeerShellSweepTests: XCTestCase {

    private func ids(_ n: Int) -> Set<Data> {
        Set((0..<n).map { Data([UInt8($0)]) })
    }

    private struct Refused: Error {}

    @MainActor
    func test_every_target_closed_is_counted() async throws {
        var seen: [Data] = []
        let closed = try await TeamOrchestrator.sweepClose(
            targets: ids(5),
            send: { _ in },
            onClosed: { seen.append($0) }
        )
        XCTAssertEqual(closed, 5)
        XCTAssertEqual(seen.count, 5, "the completion runs once per closed shell, not per target")
    }

    /// One refusal must not strand the shells behind it — the whole point of
    /// the sweep. Before this, the first failure aborted the batch.
    @MainActor
    func test_one_refusal_does_not_strand_the_rest() async throws {
        let targets = ids(6)
        let doomed = targets.sorted { $0.lexicographicallyPrecedes($1) }[2]
        var attempted = 0
        var closedIDs: [Data] = []

        do {
            _ = try await TeamOrchestrator.sweepClose(
                targets: targets,
                send: { id in
                    attempted += 1
                    if id == doomed { throw Refused() }
                },
                onClosed: { closedIDs.append($0) }
            )
            XCTFail("a refusal must surface as an error")
        } catch let error as TeamOrchestrator.RemoteAgentError {
            guard case .partialShellClose(let closed, let failed, _) = error else {
                return XCTFail("expected partialShellClose, got \(error)")
            }
            XCTAssertEqual(closed, 5)
            XCTAssertEqual(failed, 1)
            XCTAssertEqual(closed + failed, targets.count, "every target is accounted for")
        }

        XCTAssertEqual(attempted, 6, "the sweep must not stop at the failure")
        XCTAssertFalse(closedIDs.contains(doomed), "a refused shell must not be marked closed")
    }

    /// "Nothing closed" and "most of them did" have to be distinguishable —
    /// the caller shows the count to the user.
    @MainActor
    func test_a_total_failure_reports_zero_closed() async throws {
        do {
            _ = try await TeamOrchestrator.sweepClose(
                targets: ids(4),
                send: { _ in throw Refused() }
            )
            XCTFail("expected an error")
        } catch let error as TeamOrchestrator.RemoteAgentError {
            guard case .partialShellClose(let closed, let failed, _) = error else {
                return XCTFail("expected partialShellClose, got \(error)")
            }
            XCTAssertEqual(closed, 0)
            XCTAssertEqual(failed, 4)
        }
    }

    /// Only the first failure is reported. A dozen identical refusals should
    /// not bury the one reason the user needs to read.
    @MainActor
    func test_the_first_failure_is_the_one_reported() async throws {
        struct First: Error {}
        struct Later: Error {}
        var call = 0
        do {
            _ = try await TeamOrchestrator.sweepClose(
                targets: ids(3),
                send: { _ in
                    call += 1
                    throw call == 1 ? First() : Later()
                }
            )
            XCTFail("expected an error")
        } catch let error as TeamOrchestrator.RemoteAgentError {
            guard case .partialShellClose(_, _, let reason) = error else {
                return XCTFail("expected partialShellClose, got \(error)")
            }
            XCTAssertTrue(reason.contains("First"), "got \(reason)")
        }
    }

    /// An empty batch is a no-op, not an error. `closePeerShells` reaches this
    /// when every selected shell turned out to be protected.
    @MainActor
    func test_an_empty_sweep_closes_nothing_and_does_not_throw() async throws {
        var sendCalled = false
        let closed = try await TeamOrchestrator.sweepClose(
            targets: [],
            send: { _ in sendCalled = true }
        )
        XCTAssertEqual(closed, 0)
        XCTAssertFalse(sendCalled)
    }

    func test_forceBypassesProtectionOnlyWhenExplicitlyEnabled() {
        let selected = ids(3)
        let protected = Set([Data([0x01])])
        XCTAssertEqual(
            TeamOrchestrator.peerShellTargets(
                selected: selected, protected: protected, force: false
            ),
            selected.subtracting(protected)
        )
        XCTAssertEqual(
            TeamOrchestrator.peerShellTargets(
                selected: selected, protected: protected, force: true
            ),
            selected
        )
    }

    func test_saturated_sweep_keeps_borrowing_after_first_dial_failure() {
        XCTAssertEqual(TeamOrchestrator.peerShellTerminateRoute(
            hasOpenedSession: false, dialFailed: false, hasBorrowedSession: true
        ), .dial)
        for _ in 0..<7 {
            XCTAssertEqual(TeamOrchestrator.peerShellTerminateRoute(
                hasOpenedSession: false, dialFailed: true, hasBorrowedSession: true
            ), .borrowed)
        }
        XCTAssertEqual(TeamOrchestrator.peerShellTerminateRoute(
            hasOpenedSession: false, dialFailed: true, hasBorrowedSession: false
        ), .unavailable)
    }

    @MainActor
    func test_force_uses_authoritative_termination_for_the_last_pane() async throws {
        var closeSent = false
        var confirmationRead = false
        let authoritative = try await TeamOrchestrator.closePeerShellConfirmed(
            surfaceID: Data(repeating: 0x41, count: 16),
            force: true,
            terminate: { .terminated },
            closePane: { closeSent = true },
            confirmRemoved: { confirmationRead = true; return false }
        )
        XCTAssertTrue(authoritative)
        XCTAssertFalse(closeSent)
        XCTAssertFalse(confirmationRead)
    }

    @MainActor
    func test_force_authoritative_notFound_is_idempotent_success() async throws {
        var closeSent = false
        var confirmationRead = false
        let authoritative = try await TeamOrchestrator.closePeerShellConfirmed(
            surfaceID: Data(repeating: 0x42, count: 16),
            force: true,
            terminate: { .notFound },
            closePane: { closeSent = true },
            confirmRemoved: { confirmationRead = true; return false }
        )
        XCTAssertTrue(authoritative)
        XCTAssertFalse(closeSent)
        XCTAssertFalse(confirmationRead)
    }

    @MainActor
    func test_older_host_close_with_roster_confirmation_is_cache_safe_success() async throws {
        var closeSent = false
        var confirmationRead = false
        let confirmed = try await TeamOrchestrator.closePeerShellConfirmed(
            surfaceID: Data(repeating: 0x45, count: 16),
            force: true,
            terminate: { throw PeerSessionError.capabilityNotNegotiated("surface.terminate.v1") },
            closePane: { closeSent = true },
            confirmRemoved: { confirmationRead = true; return true }
        )
        XCTAssertTrue(confirmed)
        XCTAssertTrue(closeSent)
        XCTAssertTrue(confirmationRead)
    }

    @MainActor
    func test_force_failed_termination_still_requires_roster_confirmation() async throws {
        var closeSent = false
        var confirmationRead = false
        do {
            _ = try await TeamOrchestrator.closePeerShellConfirmed(
                surfaceID: Data(repeating: 0x44, count: 16),
                force: true,
                terminate: { .failed },
                closePane: { closeSent = true },
                confirmRemoved: { confirmationRead = true; return false }
            )
            XCTFail("borrowed termination must not count before roster confirmation")
        } catch {
            XCTAssertTrue(closeSent)
            XCTAssertTrue(confirmationRead)
        }
    }

    @MainActor
    func test_silent_close_noop_is_not_counted_as_cleanup_success() async throws {
        do {
            _ = try await TeamOrchestrator.sweepClose(
                targets: [Data(repeating: 0x43, count: 16)],
                send: { surfaceID in
                    _ = try await TeamOrchestrator.closePeerShellConfirmed(
                        surfaceID: surfaceID,
                        force: false,
                        terminate: { .notFound },
                        closePane: {},
                        confirmRemoved: { false }
                    )
                }
            )
            XCTFail("an unconfirmed close must not be reported as deleted")
        } catch let error as TeamOrchestrator.RemoteAgentError {
            guard case .partialShellClose(let closed, let failed, _) = error else {
                return XCTFail("expected partialShellClose, got \(error)")
            }
            XCTAssertEqual(closed, 0)
            XCTAssertEqual(failed, 1)
        }
    }

    func test_authoritative_absence_removes_exact_rows_and_recomputes_counts() {
        func pane(_ id: UInt8, tabs: Int, busy: Bool) -> RemotePaneSummary {
            RemotePaneSummary(
                id: Data([id]), surfaceIDs: [Data([id])], title: "pane-\(id)",
                workingDirectoryPath: "/tmp", workingDirectoryName: "tmp",
                projectRootPath: nil, tabCount: tabs, columns: 80, rows: 24,
                isBusy: busy
            )
        }
        func workspace(_ id: UInt8, panes: [RemotePaneSummary]) -> WorkspaceSummary {
            WorkspaceSummary(
                id: Data([id]), title: "workspace-\(id)", hostSockPath: "/tmp/peer.sock",
                windowID: Data(), windowTitle: "", isDefault: false,
                paneCount: panes.count,
                surfaceCount: panes.reduce(0) { $0 + $1.tabCount },
                busyCount: panes.count(where: \.isBusy), panes: panes
            )
        }
        let multiTab = pane(1, tabs: 2, busy: true)
        let survivor = pane(2, tabs: 3, busy: false)
        let removed = pane(3, tabs: 1, busy: true)

        let result = RemoteHostStore.removingPeerShells(
            [multiTab.id, removed.id],
            from: [
                workspace(10, panes: [multiTab, survivor]),
                workspace(11, panes: [removed]),
            ]
        )

        XCTAssertEqual(
            result[0].panes.map(\.id), [multiTab.id, survivor.id],
            "an active tab disappearing must not hide its live sibling tabs"
        )
        XCTAssertEqual(result[0].paneCount, 2)
        XCTAssertEqual(result[0].surfaceCount, 5)
        XCTAssertEqual(result[0].busyCount, 1)
        XCTAssertTrue(result[1].panes.isEmpty)
        XCTAssertEqual(result[1].paneCount, 0)
        XCTAssertEqual(result[1].surfaceCount, 0)
        XCTAssertEqual(result[1].busyCount, 0)
        XCTAssertEqual(result[1].id, Data([11]), "empty named workspace must be preserved")
    }

    @MainActor
    func test_newer_live_mirror_roster_invalidates_cleanup_checkpoint() throws {
        let store = RemoteHostStore.shared
        let hostID = "cleanup-generation-\(UUID().uuidString)"
        let sockPath = "/tmp/cleanup-generation.sock"
        let surfaceID = Data(repeating: 0x51, count: 16)
        var pane = Termmesh_Peer_V1_WorkspacePane()
        pane.surfaceID = surfaceID
        pane.title = "newer"
        pane.tabs = []
        var layout = Termmesh_Peer_V1_WorkspaceLayout()
        layout.pane = pane
        let summaryPane = RemotePaneSummary(
            id: surfaceID, surfaceIDs: [surfaceID], title: "old", workingDirectoryPath: "/tmp",
            workingDirectoryName: "tmp", projectRootPath: nil, tabCount: 1,
            columns: 80, rows: 24, isBusy: false
        )
        let workspaceID = Data(repeating: 0x52, count: 16)
        let workspace = WorkspaceSummary(
            id: workspaceID, title: "workspace", hostSockPath: sockPath,
            windowID: Data(), windowTitle: "", isDefault: false,
            paneCount: 1, surfaceCount: 1, busyCount: 0, panes: [summaryPane]
        )
        store.installPeerShellCleanupCacheForTesting(
            hostID: hostID, sockPath: sockPath, workspaces: [workspace]
        )
        defer { store.removePeerShellCleanupCacheForTesting(hostID: hostID) }
        let checkpoint = try XCTUnwrap(store.peerShellCleanupCheckpoint(
            hostID: hostID, expectedSockPath: sockPath
        ))

        store.recordLiveMirrorLayout(
            layout, hostKey: store.hosts[hostID]!.paneHostSpec.hostKey,
            workspaceIDs: [workspaceID]
        )

        XCTAssertFalse(store.removeAuthoritativelyAbsentPeerShells(
            [surfaceID], checkpoint: checkpoint
        ))
        XCTAssertEqual(store.hosts[hostID]?.workspaces[0].panes.first?.title, "newer")
    }

    @MainActor
    func test_forceCloseRemovesLocalViewerBeforeRemoteTermination() throws {
        let workspace = Workspace(title: "force-close-viewer")
        let panelID = try XCTUnwrap(workspace.focusedPanelId)
        let surfaceID = Data(repeating: 0x71, count: 16)
        workspace.debugProjectLayoutSurfaceIDs[panelID] = surfaceID

        XCTAssertEqual(TeamOrchestrator.closePeerSurfaceViewers(
            surfaceIDs: [surfaceID], workspaces: [workspace]
        ), 1)
        XCTAssertNil(workspace.panels[panelID])
    }

    func test_forceConfirmationCountsOnlyProtectedSelection() {
        let protected = TeamOrchestrator.PeerShellCleanupItem(
            id: Data([0x01]), title: "busy", workingDirectory: "/tmp",
            isBusy: true, state: .unclaimed
        )
        let safe = TeamOrchestrator.PeerShellCleanupItem(
            id: Data([0x02]), title: "orphan", workingDirectory: "/tmp",
            isBusy: false, state: .managedOrphan
        )
        XCTAssertEqual(TeamOrchestrator.protectedPeerShellCount(
            items: [protected, safe], selection: [protected.id, safe.id]
        ), 1)
    }
}

/// Project deletion must respect the host's last-pane invariant: a dedicated
/// workspace owns its terminal panes, while native agent surfaces sit outside
/// that tree and keep their explicit termination path.
final class ProjectRemoteSurfaceDeletionTests: XCTestCase {

    func test_dedicated_workspace_deletes_terminal_surface_with_workspace() {
        XCTAssertFalse(
            TeamOrchestrator.shouldDeleteRemoteSurfaceIndividually(
                isAgent: false,
                belongsToOwnedWorkspace: true
            )
        )
    }

    func test_peer_owned_agent_is_terminated_even_with_dedicated_workspace() {
        XCTAssertTrue(
            TeamOrchestrator.shouldDeleteRemoteSurfaceIndividually(
                isAgent: true,
                belongsToOwnedWorkspace: true
            )
        )
    }

    func test_terminal_surface_without_owned_workspace_keeps_close_path() {
        XCTAssertTrue(
            TeamOrchestrator.shouldDeleteRemoteSurfaceIndividually(
                isAgent: false,
                belongsToOwnedWorkspace: false
            )
        )
    }

    func test_workspace_ownership_includes_active_and_inactive_tabs_only() {
        let active = Data(repeating: 0x11, count: 16)
        let inactive = Data(repeating: 0x22, count: 16)
        let generic = Data(repeating: 0x33, count: 16)
        var activeTab = Termmesh_Peer_V1_PaneTab()
        activeTab.surfaceID = active
        var inactiveTab = Termmesh_Peer_V1_PaneTab()
        inactiveTab.surfaceID = inactive
        var pane = Termmesh_Peer_V1_WorkspacePane()
        pane.surfaceID = active
        pane.tabs = [activeTab, inactiveTab]
        var layout = Termmesh_Peer_V1_WorkspaceLayout()
        layout.pane = pane

        let owned = peerSurfaceIDs(layout)
        XCTAssertEqual(owned, [active, inactive])
        XCTAssertFalse(owned.contains(generic))
        XCTAssertTrue(
            TeamOrchestrator.shouldDeleteRemoteSurfaceIndividually(
                isAgent: false,
                belongsToOwnedWorkspace: owned.contains(generic)
            )
        )
        XCTAssertFalse(
            TeamOrchestrator.shouldDeleteRemoteSurfaceIndividually(
                isAgent: false,
                belongsToOwnedWorkspace: owned.contains(inactive)
            )
        )
    }

    private func rosterWorkspace(
        id: UInt8, title: String, surface: Data?
    ) -> Termmesh_Peer_V1_Workspace {
        var workspace = Termmesh_Peer_V1_Workspace()
        workspace.workspaceID = Data(repeating: id, count: 16)
        workspace.title = title
        if let surface {
            var pane = Termmesh_Peer_V1_WorkspacePane()
            pane.surfaceID = surface
            var layout = Termmesh_Peer_V1_WorkspaceLayout()
            layout.pane = pane
            workspace.layout = layout
        }
        return workspace
    }

    /// The adopted-viewer delete path: the manifest carries no workspace id,
    /// so deletion re-derives the dedicated workspace from the roster. A
    /// workspace qualifies only with BOTH the project title and one of the
    /// project's known surfaces — either alone deleted the wrong workspace
    /// (a recreated team's stale twin) or none at all (the observed leak:
    /// the daemon-owned leader survived every delete from an adopting viewer).
    func test_dedicated_workspace_resolves_by_title_and_known_surface() {
        let leader = Data(repeating: 0x0A, count: 16)
        let title = TeamOrchestrator.remoteProjectWorkspaceTitle(teamName: "demo")
        let stale = rosterWorkspace(
            id: 1, title: title, surface: Data(repeating: 0x0B, count: 16)
        )
        let dedicated = rosterWorkspace(id: 2, title: title, surface: leader)
        let unrelated = rosterWorkspace(id: 3, title: "notes", surface: leader)

        XCTAssertEqual(
            TeamOrchestrator.resolveDedicatedProjectWorkspaceID(
                workspaces: [unrelated, stale, dedicated],
                teamName: "demo",
                knownSurfaceIDs: [leader]
            ),
            dedicated.workspaceID,
            "the same-title stale twin and the same-surface unrelated workspace both lose"
        )
    }

    func test_dedicated_workspace_resolution_refuses_guesses() {
        let leader = Data(repeating: 0x0A, count: 16)
        let titled = rosterWorkspace(
            id: 1,
            title: TeamOrchestrator.remoteProjectWorkspaceTitle(teamName: "demo"),
            surface: nil
        )
        XCTAssertNil(
            TeamOrchestrator.resolveDedicatedProjectWorkspaceID(
                workspaces: [titled], teamName: "demo", knownSurfaceIDs: [leader]
            ),
            "a layout-less title match is not ownership"
        )
        XCTAssertNil(
            TeamOrchestrator.resolveDedicatedProjectWorkspaceID(
                workspaces: [titled], teamName: "demo", knownSurfaceIDs: []
            ),
            "with no known surfaces nothing can prove ownership"
        )
    }

    func test_layoutless_existing_workspaceStillDeletesThroughLifecycle() {
        let workspaceID = Data(repeating: 0x33, count: 16)
        let workspace = rosterWorkspace(id: 0x33, title: "project:demo", surface: nil)

        XCTAssertEqual(
            TeamOrchestrator.remoteWorkspaceSurfaceIDs(
                workspaces: [workspace], workspaceID: workspaceID
            ),
            [],
            "an existing layout-less workspace continues to DeleteWorkspace"
        )
        XCTAssertNil(
            TeamOrchestrator.remoteWorkspaceSurfaceIDs(
                workspaces: [], workspaceID: workspaceID
            ),
            "a missing workspace is distinct from an empty one"
        )
    }

    /// A daemon reclaims the workspace of a Project whose manifest is gone
    /// when it starts. A delete retried after that used to fail on the
    /// workspace it could no longer find, with nothing able to bring it back.
    func test_workspace_the_roster_no_longer_lists_is_already_removed() {
        let workspaceID = Data(repeating: 0x33, count: 16)
        let leader = Data(repeating: 0x0A, count: 16)
        let other = rosterWorkspace(id: 0x44, title: "notes", surface: leader)

        XCTAssertEqual(
            TeamOrchestrator.inspectRemoteWorkspace(
                workspaces: [other], workspaceID: workspaceID
            ),
            .alreadyRemoved
        )
        XCTAssertEqual(
            TeamOrchestrator.inspectRemoteWorkspace(
                workspaces: [], workspaceID: workspaceID
            ),
            .unknown,
            "a host always lists a workspace, so an empty roster proves nothing"
        )
    }

    func test_workspace_the_roster_lists_is_inspected_for_its_surfaces() {
        let workspaceID = Data(repeating: 0x33, count: 16)
        let leader = Data(repeating: 0x0A, count: 16)

        XCTAssertEqual(
            TeamOrchestrator.inspectRemoteWorkspace(
                workspaces: [rosterWorkspace(id: 0x33, title: "project:demo", surface: leader)],
                workspaceID: workspaceID
            ),
            .present(surfaceIDs: [leader])
        )
        XCTAssertEqual(
            TeamOrchestrator.inspectRemoteWorkspace(
                workspaces: [rosterWorkspace(id: 0x33, title: "project:demo", surface: nil)],
                workspaceID: workspaceID
            ),
            .present(surfaceIDs: []),
            "a workspace that shed its panes still goes through DeleteWorkspace"
        )
    }
}

/// Invariant harness over the peer-agent cleanup submachine — the first
/// class-level defense against the "distributed lifecycle state drifts from
/// reality" defect family, whose members were previously found one incident
/// at a time (tombstone enrichment race, wrong-owner notFound spends,
/// delete-time leaks).
///
/// Instead of pinning one reproduced interleaving, seeded runs drive random
/// interleavings of enqueue / mid-flight enrichment / retry passes / host
/// route movement against a model host, then assert the invariants that must
/// hold for EVERY ordering:
///
///  I-spend: a record that ever learned its true owning endpoint is never
///           spent by a wrong-endpoint "success" (a moved route's notFound is
///           indistinguishable from confirmation by protocol, so the ONLY
///           defense is the record) — its process must be dead once the store
///           lets go of it.
///  I-drain: once the route heals, every remaining record is spent and every
///           modeled process is dead — no immortal tombstone, no orphan.
///
/// A failing seed replays deterministically; put the seed in the failure
/// message of any new assertion added here.
final class PeerCleanupLifecycleInvariantTests: XCTestCase {

    /// Deterministic LCG so a failing scenario replays by seed alone.
    private struct SeededRNG: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }

    @MainActor
    func test_everySeededInterleavingKeepsOwnerAwareTombstonesUntilTheProcessIsDead() async {
        for seed in UInt64(1)...50 {
            await runScenario(seed: seed)
        }
    }

    @MainActor
    private func runScenario(seed: UInt64) async {
        var rng = SeededRNG(state: seed)
        let suiteName = "LifecycleInv-\(seed)-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("seed \(seed): could not create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let hostKey = "ssh:model-host"
        let trueOwner = "/run/model/true-owner.sock"
        let wrongRoute = "/run/model/moved-route.sock"
        // The host's CURRENT route starts on the moved endpoint — the exact
        // condition that makes nil-owner fallback resolution dangerous.
        var currentRoute = wrongRoute

        var alive = Set<Data>()       // processes running on the model host
        var ownerKnown = Set<Data>()  // surfaces whose record carried the true owner

        let store = PendingPeerAgentSurfaceCleanupStore(
            defaults: defaults,
            observeNotifications: false,
            automaticRetryDelay: 3600,
            hostSockPathProvider: { _ in nil },
            terminator: { _, _, _, _ in false }
        )

        let surfaceCount = Int(rng.next() % 4) + 2
        let surfaces = (0..<surfaceCount).map { Data(repeating: UInt8($0 + 1), count: 16) }
        for surface in surfaces {
            alive.insert(surface)
            if rng.next() % 2 == 0 {
                // Recorded with the owner already known (post-ensure detach).
                store.enqueue(
                    hostKey: hostKey, surfaceID: surface,
                    owningRemoteSockPath: trueOwner
                )
                ownerKnown.insert(surface)
            } else {
                // Legacy shape: recorded before anyone knew the endpoint.
                store.enqueue(hostKey: hostKey, surfaceID: surface)
            }
        }

        // Model terminate semantics, inlined in each pass below: resolution
        // prefers the recorded owner, else the host's current route. Reaching
        // the true owner kills the process. Reaching anything else returns
        // notFound — which the wire contract defines as SUCCESS. Both answers
        // are `true`; that lie is the hazard the invariants guard.
        let passes = Int(rng.next() % 4) + 3
        for pass in 0..<passes {
            // The route heals partway through the scenario.
            if pass == passes - 2 { currentRoute = trueOwner }
            var enrichBudget = Int(rng.next() % 2) + (pass == 0 ? 1 : 0)
            var localRNG = SeededRNG(state: rng.next())
            await store.retryPending(
                hostSockPath: { _ in "/tmp/model-serving.sock" },
                terminate: { _, _, surfaceID, owner in
                    // Mid-flight enrichment: while THIS terminate is awaited,
                    // another caller learns the owner of a random pending
                    // record and enqueues it — the exact window of the race.
                    if enrichBudget > 0, localRNG.next() % 2 == 0 {
                        enrichBudget -= 1
                        let pending = store.pendingRecords
                        if !pending.isEmpty {
                            let pick = pending[Int(localRNG.next() % UInt64(pending.count))]
                            if let pickID = pick.surfaceID {
                                store.enqueue(
                                    hostKey: hostKey, surfaceID: pickID,
                                    owningRemoteSockPath: trueOwner
                                )
                                ownerKnown.insert(pickID)
                            }
                        }
                    }
                    let resolved = owner ?? currentRoute
                    if resolved == trueOwner {
                        alive.remove(surfaceID)
                    }
                    return true  // notFound and terminated are both "true"
                }
            )

            // I-spend: any record the store has let go of, whose owner was
            // ever known, must correspond to a dead process. A wrong-endpoint
            // success spending an owner-aware record shows up here.
            let stillRecorded = Set(store.pendingRecords.compactMap(\.surfaceID))
            for surface in ownerKnown where !stillRecorded.contains(surface) {
                XCTAssertFalse(
                    alive.contains(surface),
                    "seed \(seed) pass \(pass): an owner-aware tombstone was spent while its process still runs"
                )
            }
        }

        // I-drain: with the route healed, one more pass must spend everything
        // that remains and leave no modeled process behind.
        await store.retryPending(
            hostSockPath: { _ in "/tmp/model-serving.sock" },
            terminate: { _, _, surfaceID, owner in
                let resolved = owner ?? currentRoute
                if resolved == trueOwner { alive.remove(surfaceID) }
                return true
            }
        )
        XCTAssertTrue(
            store.pendingRecords.isEmpty,
            "seed \(seed): an immortal tombstone survived a healed route: \(store.pendingRecords)"
        )
        // Scoped to owner-aware surfaces on purpose. A legacy record that
        // never learned its endpoint has no defense against a moved route's
        // notFound lie — the wire contract makes the two answers identical,
        // which is WHY the owner field exists. The harness encodes the
        // contract's guarantee, not a utopia the protocol cannot deliver:
        // every surface whose record ever carried the true owner must be
        // dead once the store drains.
        XCTAssertTrue(
            alive.intersection(ownerKnown).isEmpty,
            "seed \(seed): owner-aware processes survived the drain: \(alive.intersection(ownerKnown).count)"
        )
    }
}

/// One PTY, two windows onto it — the size arbitration between a local pane
/// and an attached remote viewer.
final class RemoteViewerSizeArbitrationTests: XCTestCase {

    func test_shrunk_indicator_shows_only_while_a_viewer_size_is_smaller_on_screen() {
        func shrunk(_ local: (w: UInt32, h: UInt32)?, _ remote: (w: UInt32, h: UInt32)?,
                    _ applied: (w: UInt32, h: UInt32), _ onScreen: Bool) -> Bool {
            TerminalSurface.isShrunkForRemoteViewer(
                local: local, remote: remote, applied: applied, localOnScreen: onScreen
            )
        }
        XCTAssertTrue(shrunk((1200, 800), (900, 800), (900, 800), true))
        XCTAssertTrue(shrunk((1200, 800), (1200, 600), (1200, 600), true))
        XCTAssertFalse(shrunk((1200, 800), (900, 800), (1200, 800), true), "this window owns the grid")
        XCTAssertFalse(shrunk((1200, 800), nil, (1200, 800), true), "no viewer attached")
        XCTAssertFalse(shrunk((1200, 800), (900, 800), (900, 800), false), "nobody is looking here")
        XCTAssertFalse(shrunk(nil, (900, 800), (900, 800), true))
    }

    func test_size_owner_names_the_side_resolvePixelSize_picks() {
        func owner(_ local: Bool, _ remote: Bool, _ onScreen: Bool, _ typed: Bool?) -> SharedPTYSizeOwner? {
            TerminalSurface.sharedSizeOwner(
                hasLocalSize: local, hasRemoteSize: remote,
                localOnScreen: onScreen, remoteTypedLast: typed
            )
        }
        XCTAssertNil(owner(true, false, true, nil))
        XCTAssertEqual(owner(true, true, true, nil), .smallest)
        XCTAssertEqual(owner(true, true, true, false), .local)
        XCTAssertEqual(owner(true, true, true, true), .remote)
        XCTAssertEqual(owner(true, true, false, false), .remote)
        XCTAssertEqual(owner(false, true, true, false), .remote)
    }

    /// While both are on screen the smaller wins, so neither has to render a
    /// line wrapped for a width it does not have.
    ///
    /// The loser of this arbitration does not merely look wrong: its shell
    /// wraps at a column that is no longer the edge and keeps a cursor the
    /// screen does not show there, which is where the next keystroke lands.
    /// Margin, by contrast, loses nothing.
    /// The smallest-grid rule keeps the min even after either side typed, so
    /// a full-screen program fits in both windows.
    func test_smallest_rule_keeps_the_min_whoever_typed() {
        for typedLast in [Bool?.some(true), .some(false), .none] {
            let size = TerminalSurface.resolvePixelSize(
                local: (w: 1200, h: 800),
                remote: (w: 900, h: 1000),
                localOnScreen: true,
                remoteTypedLast: typedLast,
                smallestRule: true,
                fallback: (w: 0, h: 0)
            )
            XCTAssertEqual(size.w, 900)
            XCTAssertEqual(size.h, 800)
            XCTAssertEqual(
                TerminalSurface.sharedSizeOwner(
                    hasLocalSize: true, hasRemoteSize: true, localOnScreen: true,
                    remoteTypedLast: typedLast, smallestRule: true
                ),
                .smallest
            )
        }
    }

    /// Nobody reads a hidden local pane, so the rule has nothing to protect.
    func test_smallest_rule_still_yields_to_the_viewer_when_the_local_pane_is_hidden() {
        let size = TerminalSurface.resolvePixelSize(
            local: (w: 400, h: 300),
            remote: (w: 900, h: 1000),
            localOnScreen: false,
            remoteTypedLast: false,
            smallestRule: true,
            fallback: (w: 0, h: 0)
        )
        XCTAssertEqual(size.w, 900)
        XCTAssertEqual(size.h, 1000)
    }

    func test_shared_size_rule_defaults_to_the_most_recent_viewer() throws {
        let suite = "SharedSizeRuleDefault.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(PeerFederationSettings.sharedSizeRule(defaults: defaults), .latestViewer)
        defaults.set("bogus", forKey: PeerFederationSettings.sharedSizeRuleKey)
        XCTAssertEqual(PeerFederationSettings.sharedSizeRule(defaults: defaults), .latestViewer)
        defaults.set(PeerSharedSizeRule.smallest.rawValue, forKey: PeerFederationSettings.sharedSizeRuleKey)
        XCTAssertEqual(PeerFederationSettings.sharedSizeRule(defaults: defaults), .smallest)
    }

    func test_both_on_screen_takes_the_smaller_of_the_two() {
        let size = TerminalSurface.resolvePixelSize(
            local: (w: 1200, h: 800),
            remote: (w: 900, h: 1000),
            localOnScreen: true,
            remoteTypedLast: nil,
            fallback: (w: 0, h: 0)
        )
        XCTAssertEqual(size.w, 900, "the narrower width wins")
        XCTAssertEqual(size.h, 800, "each dimension is decided on its own")
    }

    /// A pane parked in an unselected workspace has nobody reading it, so
    /// there is no one to accommodate and the viewer gets what it asked for.
    func test_a_hidden_local_pane_yields_entirely_to_the_viewer() {
        let size = TerminalSurface.resolvePixelSize(
            local: (w: 400, h: 300),
            remote: (w: 1600, h: 1200),
            localOnScreen: false,
            remoteTypedLast: nil,
            fallback: (w: 0, h: 0)
        )
        XCTAssertEqual(size.w, 1600)
        XCTAssertEqual(size.h, 1200)
    }

    /// With no viewer attached the local pane is unconstrained — the previous
    /// arbitration must not linger and keep it small.
    func test_without_a_viewer_the_local_size_stands() {
        let size = TerminalSurface.resolvePixelSize(
            local: (w: 1200, h: 800),
            remote: nil,
            localOnScreen: true,
            remoteTypedLast: nil,
            fallback: (w: 10, h: 10)
        )
        XCTAssertEqual(size.w, 1200)
        XCTAssertEqual(size.h, 800)
    }

    /// A viewer can attach before the local pane has ever been laid out; its
    /// size is the only real answer available then.
    func test_a_viewer_arriving_before_any_local_layout_is_used_as_is() {
        let size = TerminalSurface.resolvePixelSize(
            local: nil,
            remote: (w: 640, h: 480),
            localOnScreen: true,
            remoteTypedLast: nil,
            fallback: (w: 10, h: 10)
        )
        XCTAssertEqual(size.w, 640)
        XCTAssertEqual(size.h, 480)
    }

    /// The bug this rule exists for: a viewer maximized to full screen stayed
    /// pinned to the host pane's width, because asking for more room is what
    /// re-loses the min. Typing in the viewer is what breaks the deadlock.
    func test_a_typing_viewer_takes_the_grid_from_a_smaller_host_pane() {
        let size = TerminalSurface.resolvePixelSize(
            local: (w: 600, h: 400),
            remote: (w: 2400, h: 1400),
            localOnScreen: true,
            remoteTypedLast: true,
            fallback: (w: 0, h: 0)
        )
        XCTAssertEqual(size.w, 2400, "the viewer being typed into is the one being read")
        XCTAssertEqual(size.h, 1400)
    }

    /// And the same in reverse, so a viewer left open on another machine
    /// cannot hold the pane somebody is actually working in at its size.
    func test_a_typing_local_pane_takes_the_grid_back_from_the_viewer() {
        let size = TerminalSurface.resolvePixelSize(
            local: (w: 2400, h: 1400),
            remote: (w: 600, h: 400),
            localOnScreen: true,
            remoteTypedLast: false,
            fallback: (w: 0, h: 0)
        )
        XCTAssertEqual(size.w, 2400)
        XCTAssertEqual(size.h, 1400)
    }

    /// A hidden local pane already yields entirely; who typed last must not
    /// resurrect it as a constraint.
    func test_a_hidden_local_pane_yields_even_when_it_typed_last() {
        let size = TerminalSurface.resolvePixelSize(
            local: (w: 400, h: 300),
            remote: (w: 1600, h: 1200),
            localOnScreen: false,
            remoteTypedLast: false,
            fallback: (w: 0, h: 0)
        )
        XCTAssertEqual(size.w, 1600)
        XCTAssertEqual(size.h, 1200)
    }

    /// With no viewer attached there is nothing to arbitrate, whatever the
    /// last keystroke was.
    func test_without_a_viewer_the_local_size_stands_regardless_of_the_typist() {
        let size = TerminalSurface.resolvePixelSize(
            local: (w: 1200, h: 800),
            remote: nil,
            localOnScreen: true,
            remoteTypedLast: true,
            fallback: (w: 10, h: 10)
        )
        XCTAssertEqual(size.w, 1200)
        XCTAssertEqual(size.h, 800)
    }

    /// A remote input preference was established while the host pane was not
    /// participating in size arbitration. Opening that workspace locally must
    /// return to the neutral shared-grid rule instead of stretching the host
    /// pane to the relay's stale dimensions. The stateful surface method is
    /// covered through the resolver inputs it establishes here.
    func test_showing_host_pane_after_remote_input_returns_to_shared_grid() {
        let preference = TerminalSurface.remoteTypistPreference(
            true,
            afterLocalVisibilityChangeTo: true
        )
        XCTAssertNil(preference, "showing the host invalidates a preference established while it was hidden")

        let staleRemotePreference = TerminalSurface.resolvePixelSize(
            local: (w: 1200, h: 800),
            remote: (w: 700, h: 1100),
            localOnScreen: false,
            remoteTypedLast: true,
            fallback: (w: 0, h: 0)
        )
        XCTAssertEqual(staleRemotePreference.w, 700)
        XCTAssertEqual(staleRemotePreference.h, 1100)

        let visibleSharedGrid = TerminalSurface.resolvePixelSize(
            local: (w: 1200, h: 800),
            remote: (w: 700, h: 1100),
            localOnScreen: true,
            remoteTypedLast: preference,
            fallback: (w: 0, h: 0)
        )
        XCTAssertEqual(visibleSharedGrid.w, 700)
        XCTAssertEqual(visibleSharedGrid.h, 800)
    }

    /// The reported case: somebody types in the host pane, visits another
    /// workspace and comes back while an unattended viewer stays attached.
    /// The record of their typing must survive the round trip, or the pane
    /// falls back to the viewer's smaller size.
    func test_showing_host_pane_keeps_local_input_preference() {
        let hidden = TerminalSurface.remoteTypistPreference(false, afterLocalVisibilityChangeTo: false)
        let shown = TerminalSurface.remoteTypistPreference(hidden, afterLocalVisibilityChangeTo: true)
        XCTAssertEqual(shown, false)

        let size = TerminalSurface.resolvePixelSize(
            local: (w: 2400, h: 1400),
            remote: (w: 600, h: 400),
            localOnScreen: true,
            remoteTypedLast: shown,
            fallback: (w: 0, h: 0)
        )
        XCTAssertEqual(size.w, 2400)
        XCTAssertEqual(size.h, 1400)
        XCTAssertNil(TerminalSurface.remoteTypistPreference(nil, afterLocalVisibilityChangeTo: true))
    }

    /// A viewer's reconnect detaches and attaches again. Neither side's
    /// record may be lost on the way, and a different viewer must not
    /// inherit the grid the one before it held.
    func test_viewer_reattach_keeps_the_record_only_for_the_same_viewer() {
        let studio = Data(repeating: 0xA1, count: 16)
        let laptop = Data(repeating: 0xB2, count: 16)
        func afterAttach(_ current: Bool?, _ viewer: Data, left: Data?) -> Bool? {
            TerminalSurface.remoteTypistPreference(
                current, whenViewerAttaches: viewer, afterViewerThatLeft: left
            )
        }
        XCTAssertEqual(afterAttach(false, studio, left: studio), false, "typed here before the reconnect")
        XCTAssertEqual(afterAttach(false, studio, left: nil), false, "typed here before the first attach")
        XCTAssertEqual(afterAttach(false, laptop, left: studio), false)
        XCTAssertEqual(afterAttach(true, studio, left: studio), true, "the viewer in use keeps the grid")
        XCTAssertNil(afterAttach(true, laptop, left: studio), "a new viewer has not been used yet")
        XCTAssertNil(afterAttach(true, studio, left: nil))
        XCTAssertNil(afterAttach(nil, studio, left: studio))
        XCTAssertNil(afterAttach(true, Data(), left: Data()), "a viewer without an ID cannot be recognised")
    }

    // MARK: Several views of one host pane

    private let sameMac = Data(repeating: 0xC3, count: 16)

    /// The reproduced case: one Mac shows the pane in a mirror (wide) and in
    /// a local workspace (narrow). Both carry that Mac's peer ID. The second
    /// resize used to replace the first, so the narrow view's size was lost.
    func test_two_views_from_one_mac_keep_separate_sizes() {
        var table = RemoteViewerSizeTable()
        let narrow = UUID(), wide = UUID()
        table.set(narrow, width: 590, height: 400, peerID: sameMac, name: "studio", prefersSmallest: false)
        table.set(wide, width: 1210, height: 400, peerID: sameMac, name: "studio", prefersSmallest: false)
        XCTAssertEqual(table.entries.count, 2)
        let unused = table.effectiveSize(smallestRule: false)
        XCTAssertEqual(unused?.w, 590, "no view used yet: the smaller one fits both")
        let smallest = table.effectiveSize(smallestRule: true)
        XCTAssertEqual(smallest?.w, 590, "the smallest-grid rule sees every view")
    }

    func test_the_view_used_last_takes_the_grid_and_hands_it_back() {
        var table = RemoteViewerSizeTable()
        let narrow = UUID(), wide = UUID()
        table.set(narrow, width: 590, height: 400, peerID: sameMac, name: nil, prefersSmallest: false)
        table.set(wide, width: 1210, height: 500, peerID: sameMac, name: nil, prefersSmallest: false)

        XCTAssertTrue(table.noteActivity(wide))
        XCTAssertEqual(table.effectiveSize(smallestRule: false)?.w, 1210)
        XCTAssertFalse(table.noteActivity(wide), "typing on in the view in use changes nothing")
        XCTAssertTrue(table.noteActivity(narrow))
        XCTAssertEqual(table.effectiveSize(smallestRule: false)?.w, 590)
        XCTAssertEqual(table.effectiveSize(smallestRule: true)?.h, 400, "the rule overrides who was used")
    }

    /// A resize from a view in use must not wipe its record of being used,
    /// or the next window drag would hand the grid back to the min.
    func test_a_resize_keeps_the_view_in_use() {
        var table = RemoteViewerSizeTable()
        let narrow = UUID(), wide = UUID()
        table.set(narrow, width: 590, height: 400, peerID: sameMac, name: nil, prefersSmallest: false)
        table.set(wide, width: 1210, height: 400, peerID: sameMac, name: nil, prefersSmallest: false)
        table.noteActivity(wide)
        table.set(wide, width: 1100, height: 400, peerID: sameMac, name: nil, prefersSmallest: false)
        XCTAssertEqual(table.effectiveSize(smallestRule: false)?.w, 1100)
    }

    /// One view leaving returns the grid to the views still attached, not to
    /// the size the departed one asked for.
    func test_a_view_that_leaves_stops_counting() {
        var table = RemoteViewerSizeTable()
        let narrow = UUID(), wide = UUID(), other = UUID()
        table.set(narrow, width: 590, height: 400, peerID: sameMac, name: "narrow", prefersSmallest: false)
        table.set(wide, width: 1210, height: 400, peerID: sameMac, name: "wide", prefersSmallest: false)
        table.set(other, width: 900, height: 400, peerID: sameMac, name: "other", prefersSmallest: true)
        table.noteActivity(wide)
        table.noteActivity(narrow)

        XCTAssertEqual(table.remove(narrow)?.width, 590)
        XCTAssertEqual(table.effectiveSize(smallestRule: false)?.w, 1210, "the view used before it stands again")
        XCTAssertEqual(table.ownerName, "wide")
        XCTAssertTrue(table.anyPrefersSmallest)

        table.remove(wide)
        XCTAssertEqual(table.effectiveSize(smallestRule: false)?.w, 900, "never used: falls back to the min")
        table.remove(other)
        XCTAssertNil(table.effectiveSize(smallestRule: false))
        XCTAssertFalse(table.anyPrefersSmallest)
        XCTAssertNil(table.remove(other), "a second detach of the same view is a no-op")
    }

    func test_activity_from_an_attach_without_a_size_is_ignored() {
        var table = RemoteViewerSizeTable()
        XCTAssertFalse(table.noteActivity(UUID()))
        XCTAssertNil(table.effectiveSize(smallestRule: false))
    }

    /// End to end with the local pane: two remote views, the host pane on
    /// screen and the smallest-grid rule on, gives the narrowest of all three.
    func test_smallest_rule_with_two_views_and_the_host_pane() {
        var table = RemoteViewerSizeTable()
        table.set(UUID(), width: 590, height: 400, peerID: sameMac, name: nil, prefersSmallest: false)
        table.set(UUID(), width: 1210, height: 400, peerID: sameMac, name: nil, prefersSmallest: false)
        let size = TerminalSurface.resolvePixelSize(
            local: (w: 1210, h: 380),
            remote: table.effectiveSize(smallestRule: true),
            localOnScreen: true,
            remoteTypedLast: true,
            smallestRule: true,
            fallback: (w: 0, h: 0)
        )
        XCTAssertEqual(size.w, 590)
        XCTAssertEqual(size.h, 380)
    }

    func test_indicator_reason_separates_the_rule_from_who_was_used_last() {
        XCTAssertEqual(RemoteSizeIndicator.reason(owner: .remote, smallestRule: false), .viewerUsedLast)
        XCTAssertEqual(RemoteSizeIndicator.reason(owner: .smallest, smallestRule: false), .unused)
        XCTAssertEqual(RemoteSizeIndicator.reason(owner: .smallest, smallestRule: true), .smallestRule)
        XCTAssertNil(RemoteSizeIndicator.reason(owner: .local, smallestRule: false))
        XCTAssertNil(RemoteSizeIndicator.reason(owner: nil, smallestRule: true))

        let held = RemoteSizeIndicator(viewerName: "studio", reason: .smallestRule)
        XCTAssertFalse(
            RemoteSizeIndicatorPill.label(for: held).contains("Click"),
            "clicking cannot change a size the rule holds"
        )
        XCTAssertNotEqual(held, RemoteSizeIndicator(viewerName: "studio", reason: .viewerUsedLast))
    }

    func test_hiding_host_pane_keeps_remote_input_preference() {
        XCTAssertEqual(
            TerminalSurface.remoteTypistPreference(
                true,
                afterLocalVisibilityChangeTo: false
            ),
            true
        )
    }
}

final class WorkspaceGeometryReconcilePolicyTests: XCTestCase {
    func test_geometry_only_reconcile_does_not_request_portal_reattach() {
        XCTAssertFalse(
            Workspace.coalescedViewReattachRequirement(
                pending: false,
                requested: false
            )
        )
    }

    func test_structural_reconcile_requests_portal_reattach() {
        XCTAssertTrue(
            Workspace.coalescedViewReattachRequirement(
                pending: false,
                requested: true
            )
        )
    }

    func test_structural_request_is_preserved_when_geometry_requests_coalesce() {
        XCTAssertTrue(
            Workspace.coalescedViewReattachRequirement(
                pending: true,
                requested: false
            )
        )
    }
}

// ── t14: callback (agent) delivery ───────────────────────────────────

/// Exercises `PeerRelaySession`'s `.callback` PtyData delivery: arrival-order
/// preservation on the live path (owned and shared), the resume-transition
/// gate's exactly-once contract riding the same delivery path, the
/// defensive GridSnapshot drop, and the absence of every relay-only fixture
/// (listener socket, secret, helper handshake).
///
/// Sessions are built through the internal initializer around a scripted
/// `PeerSession(read:write:)` — the factories all require a live
/// handshake/attach round trip that a unit test has no host for.
final class PeerRelaySessionCallbackDeliveryTests: XCTestCase {

    private struct TimedOut: Error {}

    /// Collects callback deliveries. The pump invokes `onPtyData` off the
    /// main actor, so a lock box rather than test-local state.
    private final class ChunkCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var chunks: [Data] = []

        func append(_ data: Data) {
            lock.lock()
            chunks.append(data)
            lock.unlock()
        }

        var all: [Data] {
            lock.lock()
            defer { lock.unlock() }
            return chunks
        }

        var count: Int { all.count }

        /// Every delivered byte, in delivery order — chunk boundaries may
        /// legally differ between live chunks and an abort-flush batch, so
        /// content assertions compare the joined stream.
        var joined: String {
            String(decoding: all.reduce(Data(), +), as: UTF8.self)
        }
    }

    /// Scripted inbound side of a `PeerSession`: `push` hands the session's
    /// read closure one already-encoded frame, `finish` makes the next read
    /// throw (the transport died).
    private actor FrameFeed {
        struct EndOfScript: Error {}

        private var pending: [Data] = []
        private var waiters: [CheckedContinuation<Data, Error>] = []
        private var finished = false

        func push(_ frame: Data) {
            if waiters.isEmpty {
                pending.append(frame)
            } else {
                waiters.removeFirst().resume(returning: frame)
            }
        }

        func finish() {
            finished = true
            let parked = waiters
            waiters = []
            for waiter in parked {
                waiter.resume(throwing: EndOfScript())
            }
        }

        func next() async throws -> Data {
            if !pending.isEmpty { return pending.removeFirst() }
            if finished { throw EndOfScript() }
            return try await withCheckedThrowingContinuation { waiters.append($0) }
        }
    }

    private func ptyDataFrame(surfaceID: Data, byteSeq: UInt64, payload: Data) -> Data {
        var pty = Termmesh_Peer_V1_PtyData()
        pty.surfaceID = surfaceID
        pty.byteSeq = byteSeq
        pty.payload = payload
        var envelope = Termmesh_Peer_V1_Envelope()
        envelope.ptyData = pty
        return try! encodeFrame(envelope)
    }

    private func gridSnapshotFrame(surfaceID: Data, ansi: Data) -> Data {
        var snapshot = Termmesh_Peer_V1_GridSnapshot()
        snapshot.surfaceID = surfaceID
        snapshot.byteSeq = 0
        snapshot.altScreen = false
        snapshot.ansi = ansi
        var envelope = Termmesh_Peer_V1_Envelope()
        envelope.gridSnapshot = snapshot
        return try! encodeFrame(envelope)
    }

    private func surfaceExitedFrame(
        surfaceID: Data,
        exitCode: Int32,
        signal: Int32,
        reason: String
    ) -> Data {
        var exited = Termmesh_Peer_V1_SurfaceExited()
        exited.surfaceID = surfaceID
        exited.exitCode = exitCode
        exited.signal = signal
        exited.reason = reason
        var envelope = Termmesh_Peer_V1_Envelope()
        envelope.surfaceExited = exited
        return try! encodeFrame(envelope)
    }

    private func errorFrame(code: UInt32, message: String) -> Data {
        var peerError = Termmesh_Peer_V1_Error()
        peerError.code = code
        peerError.message = message
        var envelope = Termmesh_Peer_V1_Envelope()
        envelope.error = peerError
        return try! encodeFrame(envelope)
    }

    /// `ownsSession: false` on purpose: a scripted stream end must end the
    /// pump, not start the owned-path reconnect loop dialing a host that
    /// does not exist.
    @MainActor
    private func makeCallbackSession(
        feed: FrameFeed,
        surfaceID: Data,
        ptyStream: AsyncStream<PeerPtyChunk>? = nil
    ) -> PeerRelaySession {
        let session = PeerSession(
            read: { try await feed.next() },
            write: { _ in }
        )
        return PeerRelaySession(
            hostSockPath: "/nonexistent/term-mesh-callback-test.sock",
            hostDisplayName: "callback-test",
            relaySockPath: "",
            relaySecret: "",
            surfaceID: surfaceID,
            remoteCols: 80,
            remoteRows: 24,
            session: session,
            transport: nil,
            ownsSession: false,
            ptyStream: ptyStream,
            onSharedDetach: nil,
            attachInitialSeq: 0,
            hostSupportsReplayRing: true,
            ptyDelivery: .callback
        )
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 5,
        _ message: String = "condition not met in time",
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        if condition() { return }
        XCTFail(message, file: file, line: line)
        throw TimedOut()
    }

    @MainActor
    private func receivedBytes(_ relay: PeerRelaySession) -> UInt64 {
        relay.ioSnapshot["bytes_received"] as? UInt64 ?? 0
    }

    /// Callback delivery feeds an agent session's decoder, not a terminal the
    /// host pinned colors on, so an appearance switch must not write into it.
    @MainActor
    func testAppearanceSwitchLeavesCallbackDeliveryUntouched() {
        let relay = makeCallbackSession(feed: FrameFeed(), surfaceID: Data(repeating: 0xB3, count: 16))
        let received = ChunkCollector()
        relay.onPtyData = { received.append($0) }

        PeerRelaySession.releaseHostPinnedColorsInAllSessions()

        XCTAssertEqual(received.all, [])
        withExtendedLifetime(relay) {}
    }

    // (a) + (c): live chunks reach the callback in arrival order, and none
    // of the relay-only setup exists to gate them.
    @MainActor
    func testCallbackDeliveryPreservesArrivalOrderWithoutARelayHelper() async throws {
        let surfaceID = Data(repeating: 0xA7, count: 16)
        let feed = FrameFeed()
        let relay = makeCallbackSession(feed: feed, surfaceID: surfaceID)
        let received = ChunkCollector()
        relay.onPtyData = { received.append($0) }

        // Relay-only setup must be inert: no socket path was allocated, no
        // listener is bound, and prepareListener neither throws (there is
        // no relay binary at "") nor binds anything.
        XCTAssertTrue(relay.relaySockPath.isEmpty)
        XCTAssertNoThrow(try relay.prepareListener())
        XCTAssertEqual(relay.listenerFileDescriptorForTesting, -1)

        // In relay mode start() would block in acceptRelay until a helper
        // dials in (and then time out). Callback mode must come up alone.
        try await relay.start()
        XCTAssertEqual(relay.listenerFileDescriptorForTesting, -1)

        var expected: [Data] = []
        var byteSeq: UInt64 = 0
        for index in 0..<50 {
            let payload = Data("{\"line\":\(index)}\n".utf8)
            expected.append(payload)
            await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: byteSeq, payload: payload))
            byteSeq += UInt64(payload.count)
        }

        try await waitUntil("expected 50 chunks, got \(received.count)") { received.count == 50 }
        XCTAssertEqual(received.all, expected, "chunks must arrive exactly once, in arrival order")

        await relay.stop()
        await feed.finish()
    }

    // Contract item: the callback owner must be swappable (the
    // recreated-AgentSession path). Chunks after a reassignment land on the
    // new consumer only.
    @MainActor
    func testCallbackOwnerSwapRedirectsSubsequentChunks() async throws {
        let surfaceID = Data(repeating: 0xA8, count: 16)
        let feed = FrameFeed()
        let relay = makeCallbackSession(feed: feed, surfaceID: surfaceID)
        let first = ChunkCollector()
        relay.onPtyData = { first.append($0) }
        try await relay.start()

        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 0, payload: Data("one".utf8)))
        try await waitUntil { first.count == 1 }

        let second = ChunkCollector()
        relay.onPtyData = { second.append($0) }
        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 3, payload: Data("two".utf8)))

        try await waitUntil { second.count == 1 }
        XCTAssertEqual(first.joined, "one", "the retired consumer must not receive post-swap chunks")
        XCTAssertEqual(second.joined, "two")

        await relay.stop()
        await feed.finish()
    }

    // (b) abort side: bytes suppressed behind an open resume transition are
    // flushed to the callback in order — exactly once, nothing lost.
    @MainActor
    func testResumeAbortFlushesSuppressedBytesToCallbackInOrder() async throws {
        let surfaceID = Data(repeating: 0xA9, count: 16)
        let feed = FrameFeed()
        let relay = makeCallbackSession(feed: feed, surfaceID: surfaceID)
        let received = ChunkCollector()
        relay.onPtyData = { received.append($0) }
        try await relay.start()

        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 0, payload: Data("A".utf8)))
        try await waitUntil { received.joined == "A" }

        let transition = relay.beginResumeTransitionForTesting()
        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 1, payload: Data("B".utf8)))
        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 2, payload: Data("C".utf8)))

        // Wait until the pump has *processed* (counted) both suppressed
        // chunks, then confirm none of them rendered.
        try await waitUntil { self.receivedBytes(relay) == 3 }
        XCTAssertEqual(received.joined, "A", "bytes behind an open transition must be suppressed")

        await relay.abortResumeTransitionForTesting(transition)
        try await waitUntil { received.joined == "ABC" }

        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 3, payload: Data("D".utf8)))
        try await waitUntil { received.joined == "ABCD" }
        XCTAssertEqual(received.joined, "ABCD", "abort flush must deliver exactly once, in order")

        await relay.stop()
        await feed.finish()
    }

    // (b) commit side: old-session bytes buffered across the boundary are
    // discarded (the replay re-carries them), and the replay itself is
    // delivered exactly once through the same callback path.
    @MainActor
    func testResumeCommitDiscardsOldBytesAndDeliversReplayOnce() async throws {
        let surfaceID = Data(repeating: 0xAA, count: 16)
        let feed = FrameFeed()
        let relay = makeCallbackSession(feed: feed, surfaceID: surfaceID)
        let received = ChunkCollector()
        relay.onPtyData = { received.append($0) }
        try await relay.start()

        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 0, payload: Data("A".utf8)))
        try await waitUntil { received.joined == "A" }

        let transition = relay.beginResumeTransitionForTesting()
        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 1, payload: Data("B".utf8)))
        try await waitUntil { self.receivedBytes(relay) == 2 }
        XCTAssertTrue(relay.commitResumeTransitionForTesting(transition))

        // Old-session tail after the commit: suppressed until the swap, and
        // never rendered from the old stream — the replay re-carries it.
        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 2, payload: Data("C".utf8)))
        try await waitUntil { self.receivedBytes(relay) == 3 }
        XCTAssertEqual(received.joined, "A", "old-session bytes past the boundary must not render")

        // The receive loop adopting the resumed session resets the wire-seq
        // space; the replay then re-carries everything after the boundary.
        relay.adoptCommittedResumeSessionForTesting()
        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 0, payload: Data("BC".utf8)))
        try await waitUntil { received.joined == "ABC" }

        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 2, payload: Data("D".utf8)))
        try await waitUntil { received.joined == "ABCD" }
        XCTAssertEqual(
            received.joined, "ABCD",
            "suppressed old bytes and their replay must not both render"
        )

        await relay.stop()
        await feed.finish()
    }

    // Repair C: host broadcast Lag on callback delivery must not advance
    // the heal anchor past the dropped bytes — an NDJSON consumer has no
    // repainting GridSnapshot to cover a hole. A gapped chunk opens a
    // capture at the last DELIVERED position and suppresses the post-gap
    // stream behind it; the heal ADOPTS that anchor, so the ring replay
    // re-carries the gap plus the suppressed bytes exactly once.
    @MainActor
    func testALaggedGapAnchorsTheHealAtTheLastDeliveredByte() async throws {
        let surfaceID = Data(repeating: 0xAD, count: 16)
        let feed = FrameFeed()
        let relay = makeCallbackSession(feed: feed, surfaceID: surfaceID)
        let received = ChunkCollector()
        relay.onPtyData = { received.append($0) }
        try await relay.start()

        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 0, payload: Data("A".utf8)))
        try await waitUntil { received.joined == "A" }

        // byte_seq jumps 1 → 5: the host's broadcast lagged and dropped
        // four bytes. The post-gap chunk must be captured, not delivered.
        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 5, payload: Data("F".utf8)))
        try await waitUntil { self.receivedBytes(relay) == 2 }
        XCTAssertEqual(received.joined, "A",
                       "post-gap bytes must be suppressed until the heal resolves")

        // The heal joins the pump-opened capture: anchored at the end of
        // the last delivered chunk (wire seq 1), not past the gap (6).
        let transition = relay.beginResumeTransitionForTesting()
        XCTAssertEqual(transition.resumeWireSeq, 1,
                       "the heal must resume from the last delivered byte, not skip the gap")

        XCTAssertTrue(relay.commitResumeTransitionForTesting(transition))
        relay.adoptCommittedResumeSessionForTesting()

        // The resumed attach replays everything after the anchor — the
        // dropped bytes AND the suppressed post-gap chunk — exactly once.
        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 0, payload: Data("bcdeF".utf8)))
        try await waitUntil { received.joined == "AbcdeF" }
        XCTAssertEqual(received.joined, "AbcdeF",
                       "the ring replay must fill the gap without duplicating delivered bytes")

        await relay.stop()
        await feed.finish()
    }

    // E4: a chunk emitted while `onPtyData` is unset is a DROP, not an
    // enqueue — otherwise received≈enqueued reads as healthy on a session
    // that rendered nothing.
    @MainActor
    func testConsumerlessChunksCountAsDroppedNotEnqueued() async throws {
        let surfaceID = Data(repeating: 0xAE, count: 16)
        let feed = FrameFeed()
        let relay = makeCallbackSession(feed: feed, surfaceID: surfaceID)
        // Deliberately no onPtyData yet.
        try await relay.start()

        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 0, payload: Data("lost".utf8)))
        try await waitUntil { self.receivedBytes(relay) == 4 }
        XCTAssertEqual(relay.ioSnapshot["bytes_dropped"] as? UInt64, 4)
        XCTAssertEqual(relay.ioSnapshot["bytes_enqueued"] as? UInt64, 0,
                       "a consumer-less emit must never count as enqueued")

        let received = ChunkCollector()
        relay.onPtyData = { received.append($0) }
        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 4, payload: Data("kept".utf8)))
        try await waitUntil { received.joined == "kept" }
        XCTAssertEqual(relay.ioSnapshot["bytes_enqueued"] as? UInt64, 4)
        XCTAssertEqual(relay.ioSnapshot["bytes_dropped"] as? UInt64, 4,
                       "delivered bytes go back to the enqueued tally only")

        await relay.stop()
        await feed.finish()
    }

    // Shared (pre-demuxed ptyStream) path: same callback, same order, and
    // stream end tears the session down.
    @MainActor
    func testSharedPathDeliversToCallbackAndDisconnectsOnStreamEnd() async throws {
        let surfaceID = Data(repeating: 0xAB, count: 16)
        var continuation: AsyncStream<PeerPtyChunk>.Continuation!
        let stream = AsyncStream<PeerPtyChunk> { continuation = $0 }
        let relay = makeCallbackSession(
            feed: FrameFeed(),
            surfaceID: surfaceID,
            ptyStream: stream
        )
        let received = ChunkCollector()
        relay.onPtyData = { received.append($0) }
        var disconnected = false
        relay.onDisconnect = { disconnected = true }
        try await relay.start()

        continuation.yield(PeerPtyChunk(byteSeq: 0, payload: Data("hello ".utf8)))
        continuation.yield(PeerPtyChunk(byteSeq: 6, payload: Data("world".utf8)))
        try await waitUntil { received.joined == "hello world" }
        XCTAssertEqual(received.count, 2, "shared-path chunks must arrive individually, in order")

        continuation.finish()
        try await waitUntil { disconnected }
    }

    // A host-confirmed process exit is terminal application state, not a
    // broken transport to heal. Workspace keeps the completed AgentPanel so
    // its final output and exit notice remain visible; onDisconnect would
    // otherwise immediately close it and start authoritative-missing recovery.
    @MainActor
    func testSurfaceExitFinishesWithoutInvokingDisconnectRecovery() async throws {
        let surfaceID = Data(repeating: 0xAF, count: 16)
        let feed = FrameFeed()
        let relay = makeCallbackSession(feed: feed, surfaceID: surfaceID)
        var observedExit: (Int32, Int32, String)?
        var disconnected = false
        relay.onSurfaceExited = { observedExit = ($0, $1, $2) }
        relay.onDisconnect = { disconnected = true }
        try await relay.start()

        await feed.push(surfaceExitedFrame(
            surfaceID: surfaceID,
            exitCode: 23,
            signal: 0,
            reason: "bridge exited"
        ))
        try await waitUntil { observedExit != nil }

        XCTAssertEqual(observedExit?.0, 23)
        XCTAssertEqual(observedExit?.1, 0)
        XCTAssertEqual(observedExit?.2, "bridge exited")
        XCTAssertFalse(disconnected,
                       "authoritative surface exit must leave the completed agent pane visible")
    }

    // A host protocol error is connection-scoped and cannot safely be ignored:
    // expose it to the panel owner, then use the existing disconnect recovery
    // because the remote process may still be alive after the broken stream.
    @MainActor
    func testHostErrorIsVisibleAndInvokesDisconnectRecovery() async throws {
        let surfaceID = Data(repeating: 0xB0, count: 16)
        let feed = FrameFeed()
        let relay = makeCallbackSession(feed: feed, surfaceID: surfaceID)
        var observedError = ""
        var disconnected = false
        relay.onError = { observedError = String(describing: $0) }
        relay.onDisconnect = { disconnected = true }
        try await relay.start()

        await feed.push(errorFrame(code: 8, message: "input queue overflow"))
        try await waitUntil { disconnected }

        XCTAssertTrue(observedError.contains("host error 8: input queue overflow"))
    }

    // Defensive contract: an agent surface never sends GridSnapshot, but if
    // one arrives its rendered-cell ANSI must not reach the NDJSON consumer
    // — while the wire-seq reset it implies still applies.
    @MainActor
    func testGridSnapshotIsDroppedButItsSeqResetStillApplies() async throws {
        let surfaceID = Data(repeating: 0xAC, count: 16)
        let feed = FrameFeed()
        let relay = makeCallbackSession(feed: feed, surfaceID: surfaceID)
        let received = ChunkCollector()
        relay.onPtyData = { received.append($0) }
        try await relay.start()

        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 0, payload: Data("A".utf8)))
        try await waitUntil { received.joined == "A" }

        await feed.push(gridSnapshotFrame(surfaceID: surfaceID, ansi: Data("JUNK-ANSI".utf8)))
        // Post-snapshot the wire seq restarts at 0; the next live chunk
        // must be delivered without a spurious gap heal (or JUNK bytes).
        await feed.push(ptyDataFrame(surfaceID: surfaceID, byteSeq: 0, payload: Data("B".utf8)))

        try await waitUntil { received.joined == "AB" }
        XCTAssertEqual(received.joined, "AB", "snapshot ANSI must never reach the callback")

        await relay.stop()
        await feed.finish()
    }
}

private final class RelayFrameSuspendedSink: @unchecked Sendable {
    private let lock = NSLock()
    private var shouldSuspend = true
    private var values: [(UInt8, Data)] = []
    let started = DispatchSemaphore(value: 0)
    let released = DispatchSemaphore(value: 0)
    let wrote = DispatchSemaphore(value: 0)

    func write(type: UInt8, payload: Data) {
        lock.lock()
        values.append((type, payload))
        let suspend = shouldSuspend
        shouldSuspend = false
        lock.unlock()
        wrote.signal()
        if suspend {
            started.signal()
            released.wait()
        }
    }

    func frames() -> [(UInt8, Data)] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

final class RelayFrameByteBudgetTests: XCTestCase {
    private let frameHeaderBytes = 5
    private let payloadPer64KiBFrame = 64 * 1024 - 5
    // RelaySocket's frame cap and the PtyData frame type, matching the helper's wire format.
    private let relayMaxFrameBytes = 1024 * 1024
    private let relayPtyData: UInt8 = 0x01

    private func waitForWaiters(
        _ budget: RelayFrameByteBudget,
        count: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<100 {
            if await budget.snapshot().waitingCount == count { return }
            await Task.yield()
        }
        XCTFail("expected \(count) waiting frame(s)", file: file, line: line)
    }

    func testFour64KiBFramesAdmitAndFifthWaitsForRelease() async throws {
        let budget = RelayFrameByteBudget()
        let frameBytes = payloadPer64KiBFrame + frameHeaderBytes
        var reservations: [UUID] = []
        for _ in 0..<4 {
            reservations.append(try await budget.acquire(bytes: frameBytes))
        }
        let saturated = await budget.snapshot()
        XCTAssertEqual(saturated.reservedBytes, 256 * 1024)

        let fifth = Task { try await budget.acquire(bytes: frameBytes) }
        await waitForWaiters(budget, count: 1)
        let pending = await budget.snapshot()
        XCTAssertEqual(pending.reservedBytes, 256 * 1024)

        await budget.release(reservations[0])
        _ = try await fifth.value
        let resumed = await budget.snapshot()
        XCTAssertEqual(resumed.reservedBytes, 256 * 1024)
    }

    func testMixedFramesDrainInFIFOOrderWithoutLossOrDuplication() async throws {
        let budget = RelayFrameByteBudget()
        let sink = RelayFrameSuspendedSink()
        let writer = RelayFrameWriter(
            writeFrame: { type, payload in sink.write(type: type, payload: payload) },
            onFailure: { _ in },
            budget: budget
        )
        let payloads = [
            Data(repeating: 0x01, count: payloadPer64KiBFrame),
            Data(repeating: 0x02, count: 80_000),
            Data(repeating: 0x03, count: 20_000),
            Data(repeating: 0x04, count: 90_000),
            Data(repeating: 0x05, count: 10_000),
        ]

        for (index, payload) in payloads.prefix(4).enumerated() {
            try await writer.enqueue(type: UInt8(index), payload: payload)
        }
        XCTAssertEqual(sink.started.wait(timeout: .now() + 1), .success)

        let fifth = Task { try await writer.enqueue(type: 4, payload: payloads[4]) }
        await waitForWaiters(budget, count: 1)
        sink.released.signal()
        _ = try await fifth.value
        for _ in 0..<5 {
            XCTAssertEqual(sink.wrote.wait(timeout: .now() + 1), .success)
        }

        let frames = sink.frames()
        XCTAssertEqual(frames.map { $0.0 }, [0, 1, 2, 3, 4])
        XCTAssertEqual(frames.map { $0.1 }, payloads)
    }

    func testOversizeFrameProgressesAloneBeforeLaterFrames() async throws {
        let budget = RelayFrameByteBudget()
        let oversize = try await budget.acquire(bytes: 256 * 1024 + 1)
        let later = Task { try await budget.acquire(bytes: 1) }
        await waitForWaiters(budget, count: 1)
        let blocked = await budget.snapshot()
        XCTAssertEqual(blocked.reservedBytes, 256 * 1024 + 1)

        await budget.release(oversize)
        let small = try await later.value
        let resumed = await budget.snapshot()
        XCTAssertEqual(resumed.reservedBytes, 1)
        await budget.release(small)
    }

    func testWriterSplitsPtyDataOverTheFrameCapIntoOrderedFrames() async throws {
        let cap = relayMaxFrameBytes
        let frames = OSAllocatedUnfairLock<[(UInt8, Data)]>(initialState: [])
        let failures = OSAllocatedUnfairLock(initialState: 0)
        let writer = RelayFrameWriter(
            writeFrame: { type, payload in
                if payload.count > cap {
                    throw RelayError.ioError("relay frame too large: \(payload.count)")
                }
                frames.withLock { $0.append((type, payload)) }
            },
            onFailure: { _ in failures.withLock { $0 += 1 } }
        )
        let payload = Data((0..<(cap * 2 + 58_639)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let completion = expectation(description: "completion")
        let outcome = OSAllocatedUnfairLock<Bool?>(initialState: nil)

        try await writer.enqueue(type: relayPtyData, payload: payload) { success in
            outcome.withLock { $0 = success }
            completion.fulfill()
        }
        await fulfillment(of: [completion], timeout: 2)

        XCTAssertEqual(outcome.withLock { $0 }, true)
        XCTAssertEqual(failures.withLock { $0 }, 0)
        let written = frames.withLock { $0 }
        XCTAssertEqual(written.count, 3)
        XCTAssertTrue(written.allSatisfy { $0.0 == relayPtyData && $0.1.count <= cap })
        XCTAssertEqual(written.reduce(into: Data()) { $0.append($1.1) }, payload)
    }

    func testResumeGateOverflowFlushReachesTheRelayWithoutStoppingTheWriter() async throws {
        let cap = relayMaxFrameBytes
        let gate = RelayResumeTransitionGate()
        _ = gate.begin()
        let chunk = Data(repeating: 0x41, count: 58_639)
        var flushed: Data?
        var wireSeq: UInt64 = 0
        while flushed == nil {
            wireSeq += UInt64(chunk.count)
            if case .overflowFlush(let payload) = gate.route(endWireSeq: wireSeq, data: chunk) {
                flushed = payload
            }
        }
        let payload = try XCTUnwrap(flushed)
        XCTAssertGreaterThan(payload.count, cap, "an overflow flush always exceeds one relay frame")

        let total = OSAllocatedUnfairLock(initialState: 0)
        let failed = OSAllocatedUnfairLock(initialState: false)
        let writer = RelayFrameWriter(
            writeFrame: { _, frame in
                if frame.count > cap {
                    throw RelayError.ioError("relay frame too large: \(frame.count)")
                }
                total.withLock { $0 += frame.count }
            },
            onFailure: { _ in failed.withLock { $0 = true } }
        )
        let completion = expectation(description: "completion")
        try await writer.enqueue(type: relayPtyData, payload: payload) { _ in completion.fulfill() }
        await fulfillment(of: [completion], timeout: 2)

        XCTAssertFalse(failed.withLock { $0 })
        XCTAssertEqual(total.withLock { $0 }, payload.count)
    }

    func testStopReleasesAdmittedAndFailsWaitersWithoutDoubleRelease() async throws {
        let budget = RelayFrameByteBudget()
        let frameBytes = payloadPer64KiBFrame + frameHeaderBytes
        var reservations: [UUID] = []
        for _ in 0..<4 {
            reservations.append(try await budget.acquire(bytes: frameBytes))
        }
        let waiting = Task { () -> Bool in
            do {
                _ = try await budget.acquire(bytes: 1)
                return false
            } catch {
                return true
            }
        }
        await waitForWaiters(budget, count: 1)
        await budget.stop(error: RelayError.ioError("stopped"))
        let didFail = await waiting.value
        XCTAssertTrue(didFail)
        for reservation in reservations {
            await budget.release(reservation)
            await budget.release(reservation)
        }
        let stopped = await budget.snapshot()
        XCTAssertEqual(stopped.reservedBytes, 0)
        XCTAssertEqual(stopped.waitingCount, 0)
    }

    func testCancellingHeadWaiterWakesNextFittingWaiter() async throws {
        let budget = RelayFrameByteBudget()
        let admitted = try await budget.acquire(bytes: 200 * 1024)
        let head = Task { try await budget.acquire(bytes: 100 * 1024) }
        await waitForWaiters(budget, count: 1)
        let next = Task { try await budget.acquire(bytes: 50 * 1024) }
        await waitForWaiters(budget, count: 2)

        head.cancel()
        do {
            _ = try await head.value
            XCTFail("cancelled waiter unexpectedly acquired a reservation")
        } catch is CancellationError {
        }

        let resumed = try await next.value
        let resumedSnapshot = await budget.snapshot()
        XCTAssertEqual(resumedSnapshot.reservedBytes, 250 * 1024)
        await budget.release(resumed)
        await budget.release(admitted)
    }

    func testWriterCompletionReportsSuccessOnlyAfterTheFrameWrites() async throws {
        let wrote = expectation(description: "frame written")
        let completion = expectation(description: "completion")
        let outcome = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let writer = RelayFrameWriter(
            writeFrame: { _, _ in wrote.fulfill() },
            onFailure: { _ in }
        )

        try await writer.enqueue(type: 0x01, payload: Data([1])) { success in
            outcome.withLock { $0 = success }
            completion.fulfill()
        }
        await fulfillment(of: [wrote, completion], timeout: 1)
        XCTAssertEqual(outcome.withLock { $0 }, true)
    }

    func testWriterCompletionReportsCancelledWhenStoppedBeforeAdmission() async {
        let completion = expectation(description: "cancelled completion")
        let outcome = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let writer = RelayFrameWriter(writeFrame: { _, _ in }, onFailure: { _ in })
        writer.stop()

        do {
            try await writer.enqueue(type: 0x01, payload: Data([1])) { success in
                outcome.withLock { $0 = success }
                completion.fulfill()
            }
            XCTFail("stopped writer accepted a frame")
        } catch {
        }
        await fulfillment(of: [completion], timeout: 1)
        XCTAssertEqual(outcome.withLock { $0 }, false)
    }

    func testWriterCompletionRecordsOutputLatencyForWriteAndFailure() async throws {
        let stats = RelayOutputLatencyStats()
        let wrote = expectation(description: "successful write completion")
        let failed = expectation(description: "failed write completion")
        let writeCount = OSAllocatedUnfairLock(initialState: 0)
        let writer = RelayFrameWriter(
            writeFrame: { _, _ in
                let count = writeCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                if count == 2 { throw RelayError.ioError("fixture write failure") }
            },
            onFailure: { _ in }
        )
        let receivedAt = DispatchTime.now().uptimeNanoseconds
        try await writer.enqueue(type: 0x01, payload: Data([1])) { success in
            stats.record(.init(
                generation: 1,
                receiveToFeedNs: DispatchTime.now().uptimeNanoseconds &- receivedAt,
                outcome: success ? .written : .cancelled
            ))
            wrote.fulfill()
        }
        try await writer.enqueue(type: 0x01, payload: Data([2])) { success in
            stats.record(.init(
                generation: 1,
                receiveToFeedNs: 1,
                outcome: success ? .written : .cancelled
            ))
            failed.fulfill()
        }
        await fulfillment(of: [wrote, failed], timeout: 1)

        let snapshot = stats.snapshot()
        XCTAssertEqual(snapshot["cancelled_count"] as? UInt64, 1)
        let timing = try XCTUnwrap(snapshot["receive_to_feed"] as? [String: Any])
        XCTAssertEqual(timing["n"] as? Int, 1)
    }

    private final class LogLines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    }

    private func waitForLogCount(
        _ log: LogLines, atLeast count: Int, timeout: TimeInterval = 2,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if log.all.count >= count { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("expected \(count) log line(s), got \(log.all.count)", file: file, line: line)
    }

    /// The drained log is written only when a stall ends; a stall that never
    /// ends must still leave a Release-build line naming the pane.
    func testStallThatNeverDrainsIsLoggedWhileStillWaiting() async throws {
        let log = LogLines()
        let budget = RelayFrameByteBudget(
            limit: 10,
            logLabel: "host=h surface=s",
            ongoingStallFirstLog: .milliseconds(30),
            ongoingStallMaxInterval: .milliseconds(60),
            logOngoingStall: { log.append($0) }
        )
        _ = try await budget.acquire(bytes: 10)
        let blocked = Task { try await budget.acquire(bytes: 5) }
        await waitForWaiters(budget, count: 1)

        await waitForLogCount(log, atLeast: 2)
        let first = try XCTUnwrap(log.all.first)
        XCTAssertTrue(first.contains("still stalled host=h surface=s"), first)
        XCTAssertTrue(first.contains("1 frame(s) waiting"), first)

        await budget.stop(error: CancellationError())
        _ = try? await blocked.value
    }

    func testStallThatDrainsStopsTheOngoingLog() async throws {
        let log = LogLines()
        let budget = RelayFrameByteBudget(
            limit: 10,
            ongoingStallFirstLog: .milliseconds(80),
            logOngoingStall: { log.append($0) }
        )
        let held = try await budget.acquire(bytes: 10)
        let blocked = Task { try await budget.acquire(bytes: 5) }
        await waitForWaiters(budget, count: 1)
        let armed = await budget.isWatchingOngoingStall
        XCTAssertTrue(armed)
        await budget.release(held)
        _ = try await blocked.value
        let stillArmed = await budget.isWatchingOngoingStall
        XCTAssertFalse(stillArmed)

        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(log.all, [])
    }

    func testStoppedBudgetStopsTheOngoingLog() async throws {
        let log = LogLines()
        let budget = RelayFrameByteBudget(
            limit: 10,
            ongoingStallFirstLog: .milliseconds(80),
            logOngoingStall: { log.append($0) }
        )
        _ = try await budget.acquire(bytes: 10)
        let blocked = Task { try await budget.acquire(bytes: 5) }
        await waitForWaiters(budget, count: 1)
        await budget.stop(error: CancellationError())
        _ = try? await blocked.value
        let stillArmed = await budget.isWatchingOngoingStall
        XCTAssertFalse(stillArmed)

        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(log.all, [])
    }
}

final class RelayPumpStageBoxTests: XCTestCase {
    func testDescribeNamesStageDetailAndElapsedTime() {
        let box = RelayPumpStageBox()
        XCTAssertTrue(box.describe().hasPrefix("not-started for "))

        box.enter(.deliveringOutput, bytes: 512)
        let entered = DispatchTime.now().uptimeNanoseconds
        let described = box.describe(now: entered + 1_500_000_000)
        XCTAssertTrue(described.hasPrefix("delivering-output(512B) for 1"), described)
        XCTAssertTrue(described.hasSuffix("ms"), described)

        box.enter(.receiving, "0D2C")
        XCTAssertTrue(box.describe().hasPrefix("receiving(0D2C) for "), box.describe())
    }

    func testKindIsTheCaseNameWithoutPayload() {
        let message = PeerIncomingMessage.ptyData(
            surfaceID: Data("s".utf8), byteSeq: 1, payload: Data("secret".utf8),
            ptyCols: 80, ptyRows: 24
        )
        XCTAssertEqual(RelayPumpStageBox.kind(of: message), "ptyData")
        XCTAssertEqual(RelayPumpStageBox.kind(of: .other), "other")
    }
}

// MARK: - Relay input diagnostics
final class RelayInputBacklogTrackerTests: XCTestCase {
    func testEmptyGrowDrainAndSnapshotDoesNotResetHighWater() {
        let tracker = RelayInputBacklogTracker()
        XCTAssertEqual(tracker.snapshot().currentFrames, 0)
        XCTAssertEqual(tracker.snapshot().highWaterFrames, 0)
        tracker.noteEnqueued()
        tracker.noteEnqueued()
        XCTAssertEqual(tracker.snapshot().currentFrames, 2)
        XCTAssertEqual(tracker.snapshot().highWaterFrames, 2)
        tracker.noteDequeued()
        tracker.noteDequeued()
        XCTAssertEqual(tracker.snapshot().currentFrames, 0)
        XCTAssertEqual(tracker.snapshot().highWaterFrames, 2)
        XCTAssertEqual(tracker.snapshot().highWaterFrames, 2, "reads must not reset high water")
    }

    func testUnderflowAndSaturationAreSafe() {
        let empty = RelayInputBacklogTracker()
        empty.noteDequeued()
        XCTAssertEqual(empty.snapshot().currentFrames, 0)

        let saturated = RelayInputBacklogTracker(
            currentFrames: UInt64.max, highWaterFrames: UInt64.max
        )
        saturated.noteEnqueued()
        XCTAssertEqual(saturated.snapshot().currentFrames, UInt64.max)
        XCTAssertEqual(saturated.snapshot().highWaterFrames, UInt64.max)
    }

    func testRejectedYieldRollbackLeavesNoPermanentBacklog() {
        let tracker = RelayInputBacklogTracker()
        // This mirrors the reader's provisional increment followed by a
        // dropped/terminated AsyncThrowingStream yield result.
        tracker.noteEnqueued()
        tracker.noteDequeued()
        XCTAssertEqual(tracker.snapshot().currentFrames, 0)
        XCTAssertEqual(tracker.snapshot().highWaterFrames, 1)
    }

    func testConcurrentProducerConsumerNeverUnderflowsAndRetainsHighWater() {
        let tracker = RelayInputBacklogTracker()
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "RelayInputBacklogTrackerTests", attributes: .concurrent)
        for _ in 0..<1_000 {
            group.enter()
            queue.async { tracker.noteEnqueued(); group.leave() }
            group.enter()
            queue.async { tracker.noteDequeued(); group.leave() }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        let snapshot = tracker.snapshot()
        XCTAssertGreaterThanOrEqual(snapshot.highWaterFrames, snapshot.currentFrames)
    }
}

final class RelayInputLatencyStatsTests: XCTestCase {
    private func sample(_ ms: UInt64, outcome: RelayInputLatencyStats.Outcome = .sent)
        -> RelayInputLatencyStats.Sample {
        .init(generation: 1, queueNs: ms * 1_000_000, sessionAccessNs: ms * 2_000_000,
              browseExitNs: nil, sendNs: ms * 3_000_000,
              totalNs: ms * 6_000_000, outcome: outcome)
    }

    func testEmptyAndUnvisitedStagesHaveNoInventedZeroPercentiles() throws {
        let stats = RelayInputLatencyStats()
        let empty = try XCTUnwrap(stats.snapshot()["queue"] as? [String: Any])
        XCTAssertEqual(empty["n"] as? Int, 0)
        XCTAssertNil(empty["p50_ms"])
        stats.record(sample(2))
        let snapshot = stats.snapshot()
        let browse = try XCTUnwrap(snapshot["browse_exit"] as? [String: Any])
        XCTAssertEqual(browse["n"] as? Int, 0)
        XCTAssertNil(browse["p50_ms"])
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: snapshot))
    }

    func testSnapshotIncludesJSONSafeBacklogWithoutPayloads() throws {
        let stats = RelayInputLatencyStats()
        let snapshot = stats.snapshot(backlog: (currentFrames: 3, highWaterFrames: 7))
        let backlog = try XCTUnwrap(snapshot["backlog"] as? [String: UInt64])
        XCTAssertEqual(backlog["current_frames"], 3)
        XCTAssertEqual(backlog["high_water_frames"], 7)
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: snapshot))
    }

    func testRecentWindowEvictsOldStallsButKeepsLifetimeOutcomes() throws {
        let stats = RelayInputLatencyStats(capacity: 3)
        stats.record(sample(900, outcome: .failed))
        stats.record(sample(1))
        stats.record(sample(2))
        stats.record(sample(3))
        let snapshot = stats.snapshot()
        XCTAssertEqual(snapshot["window_samples"] as? Int, 3)
        let queue = try XCTUnwrap(snapshot["queue"] as? [String: Any])
        XCTAssertEqual(queue["p50_ms"] as? Double, 2)
        XCTAssertEqual(queue["p95_ms"] as? Double, 3)
        XCTAssertEqual(queue["max_ms"] as? Double, 3)
        let totals = try XCTUnwrap(snapshot["outcomes_total"] as? [String: UInt64])
        XCTAssertEqual(totals["sent"], 3)
        XCTAssertEqual(totals["failed"], 1)
    }

    func testStageDistributionsRetainSubMillisecondPrecisionAndTails() throws {
        let stats = RelayInputLatencyStats()
        for n in 1...100 { stats.record(sample(UInt64(n))) }
        let snapshot = stats.snapshot()
        let queue = try XCTUnwrap(snapshot["queue"] as? [String: Any])
        XCTAssertEqual(queue["p50_ms"] as? Double, 50)
        XCTAssertEqual(queue["p95_ms"] as? Double, 95)
        XCTAssertEqual(queue["p99_ms"] as? Double, 99)
        let access = try XCTUnwrap(snapshot["session_access"] as? [String: Any])
        XCTAssertEqual(access["p95_ms"] as? Double, 190)
        let single = RelayInputLatencyStats()
        single.record(.init(generation: 1, queueNs: 125_000, sessionAccessNs: nil, browseExitNs: nil,
                            sendNs: nil, totalNs: 125_000, outcome: .cancelled))
        let fraction = try XCTUnwrap(single.snapshot()["queue"] as? [String: Any])
        XCTAssertEqual(fraction["p99_ms"] as? Double, 0.125)
    }

    func testUnsentFramesDoNotPolluteSendDistribution() throws {
        let stats = RelayInputLatencyStats()
        stats.record(.init(generation: 1, queueNs: 1, sessionAccessNs: nil, browseExitNs: nil,
                           sendNs: nil, totalNs: 1, outcome: .cancelled))
        stats.record(.init(generation: 1, queueNs: 1, sessionAccessNs: 2, browseExitNs: nil,
                           sendNs: nil, totalNs: 3, outcome: .noSession))
        stats.record(sample(4, outcome: .failed))
        let snapshot = stats.snapshot()
        let send = try XCTUnwrap(snapshot["send"] as? [String: Any])
        XCTAssertEqual(send["n"] as? Int, 1)
        let access = try XCTUnwrap(snapshot["session_access"] as? [String: Any])
        XCTAssertEqual(access["n"] as? Int, 2)
        let totals = try XCTUnwrap(snapshot["outcomes_total"] as? [String: UInt64])
        XCTAssertEqual(totals["cancelled"], 1)
        XCTAssertEqual(totals["no_session"], 1)
        XCTAssertEqual(totals["failed"], 1)
        XCTAssertEqual(totals["sent"], 0)
    }

    func testSnapshotSeparatesResumeGenerationsButKeepsLifetimeOutcomes() throws {
        let stats = RelayInputLatencyStats(capacity: 4)
        stats.record(.init(generation: 1, queueNs: 900_000_000, sessionAccessNs: nil,
                           browseExitNs: nil, sendNs: nil, totalNs: 900_000_000,
                           outcome: .failed))
        stats.record(.init(generation: 2, queueNs: 2_000_000, sessionAccessNs: 1,
                           browseExitNs: nil, sendNs: 1, totalNs: 2_000_002,
                           outcome: .sent))
        let snapshot = stats.snapshot()
        XCTAssertEqual(snapshot["session_generation"] as? UInt64, 2)
        XCTAssertEqual(snapshot["window_samples"] as? Int, 1)
        let queue = try XCTUnwrap(snapshot["queue"] as? [String: Any])
        XCTAssertEqual(queue["max_ms"] as? Double, 2)
        let totals = try XCTUnwrap(snapshot["outcomes_total"] as? [String: UInt64])
        XCTAssertEqual(totals["failed"], 1)
        XCTAssertEqual(totals["sent"], 1)
    }

    func testLateOldGenerationCompletionCannotReplaceTheCurrentWindow() throws {
        let stats = RelayInputLatencyStats(capacity: 4)
        stats.record(.init(generation: 2, queueNs: 2_000_000, sessionAccessNs: 1,
                           browseExitNs: nil, sendNs: 1, totalNs: 2_000_002,
                           outcome: .sent))
        // An input sent through generation 1 can finish after generation 2
        // starts. Arrival order must not make the old sample current again.
        stats.record(.init(generation: 1, queueNs: 900_000_000, sessionAccessNs: nil,
                           browseExitNs: nil, sendNs: nil, totalNs: 900_000_000,
                           outcome: .failed))
        let snapshot = stats.snapshot()
        XCTAssertEqual(snapshot["session_generation"] as? UInt64, 2)
        XCTAssertEqual(snapshot["window_samples"] as? Int, 1)
        let queue = try XCTUnwrap(snapshot["queue"] as? [String: Any])
        XCTAssertEqual(queue["max_ms"] as? Double, 2)
    }
}

final class RelayOutputLatencyStatsTests: XCTestCase {
    func testEmptySnapshotDoesNotInventLatency() throws {
        let stats = RelayOutputLatencyStats()
        let timing = try XCTUnwrap(stats.snapshot()["receive_to_feed"] as? [String: Any])
        XCTAssertEqual(timing["n"] as? Int, 0)
        XCTAssertNil(timing["p50_ms"])
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: stats.snapshot()))
    }

    func testCurrentGenerationAndOverflowAreBounded() throws {
        let stats = RelayOutputLatencyStats(capacity: 2)
        stats.record(.init(generation: 1, receiveToFeedNs: 900_000_000, outcome: .written))
        stats.record(.init(generation: 2, receiveToFeedNs: 2_000_000, outcome: .written))
        stats.record(.init(generation: 2, receiveToFeedNs: 4_000_000, outcome: .cancelled))
        stats.record(.init(generation: 2, receiveToFeedNs: 6_000_000, outcome: .written))

        let snapshot = stats.snapshot()
        XCTAssertEqual(snapshot["window_samples"] as? Int, 2)
        XCTAssertGreaterThan(snapshot["sample_overflow_count"] as? UInt64 ?? 0, 0)
        XCTAssertEqual(snapshot["cancelled_count"] as? UInt64, 1)
        let timing = try XCTUnwrap(snapshot["receive_to_feed"] as? [String: Any])
        XCTAssertEqual(timing["n"] as? Int, 1)
        XCTAssertEqual(timing["p50_ms"] as? Double, 6)
    }
}

// MARK: - Relay stall production logging

/// The gate behind the release-build stall lines; sustained stalls remain
/// visible without letting a stall storm become a log flood.
final class RelayStallLogGateTests: XCTestCase {
    func testIgnoresJitterAndLogsTheFirstSustainedEpisode() {
        var gate = RelayStallLogGate(thresholdNanos: 100, minIntervalNanos: 1_000)
        XCTAssertFalse(gate.recordEpisode(durationNanos: 99, now: 0),
                       "below the threshold: neither counted nor logged")
        XCTAssertEqual(gate.episodeCount, 0,
                       "call sites time every operation — jitter in the totals would report ordinary traffic as stalls")
        XCTAssertEqual(gate.stalledNanosTotal, 0)
        XCTAssertTrue(gate.recordEpisode(durationNanos: 100, now: 10),
                      "the first sustained episode logs")
        XCTAssertEqual(gate.episodeCount, 1)
    }

    func testMinIntervalSuppressesAStormButNotForever() {
        var gate = RelayStallLogGate(thresholdNanos: 100, minIntervalNanos: 1_000)
        XCTAssertTrue(gate.recordEpisode(durationNanos: 500, now: 10))
        XCTAssertFalse(gate.recordEpisode(durationNanos: 500, now: 500),
                       "inside the interval: suppressed even though sustained")
        XCTAssertTrue(gate.recordEpisode(durationNanos: 500, now: 1_010),
                      "interval measured from the last EMITTED line, so the storm logs again")
        XCTAssertEqual(gate.episodeCount, 3)
        XCTAssertEqual(gate.stalledNanosTotal, 1_500,
                       "suppressed episodes still accumulate into the totals the next line reports")
    }

    func testSuppressedEpisodesDoNotAdvanceTheInterval() {
        var gate = RelayStallLogGate(thresholdNanos: 100, minIntervalNanos: 1_000)
        XCTAssertTrue(gate.recordEpisode(durationNanos: 200, now: 0))
        XCTAssertFalse(gate.recordEpisode(durationNanos: 200, now: 999))
        XCTAssertTrue(gate.recordEpisode(durationNanos: 200, now: 1_000),
                      "a suppressed episode must not push the next line further away")
    }

    /// The locked wrapper the host-side input closure uses: the verdict and
    /// the totals for the log line must come out of the same lock hold.
    func testGateBoxReportsTheTotalsTheLogLineNeeds() {
        let box = RelayStallLogGateBox(
            gate: RelayStallLogGate(thresholdNanos: 100, minIntervalNanos: 1_000)
        )
        let first = box.recordEpisode(durationNanos: 200, now: 0)
        XCTAssertTrue(first.shouldLog)
        XCTAssertEqual(first.episodeCount, 1)
        XCTAssertEqual(first.stalledNanosTotal, 200)
        let second = box.recordEpisode(durationNanos: 300, now: 10)
        XCTAssertFalse(second.shouldLog, "inside the interval")
        XCTAssertEqual(second.episodeCount, 2)
        XCTAssertEqual(second.stalledNanosTotal, 500)
    }
}

// MARK: - Peer-owned agent surfaces (Phase 3, T3.1)

/// The third remote-agent factory: `ensure(kind: "agent")` against a peer
/// daemon that owns `tm-agent-bridge` itself.
///
/// What is pinned here is everything that is decided BEFORE any UI exists —
/// which factory a member gets, what the ensure request actually carries, and
/// how a surface that outlived its attach is taken back down. The pane itself
/// is `Workspace.openRemoteAgentPane`, tested with the rest of Phase 2.
final class PeerOwnedAgentSurfaceTests: XCTestCase {

    /// The regression this exists for: the SSH-owned launch site assembled
    /// this merge by hand and left the profile layer out, so a remote pane
    /// started with the host's stored keys but without the active CLI
    /// profile's gateway settings. Authentication then failed against the
    /// wrong endpoint, far from the code that dropped them.
    @MainActor
    func test_remoteNativeLaunchEnvironmentCarriesTheActiveProfileLayer() throws {
        var askedForCLI: String?
        let merged = try TeamOrchestrator.remoteNativeAgentLaunchEnvironment(
            cli: "claude",
            hostKey: "host-1",
            internalIdentity: ["TERMMESH_TEAM": "real"],
            profileLookup: { cli in
                askedForCLI = cli
                return [
                    "ANTHROPIC_BASE_URL": "https://gateway.example",
                    "ANTHROPIC_AUTH_TOKEN": "profile-token",
                    "CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY": "1",
                ]
            },
            hostLookup: { _ in ["AI_MESH_API_KEY": "host-key"] }
        )

        // The profile is consulted for the CLI actually being launched, not a
        // hardcoded one — a codex pane must not inherit claude's gateway.
        XCTAssertEqual(askedForCLI, "claude")
        XCTAssertEqual(merged["ANTHROPIC_BASE_URL"], "https://gateway.example")
        XCTAssertEqual(merged["ANTHROPIC_AUTH_TOKEN"], "profile-token")
        XCTAssertEqual(merged["CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY"], "1")
        // The host layer that kept working while the profile layer was missing
        // — its presence is what made the failure look partial rather than
        // structural.
        XCTAssertEqual(merged["AI_MESH_API_KEY"], "host-key")
    }

    /// Precedence has to survive the extraction: a host may override a
    /// profile, but neither may override term-mesh's own identity.
    @MainActor
    func test_remoteNativeLaunchEnvironmentKeepsLayerPrecedence() throws {
        let merged = try TeamOrchestrator.remoteNativeAgentLaunchEnvironment(
            cli: "claude",
            hostKey: "host-1",
            internalIdentity: ["TERMMESH_TEAM": "real"],
            profileLookup: { _ in ["SHARED": "profile", "TERMMESH_TEAM": "spoof"] },
            hostLookup: { _ in ["SHARED": "host", "TERMMESH_TEAM": "also-spoof"] }
        )
        XCTAssertEqual(merged["SHARED"], "host")
        XCTAssertEqual(merged["TERMMESH_TEAM"], "real")
    }

    /// Both ownership models must produce the same environment for the same
    /// inputs. They diverged once by being written out separately; this is the
    /// property that divergence broke.
    @MainActor
    func test_bothOwnershipModelsAgreeOnTheSameInputs() throws {
        let profile = ["ANTHROPIC_BASE_URL": "https://gateway.example"]
        let host = ["AI_MESH_API_KEY": "host-key"]
        let identity = ["TERMMESH_TEAM": "real"]

        let viaLaunchHelper = try TeamOrchestrator.remoteNativeAgentLaunchEnvironment(
            cli: "claude",
            hostKey: "host-1",
            internalIdentity: identity,
            profileLookup: { _ in profile },
            hostLookup: { _ in host },
            // The comparison is about layering; the worker build defaults
            // follow a user setting and are covered separately.
            buildDefaults: [:]
        )
        let viaPeerHelper = try TeamOrchestrator.peerOwnedAgentEnvironment(
            profile: profile,
            explicitHost: host,
            internalIdentity: identity
        )
        XCTAssertEqual(viaLaunchHelper, viaPeerHelper)
    }

    @MainActor
    func test_configuredRemoteAgentEnvironmentIncludesProfileAndLetsHostOverride() {
        let merged = TeamOrchestrator.configuredRemoteAgentEnvironment(
            profile: ["AI_MESH_API_KEY": "profile-secret", "PROFILE_ONLY": "yes"],
            explicitHost: ["AI_MESH_API_KEY": "host-secret", "HOST_ONLY": "yes"]
        )

        XCTAssertEqual(merged["AI_MESH_API_KEY"], "host-secret")
        XCTAssertEqual(merged["PROFILE_ONLY"], "yes")
        XCTAssertEqual(merged["HOST_ONLY"], "yes")
    }

    @MainActor
    func test_peerOwnedEnvironmentPrecedenceAndValidationAreDeterministic() throws {
        let merged = try TeamOrchestrator.peerOwnedAgentEnvironment(
            profile: ["SHARED": "profile", "PROFILE_ONLY": "yes"],
            explicitHost: ["SHARED": "host", "HOST_ONLY": "yes", "TERMMESH_TEAM": "spoof"],
            internalIdentity: ["TERMMESH_TEAM": "real", "INTERNAL_ONLY": "yes"]
        )
        XCTAssertEqual(merged["SHARED"], "host")
        XCTAssertEqual(merged["PROFILE_ONLY"], "yes")
        XCTAssertEqual(merged["HOST_ONLY"], "yes")
        XCTAssertEqual(merged["TERMMESH_TEAM"], "real")
        XCTAssertEqual(merged["INTERNAL_ONLY"], "yes")

        XCTAssertThrowsError(try TeamOrchestrator.peerOwnedAgentEnvironment(
            profile: ["유니코드": "TOP_SECRET_VALUE"],
            explicitHost: [:],
            internalIdentity: [:]
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("ASCII identifier"))
            let message = TeamOrchestrator.peerOwnedAgentInvalidEnvironmentFallbackMessage(
                error as! PeerEnsureEnvironment.ValidationError,
                cli: "codex",
                hostName: "jw-server"
            )
            XCTAssertTrue(message.contains("active CLI profile"))
            XCTAssertTrue(message.contains("유니코드"))
            XCTAssertFalse(message.contains("TOP_SECRET_VALUE"),
                           "environment values must never be logged")
        }
    }

    // MARK: Factory selection matrix

    /// The whole routing table in one place.
    ///
    /// Claude speaks stream-json directly from a daemon-owned agent surface;
    /// every other native CLI uses the bridge on that daemon.
    @MainActor
    func test_factoryMatrix_capabilityTimesBridgeTimesCLI() {
        func route(
            _ cli: String,
            capability: Bool,
            bridgePath: String = "/usr/local/bin/tm-agent-bridge",
            sshTarget: String? = "root@jw-server"
        ) -> TeamOrchestrator.RemoteAgentFactory {
            TeamOrchestrator.remoteAgentFactory(
                cli: cli,
                hostAdvertisesAgentSurfaces: capability,
                peerBridgePath: bridgePath,
                sshTarget: sshTarget
            )
        }

        // Codex and Kiro prefer peer ownership, but an older host changes
        // ownership rather than the Native renderer the user selected.
        for cli in ["codex", "kiro"] {
            XCTAssertEqual(route(cli, capability: true), .peerOwnedAgent, cli)
            XCTAssertEqual(
                route(cli, capability: false), .localNativeBridge,
                "\(cli): a daemon without surface.agent.v1 must keep a Native pane over SSH"
            )
            XCTAssertEqual(
                route(cli, capability: true, bridgePath: ""), .localNativeBridge,
                "\(cli): no bridge on the host changes ownership, not rendering"
            )
            XCTAssertEqual(
                route(cli, capability: true, sshTarget: nil), .terminal,
                "\(cli): a host with no ssh target cannot be probed for paths"
            )
        }

        // Turn-per-process CLIs can be owned by the peer bridge too.
        for cli in ["cursor", "agy"] {
            XCTAssertEqual(route(cli, capability: true), .peerOwnedAgent, cli)
            XCTAssertEqual(
                route(cli, capability: false), .localNativeBridge,
                "\(cli): an old daemon keeps the existing SSH-owned fallback"
            )
            XCTAssertEqual(
                route(cli, capability: true, sshTarget: nil), .terminal,
                "\(cli): the local bridge is an ssh child; without a target there is none"
            )
        }

        // Claude needs no bridge, only an agent-capable daemon.
        XCTAssertEqual(route("claude", capability: true), .peerOwnedAgent)
        XCTAssertEqual(route("claude", capability: false), .localNativeBridge)
        // gemini: the bridge speaks it, but no native panel holds it today.
        XCTAssertEqual(route("gemini", capability: true), .terminal)
    }

    /// Turning native panes off must take every native route with it — the
    /// setting is the user saying "give me terminal panes".
    @MainActor
    func test_factoryMatrix_nativePanesOffCollapsesEverythingToTerminal() {
        let defaults = UserDefaults.standard
        let key = AgentPipeTransport.nativePanelKey
        let previous = defaults.object(forKey: key)
        defaults.set(false, forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }

        for cli in ["claude", "codex", "kiro", "cursor", "agy", "gemini"] {
            XCTAssertEqual(
                TeamOrchestrator.remoteAgentFactory(
                    cli: cli,
                    hostAdvertisesAgentSurfaces: true,
                    peerBridgePath: "/usr/local/bin/tm-agent-bridge",
                    sshTarget: "root@jw-server"
                ),
                .terminal,
                cli
            )
        }
    }

    /// The routing table in full, as literal data.
    ///
    /// The test above asserts the intentions; this one asserts that nothing
    /// else changed while they were being honoured. Native is a renderer
    /// contract: capability and bridge availability may only choose between
    /// peer-owned and SSH-owned Native processes.
    ///
    /// Columns are (ssh, capability, bridge) counted in binary, the same order
    /// for every row, so one row is one CLI's entire story.
    @MainActor
    func test_factoryMatrix_isTotalOverSSHCapabilityAndBridge() {
        let restore = Self.forceNativePanes(true)
        defer { restore() }

        typealias Factory = TeamOrchestrator.RemoteAgentFactory
        let T = Factory.terminal
        let P = Factory.peerOwnedAgent
        let L = Factory.localNativeBridge

        //                         no ssh          ssh
        //                     ---------------  ---------------
        //   (cap, bridge) →   00  01  10  11   00  01  10  11
        let table: [(String, [Factory])] = [
            // Claude's direct stream-json recipe does not depend on the bridge.
            ("claude", [T, T, T, T, L, L, P, P]),
            ("gemini", [T, T, T, T, T, T, T, T]),
            // Peer ownership only in the last cell; every other SSH cell remains native.
            ("codex", [T, T, T, T, L, L, L, P]),
            ("kiro", [T, T, T, T, L, L, L, P]),
            ("cursor", [T, T, T, T, L, L, L, P]),
            ("agy", [T, T, T, T, L, L, L, P]),
        ]

        for (cli, expected) in table {
            for index in 0..<8 {
                let ssh = index & 0b100 != 0
                let capability = index & 0b010 != 0
                let bridge = index & 0b001 != 0
                XCTAssertEqual(
                    TeamOrchestrator.remoteAgentFactory(
                        cli: cli,
                        hostAdvertisesAgentSurfaces: capability,
                        peerBridgePath: bridge ? "/usr/local/bin/tm-agent-bridge" : "",
                        sshTarget: ssh ? "root@jw-server" : nil
                    ),
                    expected[index],
                    "\(cli): ssh=\(ssh) capability=\(capability) bridge=\(bridge)"
                )
            }
        }
    }

    /// An empty ssh target is the same fact as a nil one — a host reached on a
    /// local socket cannot be probed for paths, so neither remote factory has
    /// anything to work with.
    @MainActor
    func test_factoryMatrix_anEmptySSHTargetCountsAsNoSSHTarget() {
        let restore = Self.forceNativePanes(true)
        defer { restore() }

        for cli in ["codex", "kiro", "cursor", "agy"] {
            XCTAssertEqual(
                TeamOrchestrator.remoteAgentFactory(
                    cli: cli,
                    hostAdvertisesAgentSurfaces: true,
                    peerBridgePath: "/usr/local/bin/tm-agent-bridge",
                    sshTarget: ""
                ),
                .terminal,
                cli
            )
        }
    }

    // MARK: Why a fallback happened

    /// The availability check must answer for the CLIs that could never use
    /// the peer-owned path WITHOUT reaching for the network — both because a
    /// handshake per claude member is pure latency, and because `notApplicable`
    /// and `blocked` mean opposite things to the caller: one is a fallback the
    /// user should be told about, the other is simply how that CLI runs.
    @MainActor
    func test_availability_separatesNothingWasLostFromSomethingWasLost() async {
        let restore = Self.forceNativePanes(true)
        defer { restore() }

        let bridged = TeamOrchestrator.RemoteAgentBinaries(
            cliPath: "/root/.local/bin/codex",
            bridgePath: "/usr/local/bin/tm-agent-bridge",
            cliAvailable: true
        )

        // Never had the path: no probe, no report.
        for cli in ["gemini"] {
            let answer = await TeamOrchestrator.canUsePeerOwnedAgent(
                host: Self.agentHostEntry(),
                cli: cli,
                binaries: bridged
            )
            XCTAssertEqual(answer, .notApplicable, cli)
        }

        // Reached without ssh: same — there is no path to resolve, so this is
        // how the member runs rather than something it lost.
        let noSSH = await TeamOrchestrator.canUsePeerOwnedAgent(
            host: Self.agentHostEntry(sshTarget: nil),
            cli: "codex",
            binaries: bridged
        )
        XCTAssertEqual(noSSH, .notApplicable)

        // Had the path and lost it: each with its own repair.
        let noBridge = await TeamOrchestrator.canUsePeerOwnedAgent(
            host: Self.agentHostEntry(),
            cli: "codex",
            binaries: TeamOrchestrator.RemoteAgentBinaries(
                cliPath: "/root/.local/bin/codex", bridgePath: "", cliAvailable: true
            )
        )
        XCTAssertEqual(noBridge, .blocked(.bridgeMissing))

        let noSocket = await TeamOrchestrator.canUsePeerOwnedAgent(
            host: Self.agentHostEntry(activeSockPath: ""),
            cli: "codex",
            binaries: bridged
        )
        XCTAssertEqual(
            noSocket, .blocked(.hostUnreachable),
            "with no socket the capability is unknown, which is not the same as absent"
        )
    }

    /// The line the user actually reads. Every reason must name the CLI, the
    /// host and the ownership fallback — and the two most easily confused repairs
    /// ("install it there" vs "update it there") must not read alike, because
    /// following the wrong one leaves the pane exactly as it was.
    @MainActor
    func test_fallbackMessage_namesTheCLITheHostAndOneRepair() {
        var seen: Set<String> = []
        for block in TeamOrchestrator.PeerOwnedAgentBlock.allCases {
            let message = TeamOrchestrator.peerOwnedAgentFallbackMessage(
                block, cli: "codex", hostName: "jw-server"
            )
            XCTAssertTrue(message.contains("codex"), "\(block): names the CLI")
            XCTAssertTrue(message.contains("jw-server"), "\(block): names the host")
            XCTAssertTrue(
                message.contains("SSH-owned native agent pane"),
                "\(block): says which native ownership route opened"
            )
            XCTAssertTrue(seen.insert(message).inserted, "\(block): reads like another reason")
        }

        XCTAssertTrue(
            TeamOrchestrator.peerOwnedAgentFallbackMessage(
                .bridgeMissing, cli: "codex", hostName: "jw-server"
            ).contains("Install term-mesh")
        )
        XCTAssertTrue(
            TeamOrchestrator.peerOwnedAgentFallbackMessage(
                .daemonTooOld, cli: "codex", hostName: "jw-server"
            ).contains("Restart or update term-mesh")
        )
        XCTAssertTrue(
            TeamOrchestrator.peerOwnedAgentFallbackMessage(
                .ensureRefused, cli: "codex", hostName: "jw-server"
            ).contains("Nothing was left running there"),
            "a refused ensure creates nothing on the peer, and saying so is what "
                + "stops someone going to look for a stray bridge"
        )
    }

    /// Project and team creation consume the team endpoint snapshot, never the
    /// serving endpoint's raw capability. This is the #279 regression matrix:
    /// a GUI serving socket may be incapable while its advertised daemon is
    /// fully capable.
    @MainActor
    func test_creationPreflight_namesServingVersionBeforeNativeOwnershipFallback() {
        let restore = Self.forceNativePanes(true)
        defer { restore() }

        var host = Self.agentHostEntry()
        host.displayName = "mac-sub"
        host.sessionHostRemoteSockPath = ""

        func row(_ cli: String) -> TeamAgentRow {
            TeamAgentRow(
                preset: AgentRolePreset(
                    id: UUID(), name: cli, displayName: cli.capitalized,
                    cli: cli, model: "sonnet", color: "blue",
                    instructions: "", isBuiltIn: false
                ),
                customInstructions: "",
                hostKey: host.id
            )
        }

        func snapshot(
            supportsOwned: Bool,
            supportsRoute: Bool = true,
            gui: Bool = false,
            redirected: Bool = false,
            version: String = "0.179.0"
        ) -> TeamHostCapabilitySnapshot {
            TeamHostCapabilitySnapshot(
                endpoint: host.teamHostSpec!.hostKey,
                appVersion: version,
                supportsPeerOwnedAgentHosting: supportsOwned,
                supportsRemoteTeamRoute: supportsRoute,
                looksLikeGUIPeerHost: gui,
                redirectedFromServingEndpoint: redirected
            )
        }

        host.teamHostReadiness = .ready(snapshot(supportsOwned: false))
        var notices = TeamAgentComposer.peerOwnedFallbackNotices(
            agents: [row("codex"), row("kiro"), row("claude")],
            hosts: [host]
        )
        XCTAssertEqual(notices.count, 1, "one host gets one preflight warning")
        XCTAssertEqual(notices[0].teamHostVersion, "v0.179.0")
        XCTAssertEqual(notices[0].clis, ["claude", "codex", "kiro"])
        XCTAssertEqual(notices[0].reason, .daemonTooOld)
        XCTAssertTrue(notices[0].message.contains("Update and restart"))

        host.teamHostReadiness = .ready(snapshot(supportsOwned: false, supportsRoute: false))
        let blocked = TeamAgentComposer.peerOwnedFallbackNotices(
            agents: [row("codex"), row("claude")], hosts: [host]
        )
        XCTAssertEqual(blocked.count, 1)
        XCTAssertFalse(blocked[0].blocksTeamMessaging)
        XCTAssertFalse(
            TeamAgentComposer.blocksRemoteTeamCreation(
                agents: [row("codex")], hosts: [host]
            ),
            "SSH-owned Native has its own scoped reverse control route"
        )

        host.sshTarget = nil
        let noSSHRoute = TeamAgentComposer.peerOwnedFallbackNotices(
            agents: [row("codex"), row("claude")], hosts: [host]
        )
        XCTAssertEqual(noSSHRoute.count, 1)
        XCTAssertTrue(noSSHRoute[0].blocksTeamMessaging)
        XCTAssertTrue(noSSHRoute[0].message.contains("tm-agent returns no_app"))

        host.sshTarget = "root@jw-server"
        host.teamHostReadiness = .ready(snapshot(supportsOwned: true))
        XCTAssertTrue(
            TeamAgentComposer.peerOwnedFallbackNotices(
                agents: [row("codex")], hosts: [host]
            ).isEmpty,
            "a compatible team endpoint needs no warning"
        )

        host.teamHostReadiness = .ready(snapshot(
            supportsOwned: false, supportsRoute: false, gui: true, redirected: false
        ))
        notices = TeamAgentComposer.peerOwnedFallbackNotices(
            agents: [row("claude")], hosts: [host]
        )
        XCTAssertEqual(notices.first?.reason, .guiHostNoSessionOwner)
        XCTAssertFalse(notices.first?.message.contains("Update and restart") == true)

        // The exact regression: the serving GUI says false, but team work is
        // redirected to a capable daemon. Only the daemon snapshot may decide.
        host.sessionHostRemoteSockPath = "/run/user/501/term-meshd.sock"
        host.teamHostReadiness = .ready(TeamHostCapabilitySnapshot(
            endpoint: host.teamHostSpec!.hostKey, appVersion: "0.193.0",
            supportsPeerOwnedAgentHosting: true, supportsRemoteTeamRoute: true,
            looksLikeGUIPeerHost: false, redirectedFromServingEndpoint: true
        ))
        XCTAssertTrue(TeamAgentComposer.peerOwnedFallbackNotices(
            agents: [row("claude")], hosts: [host]
        ).isEmpty)
        XCTAssertFalse(TeamAgentComposer.blocksRemoteTeamCreation(
            agents: [row("claude")], hosts: [host], requiresDurableProject: true
        ))

        host.teamHostReadiness = .probing(host.teamHostSpec!.hostKey)
        XCTAssertEqual(TeamAgentComposer.peerOwnedFallbackNotices(
            agents: [row("claude")], hosts: [host]
        ).first?.reason, .checkingTeamHost)
        XCTAssertTrue(TeamAgentComposer.blocksRemoteTeamCreation(
            agents: [row("claude")], hosts: [host], requiresDurableProject: true
        ))

        host.teamHostReadiness = .unreachable(host.teamHostSpec!.hostKey)
        XCTAssertEqual(TeamAgentComposer.peerOwnedFallbackNotices(
            agents: [row("claude")], hosts: [host]
        ).first?.reason, .teamHostUnreachable)
    }

    @MainActor
    func test_peerOwnedAvailabilityUsesTheSameTeamEndpointSnapshotAsPreflight() {
        let endpoint = PeerPaneHostKey.ssh(
            target: "root@host", remoteSockPath: "/run/term-mesh/peer.sock", port: nil
        )
        XCTAssertEqual(TeamOrchestrator.peerOwnedAvailability(from: .init(
            endpoint: endpoint, appVersion: "0.200.0",
            supportsPeerOwnedAgentHosting: true, supportsRemoteTeamRoute: true,
            looksLikeGUIPeerHost: false, redirectedFromServingEndpoint: true
        )), .available)
        XCTAssertEqual(TeamOrchestrator.peerOwnedAvailability(from: .init(
            endpoint: endpoint, appVersion: "0.190.0",
            supportsPeerOwnedAgentHosting: false, supportsRemoteTeamRoute: true,
            looksLikeGUIPeerHost: false, redirectedFromServingEndpoint: true
        )), .blocked(.daemonTooOld))
        XCTAssertEqual(TeamOrchestrator.peerOwnedAvailability(from: .init(
            endpoint: endpoint, appVersion: "0.190.0",
            supportsPeerOwnedAgentHosting: true, supportsRemoteTeamRoute: false,
            looksLikeGUIPeerHost: false, redirectedFromServingEndpoint: true
        )), .blocked(.daemonTooOld))
        XCTAssertEqual(TeamOrchestrator.peerOwnedAvailability(from: .init(
            endpoint: endpoint, appVersion: "0.200.0",
            supportsPeerOwnedAgentHosting: false, supportsRemoteTeamRoute: true,
            looksLikeGUIPeerHost: true, redirectedFromServingEndpoint: false
        )), .blocked(.guiHostNoSessionOwner))

        let staleRouteSnapshot = TeamHostCapabilitySnapshot(
            endpoint: endpoint, appVersion: "0.190.0",
            supportsPeerOwnedAgentHosting: true, supportsRemoteTeamRoute: false,
            looksLikeGUIPeerHost: false, redirectedFromServingEndpoint: true
        )
        XCTAssertTrue(TeamOrchestrator.teamRouteAllowsFactory(
            .peerOwnedAgent, liveAvailability: .available,
            cachedSnapshot: staleRouteSnapshot
        ), "the live team-endpoint handshake wins over stale preflight cache")
        XCTAssertTrue(TeamOrchestrator.teamRouteAllowsFactory(
            .localNativeBridge, liveAvailability: .blocked(.daemonTooOld),
            cachedSnapshot: staleRouteSnapshot
        ), "SSH-owned Native has its own private reverse route")
        XCTAssertFalse(TeamOrchestrator.teamRouteAllowsFactory(
            .terminal, liveAvailability: .notApplicable,
            cachedSnapshot: staleRouteSnapshot
        ))
    }

    @MainActor
    func test_teamHostLaunchWaitRequiresBothLaunchMetadataAndResolvedRoute() {
        var host = Self.agentHostEntry()
        XCTAssertFalse(TeamOrchestrator.teamHostCanLaunch(host))

        let provenance = PeerHostEndpointProvenance(
            sshTarget: "root@jw-server", port: nil, identityFile: nil,
            remoteSocket: "/run/user/0/tm-peer.sock"
        )
        host.configuredEndpoint = provenance
        _ = host.acceptAuthenticatedHostCLIBinDirs(["/usr/local/bin"], provenance: provenance)
        XCTAssertTrue(host.isLaunchable)
        XCTAssertFalse(TeamOrchestrator.teamHostCanLaunch(host))

        host.sessionHostRemoteSockPath = ""
        XCTAssertFalse(
            TeamOrchestrator.teamHostCanLaunch(host),
            "the route answer alone is not an endpoint capability proof"
        )
        let endpoint = host.teamHostSpec!.hostKey
        host.teamHostReadiness = .ready(TeamHostCapabilitySnapshot(
            endpoint: endpoint, appVersion: "0.200.0",
            supportsPeerOwnedAgentHosting: true, supportsRemoteTeamRoute: true,
            looksLikeGUIPeerHost: false, redirectedFromServingEndpoint: false
        ))
        XCTAssertTrue(TeamOrchestrator.teamHostCanLaunch(host))
    }

    /// A remote worker reaches the owning team through the same scoped
    /// reverse route as a peer leader. Pointing TERMMESH_SOCKET at the remote
    /// daemon without these fields deterministically returns `no_app`.
    @MainActor
    func test_remoteNativeAgentEnvironmentCarriesScopedTeamRoute() {
        var grant = Termmesh_Peer_V1_TeamLeaderGrant()
        grant.grantID = Data(repeating: 0xab, count: PeerTeamLeader.grantIDBytes)
        grant.projectID = "name:mesh-test"
        grant.teamUuid = "team-uuid"
        grant.role = .leader
        grant.expiresAtUnixSecs = 123_456

        let env = TeamOrchestrator.remoteNativeAgentEnvironment(
            teamName: "mesh-test",
            agentName: "executor",
            agentType: "executor",
            agentCli: "codex",
            workspaceId: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
            socketPath: "/tmp/remote-term-mesh.sock",
            routeGrant: grant
        )

        XCTAssertEqual(env["TERMMESH_SOCKET"], "/tmp/remote-term-mesh.sock")
        XCTAssertEqual(env["TERMMESH_TEAM_NAME"], "mesh-test")
        XCTAssertEqual(env["TERMMESH_AGENT_NAME"], "executor")
        XCTAssertEqual(env["TERMMESH_LEADER_GRANT_ID"], String(repeating: "ab", count: 32))
        XCTAssertEqual(env["TERMMESH_LEADER_PROJECT_ID"], "name:mesh-test")
        XCTAssertEqual(env["TERMMESH_LEADER_TEAM_UUID"], "team-uuid")
        XCTAssertEqual(env["TERMMESH_LEADER_EXPIRES_AT"], "123456")
        XCTAssertEqual(env["TERMMESH_LEADER_PEER_ID"]?.count, 32)
    }

    @MainActor
    func test_peerOwnedAgentEnvironmentPreservesDaemonControlSocket() {
        let env = TeamOrchestrator.remoteNativeAgentEnvironment(
            teamName: "mesh-test",
            agentName: "executor",
            agentType: "executor",
            agentCli: "codex",
            workspaceId: UUID(),
            socketPath: nil
        )

        XCTAssertNil(env["TERMMESH_SOCKET"])
        XCTAssertNil(env["CMUX_SOCKET"])
    }

    @MainActor
    func test_sshOwnedAgentUsesPrivateReverseControlSocket() {
        let first = TeamOrchestrator.sshOwnedAgentReverseForward(
            agentInstanceID: "A1B2-C3D4",
            localControlSocket: "/tmp/term-mesh-debug-route.sock"
        )
        let second = TeamOrchestrator.sshOwnedAgentReverseForward(
            agentInstanceID: "FFFF-EEEE",
            localControlSocket: "/tmp/term-mesh-debug-route.sock"
        )

        XCTAssertEqual(first.local, "/tmp/term-mesh-debug-route.sock")
        XCTAssertEqual(first.remote, "/tmp/term-mesh-agent-route-a1b2-c3d4.sock")
        XCTAssertNotEqual(first.remote, second.remote)
        XCTAssertLessThan(first.remote.utf8.count, 104)
    }

    // MARK: - Transferable route file

    /// The environment names a path, and `tm-agent` reads the grant out of it
    /// on every invocation. That indirection is the whole fix: a second viewer
    /// adopting the project can replace the file, and cannot replace the
    /// environment of a process that is already running.
    @MainActor
    func test_remoteNativeAgentEnvironmentNamesTheTransferableRouteFile() {
        var grant = Termmesh_Peer_V1_TeamLeaderGrant()
        grant.grantID = Data(repeating: 0xab, count: PeerTeamLeader.grantIDBytes)
        grant.projectID = "name:mesh-test"
        grant.teamUuid = "team-uuid"
        grant.expiresAtUnixSecs = 123_456

        let env = TeamOrchestrator.remoteNativeAgentEnvironment(
            teamName: "mesh-test",
            agentName: "executor",
            agentType: "executor",
            agentCli: "codex",
            workspaceId: UUID(),
            socketPath: nil,
            routeGrant: grant,
            routeFilePath: "/home/agent/.term-mesh/agent-routes/abc.json"
        )

        XCTAssertEqual(
            env[TeamOrchestrator.remoteTeamRouteFileEnvName],
            "/home/agent/.term-mesh/agent-routes/abc.json"
        )
        XCTAssertEqual(
            env["TERMMESH_LEADER_GRANT_ID"],
            String(repeating: "ab", count: 32),
            "the frozen variables stay as the fallback for an older worker"
        )
    }

    @MainActor
    func test_remoteLeaderRouteFileNameIsDeterministicAndDistinctFromWorkers() {
        let first = TeamOrchestrator.remoteLeaderRouteFileName(
            teamUUID: "05AC84AA-0000-0000-0000-000000000000"
        )
        let second = TeamOrchestrator.remoteLeaderRouteFileName(
            teamUUID: "05AC84AA-0000-0000-0000-000000000000"
        )
        XCTAssertEqual(first, second)
        XCTAssertTrue(first.hasPrefix("leader-05ac84aa"))
        XCTAssertNotEqual(
            first,
            TeamOrchestrator.remoteAgentRouteFileName(agentInstanceID: "worker-1")
        )
    }

    @MainActor
    func test_collaborationRecoveryPlanReplacesOnlyDeadWorkersWhenLeaderIsLive() {
        let workspaceID = UUID()
        let leaderID = Data(repeating: 0x01, count: 16)
        let liveID = Data(repeating: 0x02, count: 16)
        let deadID = Data(repeating: 0x03, count: 16)
        func agent(_ name: String, _ instance: String, _ surface: Data) -> TeamOrchestrator.AgentMember {
            TeamOrchestrator.AgentMember(
                id: "\(name)@aic", agentInstanceId: instance, name: name,
                teamName: "aic", cli: "codex", launchCommand: "codex",
                model: "gpt-5.6-sol", agentType: name, color: "blue",
                instructions: "", workspaceId: workspaceID, panelId: UUID(),
                createdAt: Date(), remoteSurfaceID: surface,
                remoteSurfaceSpawned: true, remoteAgentSurface: true,
                hostKey: "ssh:mac-sub"
            )
        }
        var leader = Termmesh_Peer_V1_SurfaceInfo()
        leader.surfaceID = leaderID
        leader.attachable = true
        leader.foregroundBusyKnown = true
        leader.foregroundBusy = true
        var live = Termmesh_Peer_V1_SurfaceInfo()
        live.surfaceID = liveID
        live.surfaceType = "agent"
        live.attachable = true
        var dead = Termmesh_Peer_V1_SurfaceInfo()
        dead.surfaceID = deadID
        dead.surfaceType = "agent"
        dead.attachable = false

        let plan = TeamOrchestrator.collaborationRecoveryPlan(
            leaderSurfaceID: leaderID,
            agents: [agent("executor", "live", liveID), agent("reviewer", "dead", deadID)],
            surfaces: [leader, live, dead]
        )
        XCTAssertTrue(plan.leaderLive)
        XCTAssertEqual(plan.liveAgentCount, 1)
        XCTAssertEqual(plan.deadAgentInstanceIDs, ["dead"])
    }

    /// The roster is remote input, so two rows can share a surface id — the
    /// protobuf default empty Data included. Building the lookup with
    /// `Dictionary(uniqueKeysWithValues:)` trapped on that and took the app
    /// down inside the recovery path it was supposed to run.
    func test_collaborationRecoveryPlanSurvivesDuplicateSurfaceIDs() {
        let workspaceID = UUID()
        let leaderID = Data(repeating: 0x01, count: 16)
        let sharedID = Data(repeating: 0x02, count: 16)
        func agent(_ name: String, _ instance: String, _ surface: Data) -> TeamOrchestrator.AgentMember {
            TeamOrchestrator.AgentMember(
                id: "\(name)@aic", agentInstanceId: instance, name: name,
                teamName: "aic", cli: "codex", launchCommand: "codex",
                model: "gpt-5.6-sol", agentType: name, color: "blue",
                instructions: "", workspaceId: workspaceID, panelId: UUID(),
                createdAt: Date(), remoteSurfaceID: surface,
                remoteSurfaceSpawned: true, remoteAgentSurface: true,
                hostKey: "ssh:mac-sub"
            )
        }
        var leader = Termmesh_Peer_V1_SurfaceInfo()
        leader.surfaceID = leaderID
        leader.attachable = true
        leader.foregroundBusyKnown = true
        leader.foregroundBusy = true
        var first = Termmesh_Peer_V1_SurfaceInfo()
        first.surfaceID = sharedID
        first.surfaceType = "agent"
        first.attachable = true
        var duplicate = Termmesh_Peer_V1_SurfaceInfo()
        duplicate.surfaceID = sharedID
        duplicate.surfaceType = "agent"
        duplicate.attachable = false
        var empty = Termmesh_Peer_V1_SurfaceInfo()
        empty.surfaceType = "agent"
        var alsoEmpty = Termmesh_Peer_V1_SurfaceInfo()
        alsoEmpty.surfaceType = "agent"

        let plan = TeamOrchestrator.collaborationRecoveryPlan(
            leaderSurfaceID: leaderID,
            agents: [agent("executor", "shared", sharedID)],
            surfaces: [leader, first, duplicate, empty, alsoEmpty]
        )
        // First row wins, so the attachable one still counts as live.
        XCTAssertTrue(plan.leaderLive)
        XCTAssertEqual(plan.liveAgentCount, 1)
        XCTAssertEqual(plan.deadAgentInstanceIDs, [])
    }

    @MainActor
    func test_collaborationRecoveryPlanWithholdsWorkerReplacementWhenLeaderIsDead() {
        var leader = Termmesh_Peer_V1_SurfaceInfo()
        leader.surfaceID = Data(repeating: 0x01, count: 16)
        leader.attachable = true
        leader.foregroundBusyKnown = true
        leader.foregroundBusy = false
        let plan = TeamOrchestrator.collaborationRecoveryPlan(
            leaderSurfaceID: leader.surfaceID, agents: [], surfaces: [leader]
        )
        XCTAssertFalse(plan.leaderLive)
    }

    func test_collaborationLeaderRepairKeepsAuthoritativelyLiveLeader() {
        let leaderID = Data(repeating: 0x41, count: 16)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = leaderID
        surface.foregroundBusyKnown = true
        surface.foregroundBusy = true
        let remote = RemoteTeamSummary(
            name: "xm", teamUUID: "uuid", workingDirectory: "/work/xm",
            projectRootPath: nil, agentNames: [], projectID: "team:uuid",
            leaderSurfaceID: leaderID, leaderCLI: "codex",
            leaderModel: "gpt-5.6-sol", leaderProcessActive: true,
            leaderProcessActiveKnown: true
        )

        XCTAssertEqual(
            TeamOrchestrator.collaborationLeaderRepairDecision(
                remoteTeam: remote, surfaces: [surface]
            ),
            .keepExisting
        )
    }

    func test_collaborationLeaderRepairBootstrapsMissingOrInactiveLeader() {
        let leaderID = Data(repeating: 0x42, count: 16)
        var inactiveSurface = Termmesh_Peer_V1_SurfaceInfo()
        inactiveSurface.surfaceID = leaderID
        inactiveSurface.foregroundBusyKnown = true
        inactiveSurface.foregroundBusy = false
        let inactive = RemoteTeamSummary(
            name: "xm", teamUUID: "uuid", workingDirectory: "/work/xm",
            projectRootPath: nil, agentNames: [], projectID: "team:uuid",
            leaderSurfaceID: leaderID, leaderProcessActive: false,
            leaderProcessActiveKnown: true
        )

        XCTAssertEqual(
            TeamOrchestrator.collaborationLeaderRepairDecision(
                remoteTeam: inactive, surfaces: [inactiveSurface]
            ),
            .bootstrapReplacement
        )
        XCTAssertEqual(
            TeamOrchestrator.collaborationLeaderRepairDecision(
                remoteTeam: inactive, surfaces: []
            ),
            .bootstrapReplacement
        )
    }

    func test_collaborationLeaderRepairNeverBootstrapsUnknownRoster() {
        XCTAssertEqual(
            TeamOrchestrator.collaborationLeaderRepairDecision(
                remoteTeam: nil, surfaces: []
            ),
            .deferUntilAuthoritative
        )

        let leaderID = Data(repeating: 0x43, count: 16)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = leaderID
        let unknown = RemoteTeamSummary(
            name: "xm", teamUUID: "uuid", workingDirectory: "/work/xm",
            projectRootPath: nil, agentNames: [], projectID: "team:uuid",
            leaderSurfaceID: leaderID
        )
        XCTAssertEqual(
            TeamOrchestrator.collaborationLeaderRepairDecision(
                remoteTeam: unknown, surfaces: [surface]
            ),
            .deferUntilAuthoritative
        )
    }

    func test_collaborationLeaderRepairRequiresOneExactRemoteProject() {
        let first = RemoteTeamSummary(
            name: "xm", teamUUID: "uuid", workingDirectory: "/work/xm",
            projectRootPath: nil, agentNames: [], projectID: "team:uuid"
        )
        let duplicate = RemoteTeamSummary(
            name: "xm copy", teamUUID: "uuid", workingDirectory: "/other",
            projectRootPath: nil, agentNames: [], projectID: "team:uuid"
        )
        XCTAssertNil(TeamOrchestrator.exactCollaborationRemoteTeam(
            in: [], teamUUID: "uuid", projectID: "team:uuid"
        ))
        XCTAssertEqual(
            TeamOrchestrator.exactCollaborationRemoteTeam(
                in: [first], teamUUID: "uuid", projectID: "team:uuid"
            ),
            first
        )
        XCTAssertNil(TeamOrchestrator.exactCollaborationRemoteTeam(
            in: [first, duplicate], teamUUID: "uuid", projectID: "team:uuid"
        ))
    }

    func test_collaborationLeaderRepairIgnoresStaleLocalRelayState() {
        let leaderID = Data(repeating: 0x44, count: 16)
        let missing = RemoteTeamSummary(
            name: "xm", teamUUID: "uuid", workingDirectory: "/work/xm",
            projectRootPath: nil, agentNames: [], projectID: "team:uuid",
            leaderSurfaceID: leaderID, leaderProcessActive: false,
            leaderProcessActiveKnown: true
        )
        XCTAssertEqual(
            TeamOrchestrator.collaborationLeaderRepairDecision(
                remoteTeam: missing, surfaces: [], localLeaderRelayStarted: true
            ),
            .bootstrapReplacement
        )
    }

    func test_collaborationLeaderLaunchMetadataUsesRosterAndLegacyFallback() {
        XCTAssertEqual(
            TeamOrchestrator.collaborationLeaderLaunchMetadata(
                remoteCLI: "codex", remoteModel: "gpt-5.6-sol"
            ),
            .init(cli: "codex", model: "gpt-5.6-sol")
        )
        XCTAssertEqual(
            TeamOrchestrator.collaborationLeaderLaunchMetadata(
                remoteCLI: "", remoteModel: ""
            ),
            .init(cli: "claude", model: "opus")
        )
        XCTAssertEqual(
            TeamOrchestrator.collaborationLeaderLaunchMetadata(
                remoteCLI: "adopted", remoteModel: ""
            ),
            .init(cli: "claude", model: "opus")
        )
    }

    func test_remoteTeamSummaryPreservesLeaderLaunchMetadata() {
        var proto = Termmesh_Peer_V1_Team()
        proto.name = "xm"
        proto.teamUuid = "uuid"
        proto.leaderCli = "codex"
        proto.leaderModel = "gpt-5.6-sol"
        let summary = RemoteHostStore.remoteTeamSummary(proto)
        XCTAssertEqual(summary.leaderCLI, "codex")
        XCTAssertEqual(summary.leaderModel, "gpt-5.6-sol")
    }

    func test_collaborationReplacementConfirmationUsesNewManagedSurfaceDuringManifestLag() {
        let staleManifestID = Data(repeating: 0x45, count: 16)
        let replacementID = Data(repeating: 0x46, count: 16)
        var replacement = Termmesh_Peer_V1_SurfaceInfo()
        replacement.surfaceID = replacementID
        replacement.attachable = true
        replacement.foregroundBusyKnown = true
        replacement.foregroundBusy = true

        let confirmed = TeamOrchestrator.confirmedReplacementLeaderSurfaceID(
                manifestLeaderSurfaceID: staleManifestID,
                managedLeaderSurfaceID: replacementID,
                surfaces: [replacement]
        )
        XCTAssertEqual(confirmed, replacementID)
        XCTAssertTrue(TeamOrchestrator.collaborationRecoveryPlan(
            leaderSurfaceID: confirmed, agents: [], surfaces: [replacement]
        ).leaderLive)
    }

    func test_collaborationReusesOnlyExactLiveManagedReplacement() {
        let manifestID = Data(repeating: 0x61, count: 16)
        let managedID = Data(repeating: 0x62, count: 16)
        let record = ManagedPeerSurfaceStore.Record(
            hostKey: "ssh:mac-sub",
            surfaceIDBase64: managedID.base64EncodedString(),
            teamName: "xm", role: "leader",
            workingDirectory: "/work/xm", createdAt: Date(),
            teamUUID: "uuid", projectID: "team:uuid"
        )
        var managed = Termmesh_Peer_V1_SurfaceInfo()
        managed.surfaceID = managedID
        managed.attachable = true
        managed.foregroundBusyKnown = true
        managed.foregroundBusy = true
        XCTAssertEqual(
            TeamOrchestrator.recoverableManagedLeaderSurfaceID(
                manifestLeaderSurfaceID: manifestID,
                managedRecords: [record], teamName: "xm", teamUUID: "uuid",
                projectID: "team:uuid", workingDirectory: "/work/xm",
                surfaces: [managed]
            ),
            managedID
        )
        XCTAssertNil(TeamOrchestrator.recoverableManagedLeaderSurfaceID(
            manifestLeaderSurfaceID: managedID,
            managedRecords: [record], teamName: "xm", teamUUID: "uuid",
            projectID: "team:uuid", workingDirectory: "/work/xm",
            surfaces: [managed]
        ))
        managed.foregroundBusy = false
        XCTAssertNil(TeamOrchestrator.recoverableManagedLeaderSurfaceID(
            manifestLeaderSurfaceID: manifestID,
            managedRecords: [record], teamName: "xm", teamUUID: "uuid",
            projectID: "team:uuid", workingDirectory: "/work/xm",
            surfaces: [managed]
        ))
        managed.foregroundBusy = true
        let otherID = Data(repeating: 0x63, count: 16)
        var other = Termmesh_Peer_V1_SurfaceInfo()
        other.surfaceID = otherID
        other.attachable = true
        other.foregroundBusyKnown = true
        other.foregroundBusy = true
        let otherRecord = ManagedPeerSurfaceStore.Record(
            hostKey: "ssh:mac-sub", surfaceIDBase64: otherID.base64EncodedString(),
            teamName: "xm", role: "leader", workingDirectory: "/work/xm",
            createdAt: Date(), teamUUID: "uuid", projectID: "team:uuid"
        )
        XCTAssertNil(TeamOrchestrator.recoverableManagedLeaderSurfaceID(
            manifestLeaderSurfaceID: manifestID,
            managedRecords: [record, otherRecord], teamName: "xm", teamUUID: "uuid",
            projectID: "team:uuid", workingDirectory: "/work/xm",
            surfaces: [managed, other]
        ))
    }

    @MainActor
    func test_managedLeaderRecordDecodesLegacyIdentityAsUnknown() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "hostKey": "ssh:mac-sub",
            "surfaceIDBase64": Data(repeating: 0x64, count: 16).base64EncodedString(),
            "teamName": "xm", "role": "leader",
            "workingDirectory": "/work/xm",
            "createdAt": 0.0,
        ])
        let record = try JSONDecoder().decode(
            ManagedPeerSurfaceStore.Record.self, from: data
        )
        XCTAssertNil(record.teamUUID)
        XCTAssertNil(record.projectID)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = try XCTUnwrap(record.surfaceID)
        surface.attachable = true
        surface.foregroundBusyKnown = true
        surface.foregroundBusy = true
        XCTAssertNil(TeamOrchestrator.recoverableManagedLeaderSurfaceID(
            manifestLeaderSurfaceID: Data(repeating: 0x65, count: 16),
            managedRecords: [record], teamName: "xm", teamUUID: "uuid",
            projectID: "team:uuid", workingDirectory: "/work/xm",
            surfaces: [surface]
        ))
        XCTAssertEqual(TeamOrchestrator.legacyManagedLeaderCandidateSurfaceID(
            manifestLeaderSurfaceID: Data(repeating: 0x65, count: 16),
            managedRecords: [record], teamName: "xm",
            workingDirectory: "/work/xm", surfaces: [surface]
        ), record.surfaceID)
        let script = TeamOrchestrator.legacyManagedLeaderIdentityProofScript()
        XCTAssertFalse(script.contains("TERMMESH_SURFACE_ID="))
        XCTAssertFalse(script.contains("TERMMESH_LEADER_TEAM_UUID=uuid"))
        XCTAssertFalse(script.contains("TERMMESH_LEADER_GRANT_ID"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        input.fileHandleForWriting.write(
            TeamOrchestrator.legacyManagedLeaderIdentityProofInput(
                surfaceID: try XCTUnwrap(record.surfaceID), teamUUID: "uuid"
            )
        )
        try input.fileHandleForWriting.close()
        let result = String(
            decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(result, "0", "the verifier must not match its own command")
    }

    @MainActor
    func test_collaborationControlSocketUsesMeasuredOrSiblingPathOnly() {
        var measured = PeerHostHealthBaseline()
        measured.controlPath = "/srv/term-mesh/control.sock"
        measured.controlPathPresent = true
        measured.peerPath = "/run/term-mesh/tm-peer.sock"
        measured.peerPathPresent = true
        XCTAssertEqual(
            TeamOrchestrator.collaborationControlSocketPath(
                peerSocketPath: "/run/term-mesh/tm-peer.sock", health: measured
            ),
            "/srv/term-mesh/control.sock"
        )
        measured.peerPath = "/run/term-mesh/other-peer.sock"
        XCTAssertEqual(
            TeamOrchestrator.collaborationControlSocketPath(
                peerSocketPath: "/run/term-mesh/tm-peer.sock", health: measured
            ),
            "/run/term-mesh/term-meshd.sock",
            "health from another daemon must not redirect verification"
        )
        XCTAssertEqual(
            TeamOrchestrator.collaborationControlSocketPath(
                peerSocketPath: "/private/tmp/term-meshd-peer.sock", health: nil
            ),
            "/private/tmp/term-meshd.sock"
        )
        XCTAssertEqual(
            TeamOrchestrator.collaborationControlSocketPath(
                peerSocketPath: "/run/term-mesh/tm-peer.sock", health: nil
            ),
            "/run/term-mesh/term-meshd.sock"
        )
        XCTAssertNil(
            TeamOrchestrator.collaborationControlSocketPath(
                peerSocketPath: "/tmp/unrelated.sock", health: nil
            )
        )
    }

    func test_collaborationPeerSocketUsesOnlyAuthenticatedTeamEndpoint() {
        XCTAssertEqual(
            TeamOrchestrator.collaborationPeerSocketPath(
                teamHostKey: .direct(sockPath: "/owner/term-meshd-peer.sock")
            ),
            "/owner/term-meshd-peer.sock"
        )
        XCTAssertEqual(
            TeamOrchestrator.collaborationPeerSocketPath(
                teamHostKey: .ssh(
                    target: "mac-sub",
                    remoteSockPath: "/var/folders/owner/term-meshd-peer.sock",
                    port: nil
                )
            ),
            "/var/folders/owner/term-meshd-peer.sock"
        )
        XCTAssertNil(TeamOrchestrator.collaborationPeerSocketPath(teamHostKey: nil))
        XCTAssertNil(TeamOrchestrator.collaborationPeerSocketPath(
            teamHostKey: .ssh(target: "mac-sub", remoteSockPath: "", port: nil)
        ))
    }

    @MainActor
    func test_collaborationRouteVerificationScriptUsesRouteFileWithoutBearer() {
        let script = TeamOrchestrator.remoteCollaborationRouteVerificationScript(
            teamName: "xm",
            teamUUID: "A70D3DBC-8167-4112-88DD-FFAEFF54DCC6",
            controlSocketPath: "/private/tmp/term-meshd.sock",
            hostBinDirs: ["/Applications/term-mesh.app/Contents/Resources/bin"]
        )
        XCTAssertTrue(script.contains("leader-a70d3dbc-8167-4112-88dd-ffaeff54dcc6.json"))
        XCTAssertTrue(script.contains("TERMMESH_LEADER_ROUTE_FILE="))
        XCTAssertTrue(script.contains("TERMMESH_RPC_TIMEOUT=20"))
        // `serviceAccountCommand` re-quotes the inner shell, so the exact
        // apostrophe spelling is intentionally not part of this contract.
        XCTAssertTrue(script.contains("--team"))
        XCTAssertTrue(script.contains("xm"))
        XCTAssertTrue(script.contains("status"))
        XCTAssertTrue(script.contains("__TERMMESH_COLLABORATION_ROUTE_RESULT__="))
        XCTAssertTrue(script.contains("__TERMMESH_COLLABORATION_ROUTE_EXIT__="))
        XCTAssertFalse(script.contains("grant_id_hex"), "the bearer stays in the route file")
    }

    @MainActor
    func test_collaborationRouteVerificationCanProbeStagedCandidateBeforeCommit() {
        let candidate =
            "/srv/agent/.term-mesh/agent-routes/.tx.42/leader-team-uuid.json.new"
        let script = TeamOrchestrator.remoteCollaborationRouteVerificationScript(
            teamName: "xm",
            teamUUID: "team-uuid",
            controlSocketPath: "/run/term-mesh/term-meshd.sock",
            hostBinDirs: [],
            routeFilePath: candidate
        )
        XCTAssertTrue(script.contains(candidate))
        XCTAssertFalse(
            script.contains("$HOME/.term-mesh/agent-routes/leader-team-uuid.json"),
            "candidate verification must not read or replace the canonical route"
        )
    }

    @MainActor
    func test_collaborationRouteVerificationParserRequiresExactProxiedTeam() throws {
        func output(team: String = "xm", proxied: Bool = true) throws -> String {
            let value: [String: Any] = [
                "ok": true,
                "remote_leader_proxy": proxied,
                "result": [
                    "team_name": team,
                ],
            ]
            let data = try JSONSerialization.data(withJSONObject: value)
            return "noise\n" + TeamOrchestrator.collaborationRouteVerificationMarker
                + data.base64EncodedString() + "\n"
        }

        XCTAssertTrue(TeamOrchestrator.parseRemoteCollaborationRouteVerification(
            try output(), expectedTeamName: "xm"
        ))
        XCTAssertFalse(TeamOrchestrator.parseRemoteCollaborationRouteVerification(
            try output(team: "other"), expectedTeamName: "xm"
        ))
        XCTAssertFalse(TeamOrchestrator.parseRemoteCollaborationRouteVerification(
            try output(proxied: false), expectedTeamName: "xm"
        ))
        XCTAssertFalse(TeamOrchestrator.parseRemoteCollaborationRouteVerification(
            "not a marker", expectedTeamName: "xm"
        ))
    }

    @MainActor
    func test_collaborationRouteVerificationFailurePreservesExitAndBoundedDetail() {
        let detail = Data("peer leader command timed out".utf8).base64EncodedString()
        let output = TeamOrchestrator.collaborationRouteVerificationMarker + detail + "\n"
            + TeamOrchestrator.collaborationRouteVerificationExitMarker + "1\n"
        XCTAssertEqual(
            TeamOrchestrator.remoteCollaborationRouteVerificationFailure(output),
            "leader route exited 1: peer leader command timed out"
        )
    }

    @MainActor
    func test_collaborationRecoveryReportClaimsSuccessOnlyAfterRouteVerification() {
        let unverified = TeamOrchestrator.CollaborationRecoveryReport(
            routeRepaired: true, leaderLive: true, liveAgents: 4,
            replacedAgents: [], failedAgents: [],
            verificationFailure: "peer leader command timed out"
        )
        XCTAssertFalse(unverified.succeeded)
        XCTAssertTrue(unverified.message.contains("verification failed"))

        let rolledBack = TeamOrchestrator.CollaborationRecoveryReport(
            routeRepaired: false, leaderLive: true, liveAgents: 4,
            replacedAgents: [], failedAgents: [],
            verificationFailure: "wrong daemon"
        )
        XCTAssertFalse(rolledBack.succeeded)
        XCTAssertTrue(rolledBack.message.contains("rolled back"))

        let verified = TeamOrchestrator.CollaborationRecoveryReport(
            routeRepaired: true, routeVerified: true,
            leaderLive: true, liveAgents: 4,
            replacedAgents: [], failedAgents: []
        )
        XCTAssertTrue(verified.succeeded)
        XCTAssertTrue(verified.message.contains("Collaboration verified"))
    }

    @MainActor
    func test_remoteLeaderLaunchExportsRefreshableRouteAndScopedIdentity() {
        var grant = Termmesh_Peer_V1_TeamLeaderGrant()
        grant.grantID = Data(repeating: 0xab, count: PeerTeamLeader.grantIDBytes)
        grant.projectID = "team:05AC84AA"
        grant.teamUuid = "05AC84AA"
        grant.expiresAtUnixSecs = 4_102_444_800
        let command = TeamOrchestrator.remoteLeaderCommand(
            cli: "codex", model: "", teamName: "aic",
            workingDirectory: "/tmp/aic", grant: grant,
            leaderRequestToken: "request-token",
            routeFilePath: "/srv/agent/.term-mesh/agent-routes/leader-05ac84aa.json",
            leaderSessionID: "leader-session"
        )
        XCTAssertTrue(command.contains("TERMMESH_LEADER_ROUTE_FILE"))
        XCTAssertTrue(command.contains("leader-05ac84aa.json"))
        XCTAssertTrue(command.contains("TERMMESH_LEADER_SESSION_ID"))
        XCTAssertTrue(command.contains("leader-session"))
    }

    @MainActor
    func test_remoteRouteFileEnvironmentIsOmittedWhenNothingWasStaged() {
        var grant = Termmesh_Peer_V1_TeamLeaderGrant()
        grant.grantID = Data(repeating: 0xab, count: PeerTeamLeader.grantIDBytes)
        grant.projectID = "name:mesh-test"
        grant.teamUuid = "team-uuid"

        for staged in [nil, "", "relative/path.json", "$HOME/route.json"] as [String?] {
            let env = TeamOrchestrator.remoteNativeAgentEnvironment(
                teamName: "mesh-test",
                agentName: "executor",
                agentType: "executor",
                agentCli: "codex",
                workspaceId: UUID(),
                socketPath: nil,
                routeGrant: grant,
                routeFilePath: staged
            )
            XCTAssertNil(
                env[TeamOrchestrator.remoteTeamRouteFileEnvName],
                "\(staged ?? "nil") is not a path tm-agent can open"
            )
        }
    }

    /// The adopting app has the roster, not the launch, so the path has to be
    /// a pure function of the agent instance id — and sanitised, because an
    /// instance id must not be able to name a file of its choosing.
    @MainActor
    func test_remoteAgentRouteFileNameIsDeterministicAndSanitised() {
        XCTAssertEqual(
            TeamOrchestrator.remoteAgentRouteFileName(agentInstanceID: "A1B2-C3D4"),
            "a1b2-c3d4.json"
        )
        XCTAssertEqual(
            TeamOrchestrator.remoteAgentRouteFileName(agentInstanceID: "A1B2-C3D4"),
            TeamOrchestrator.remoteAgentRouteFileName(agentInstanceID: "a1b2-c3d4")
        )
        XCTAssertEqual(
            TeamOrchestrator.remoteAgentRouteFileName(
                agentInstanceID: "../../etc/pass wd;rm -rf /"
            ),
            "etcpasswdrm-rf.json",
            "no separator, no space, and no shell metacharacter survives"
        )
        let long = TeamOrchestrator.remoteAgentRouteFileName(
            agentInstanceID: String(repeating: "a", count: 200)
        )
        XCTAssertEqual(long.count, 48 + ".json".count)
    }

    /// Exactly the object `remote_leader_route_from_file` in tm_agent.rs
    /// parses. A renamed or retyped field here is a route the worker silently
    /// refuses, falling back to the dead environment grant.
    @MainActor
    func test_routeFilePayloadMatchesTheFieldsTmAgentParses() throws {
        var grant = Termmesh_Peer_V1_TeamLeaderGrant()
        grant.grantID = Data(repeating: 0xcd, count: PeerTeamLeader.grantIDBytes)
        grant.projectID = "name:mesh-test"
        grant.teamUuid = "team-uuid"
        grant.expiresAtUnixSecs = 4_102_444_800

        let payload = TeamOrchestrator.remoteAgentRouteFilePayload(grant)
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: payload) as? [String: Any]
        )

        XCTAssertEqual(object["grant_id_hex"] as? String, String(repeating: "cd", count: 32))
        XCTAssertEqual(object["project_id"] as? String, "name:mesh-test")
        XCTAssertEqual(object["team_uuid"] as? String, "team-uuid")
        XCTAssertEqual(object["expires_at_unix_secs"] as? UInt64, 4_102_444_800)
        XCTAssertEqual((object["target_peer_id_hex"] as? String)?.count, 32)
    }

    /// A bearer in the remote command line would sit in `ps` output and in
    /// shell history on a machine this app does not own.
    @MainActor
    func test_routeStagingScriptCarriesNoSecretAndReplacesAtomically() {
        let script = TeamOrchestrator.remoteAgentRouteStagingScript(
            agentInstanceID: "A1B2-C3D4"
        )

        XCTAssertTrue(script.contains("cat > \"$tmp\""), "the grant arrives on stdin")
        XCTAssertTrue(script.contains("mv -f \"$tmp\" \"$path\""), "rename, never truncate")
        XCTAssertTrue(script.contains("chmod 600 \"$tmp\""))
        XCTAssertTrue(script.contains("chmod 700 \"$dir\""))
        XCTAssertTrue(script.contains("umask 077"))
        XCTAssertTrue(script.contains("a1b2-c3d4.json"))
        XCTAssertTrue(
            script.contains("/bin/sh -c "),
            "the service-account wrapper must force sh for csh or fish login accounts"
        )
        XCTAssertFalse(
            script.lowercased().contains("grant_id"),
            "no part of the grant may appear in the remote argv"
        )
    }

    @MainActor
    func test_adoptedRouteBatchStagesEverythingBeforeCommitAndRollsBackPartialMoves() {
        // The batch helper is remote I/O, but its security boundary is the
        // generated transaction: decode every route first, back up every live
        // file, then move, with an EXIT trap restoring partial commits. Keep
        // those ordering tokens pinned so a later simplification cannot return
        // to one-worker-at-a-time replacement.
        let body = TeamOrchestrator.adoptedRemoteAgentRouteTransactionScript()
        let decode = body.range(of: "base64 $flag >")
        XCTAssertNotNil(decode)
        XCTAssertFalse(body.contains("mv -f \"$p\" \"$dir/$n\""))
        XCTAssertTrue(body.contains("trap cleanup EXIT HUP INT TERM"))
        XCTAssertTrue(body.contains("$tx/$n.base"))
        XCTAssertTrue(body.contains("__TERMMESH_ROUTE_DIR__="))
    }

    @MainActor
    func test_adoptedRouteTransactionCommitsLeaderAndWorkersAsOneBatch() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-route-all-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", TeamOrchestrator.adoptedRemoteAgentRouteTransactionScript(),
        ]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(
            Data("leader-team.json\tbGVhZGVy\nworker.json\td29ya2Vy\n".utf8)
        )
        try input.fileHandleForWriting.close()
        let stagedOutput = String(
            decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self
        )
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let transaction = try XCTUnwrap(
            TeamOrchestrator.parseAdoptedRouteTransaction(stagedOutput)
        )
        let commit = Process()
        commit.executableURL = URL(fileURLWithPath: "/bin/sh")
        commit.arguments = [
            "-c", try XCTUnwrap(TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
                transaction: transaction, commit: true
            )),
        ]
        commit.environment = process.environment
        try commit.run()
        commit.waitUntilExit()
        let directory = home.appendingPathComponent(".term-mesh/agent-routes")
        XCTAssertEqual(
            try String(contentsOf: directory.appendingPathComponent("leader-team.json")),
            "leader"
        )
        XCTAssertEqual(
            try String(contentsOf: directory.appendingPathComponent("worker.json")),
            "worker"
        )
    }

    @MainActor
    func test_adoptedRouteFinishTargetsTheValidatedTransactionDirectory() {
        let rollback = TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
            transaction: ".tx.1234", commit: false
        )
        let commit = TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
            transaction: ".tx.1234", commit: true
        )
        XCTAssertNotNil(rollback)
        XCTAssertTrue(rollback?.contains("tx=\"$dir/.tx.1234\"") == true)
        XCTAssertTrue(
            rollback?.contains("mv -f \"$tx/$n.old\" \"$dir/$n\"") == true
        )
        XCTAssertTrue(commit?.contains("mv -f \"$p\" \"$dir/$n\"") == true)
        XCTAssertTrue(commit?.contains("cmp -s \"$tx/$n.base\" \"$dir/$n\"") == true)
        XCTAssertTrue(commit?.contains("$tx/$n.installed") == true)
        XCTAssertTrue(commit?.contains("[ -f \"$tx/committed.done\" ] && exit 0") == true)
        XCTAssertTrue(commit?.contains("[ -d \"$tx\" ] || exit 67") == true)
        XCTAssertTrue(
            TeamOrchestrator.adoptedRemoteAgentRouteFinalizeScript(
                transaction: ".tx.1234"
            )?.contains(": > \"$tx.done\"; rm -rf \"$tx\"") == true
        )
        XCTAssertNil(
            TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
                transaction: "../routes", commit: false
            )
        )
    }

    @MainActor
    func test_adoptedRouteMarkersRequireSafeTransactionAndAbsoluteDirectory() {
        let output = "noise\n__TERMMESH_ROUTE_TX__=.tx.42\n"
            + "__TERMMESH_ROUTE_DIR__=/srv/agent/.term-mesh/agent-routes\n"
        XCTAssertEqual(TeamOrchestrator.parseAdoptedRouteTransaction(output), ".tx.42")
        XCTAssertEqual(
            TeamOrchestrator.parseAdoptedRouteDirectory(output),
            "/srv/agent/.term-mesh/agent-routes"
        )
        XCTAssertNil(
            TeamOrchestrator.parseAdoptedRouteDirectory(
                "__TERMMESH_ROUTE_DIR__=relative/routes\n"
            )
        )
    }

    @MainActor
    func test_adoptedRouteTransactionCanRestoreThePreviousLiveRoute() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-route-tx-\(UUID().uuidString)")
        let directory = home.appendingPathComponent(".term-mesh/agent-routes")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: home) }
        let live = directory.appendingPathComponent("worker.json")
        try Data("old".utf8).write(to: live)

        let staged = Process()
        staged.executableURL = URL(fileURLWithPath: "/bin/sh")
        staged.arguments = ["-c", TeamOrchestrator.adoptedRemoteAgentRouteTransactionScript()]
        staged.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let input = Pipe()
        let output = Pipe()
        staged.standardInput = input
        staged.standardOutput = output
        staged.standardError = Pipe()
        try staged.run()
        input.fileHandleForWriting.write(Data("worker.json\tdGVzdA==\n".utf8))
        try input.fileHandleForWriting.close()
        let stagedOutput = String(
            decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self
        )
        staged.waitUntilExit()
        XCTAssertEqual(staged.terminationStatus, 0)
        XCTAssertEqual(try Data(contentsOf: live), Data("old".utf8))

        let transaction = try XCTUnwrap(
            TeamOrchestrator.parseAdoptedRouteTransaction(stagedOutput)
        )
        let rollback = Process()
        rollback.executableURL = URL(fileURLWithPath: "/bin/sh")
        rollback.arguments = [
            "-c",
            try XCTUnwrap(
                TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
                    transaction: transaction, commit: false
                )
            ),
        ]
        rollback.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        try rollback.run()
        rollback.waitUntilExit()
        XCTAssertEqual(rollback.terminationStatus, 0)
        XCTAssertEqual(try Data(contentsOf: live), Data("old".utf8))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(transaction).path
            )
        )
    }

    @MainActor
    func test_adoptedRouteCommitMovesPreparedBytesOnlyAtCommitTime() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-route-commit-\(UUID().uuidString)")
        let directory = home.appendingPathComponent(".term-mesh/agent-routes")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: home) }
        let live = directory.appendingPathComponent("worker.json")
        try Data("old".utf8).write(to: live)

        let staged = Process()
        staged.executableURL = URL(fileURLWithPath: "/bin/sh")
        staged.arguments = ["-c", TeamOrchestrator.adoptedRemoteAgentRouteTransactionScript()]
        staged.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let input = Pipe()
        let output = Pipe()
        staged.standardInput = input
        staged.standardOutput = output
        staged.standardError = Pipe()
        try staged.run()
        input.fileHandleForWriting.write(Data("worker.json\tdGVzdA==\n".utf8))
        try input.fileHandleForWriting.close()
        let stagedOutput = String(
            decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self
        )
        staged.waitUntilExit()
        XCTAssertEqual(staged.terminationStatus, 0)
        XCTAssertEqual(try Data(contentsOf: live), Data("old".utf8))

        let transaction = try XCTUnwrap(
            TeamOrchestrator.parseAdoptedRouteTransaction(stagedOutput)
        )
        let stagedCandidate = directory
            .appendingPathComponent(transaction)
            .appendingPathComponent("worker.json.new")
        XCTAssertEqual(try Data(contentsOf: stagedCandidate), Data("test".utf8))
        XCTAssertEqual(
            try Data(contentsOf: live), Data("old".utf8),
            "candidate verification must happen while the canonical route remains old"
        )
        let commit = Process()
        commit.executableURL = URL(fileURLWithPath: "/bin/sh")
        commit.arguments = [
            "-c",
            try XCTUnwrap(
                TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
                    transaction: transaction, commit: true
                )
            ),
        ]
        commit.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        try commit.run()
        commit.waitUntilExit()
        XCTAssertEqual(commit.terminationStatus, 0)
        XCTAssertEqual(try Data(contentsOf: live), Data("test".utf8))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(transaction).path
            )
        )

        let retry = Process()
        retry.executableURL = URL(fileURLWithPath: "/bin/sh")
        retry.arguments = [
            "-c",
            try XCTUnwrap(
                TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
                    transaction: transaction, commit: true
                )
            ),
        ]
        retry.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        try retry.run()
        retry.waitUntilExit()
        XCTAssertEqual(retry.terminationStatus, 0)
        XCTAssertEqual(try Data(contentsOf: live), Data("test".utf8))

        let rollback = Process()
        rollback.executableURL = URL(fileURLWithPath: "/bin/sh")
        rollback.arguments = [
            "-c",
            try XCTUnwrap(TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
                transaction: transaction, commit: false
            )),
        ]
        rollback.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        try rollback.run()
        rollback.waitUntilExit()
        XCTAssertEqual(rollback.terminationStatus, 0)
        XCTAssertEqual(try Data(contentsOf: live), Data("old".utf8))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(transaction).path
            )
        )
    }

    @MainActor
    func test_adoptedRouteFinalizeDiscardsRollbackStateAfterCommit() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-route-finalize-\(UUID().uuidString)")
        let directory = home.appendingPathComponent(".term-mesh/agent-routes")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: home) }
        let live = directory.appendingPathComponent("worker.json")
        try Data("old".utf8).write(to: live)

        let staged = Process()
        staged.executableURL = URL(fileURLWithPath: "/bin/sh")
        staged.arguments = ["-c", TeamOrchestrator.adoptedRemoteAgentRouteTransactionScript()]
        staged.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let input = Pipe()
        let output = Pipe()
        staged.standardInput = input
        staged.standardOutput = output
        try staged.run()
        input.fileHandleForWriting.write(Data("worker.json\tdGVzdA==\n".utf8))
        try input.fileHandleForWriting.close()
        let stagedOutput = String(
            decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self
        )
        staged.waitUntilExit()
        let transaction = try XCTUnwrap(
            TeamOrchestrator.parseAdoptedRouteTransaction(stagedOutput)
        )
        for script in [
            TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
                transaction: transaction, commit: true
            ),
            TeamOrchestrator.adoptedRemoteAgentRouteFinalizeScript(
                transaction: transaction
            ),
        ] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", try XCTUnwrap(script)]
            process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        XCTAssertEqual(try Data(contentsOf: live), Data("test".utf8))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(transaction).path
            )
        )
    }

    @MainActor
    func test_adoptedRouteCASRejectsStaleCommitAndRollbackCannotClobberNewerWriter() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-route-cas-\(UUID().uuidString)")
        let directory = home.appendingPathComponent(".term-mesh/agent-routes")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: home) }
        let live = directory.appendingPathComponent("worker.json")
        try Data("old".utf8).write(to: live)
        let environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]

        func run(_ script: String, input: String? = nil) throws -> (Int32, String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
            process.environment = environment
            let output = Pipe()
            process.standardOutput = output
            process.standardError = Pipe()
            if let input {
                let pipe = Pipe()
                process.standardInput = pipe
                try process.run()
                pipe.fileHandleForWriting.write(Data(input.utf8))
                try pipe.fileHandleForWriting.close()
            } else {
                try process.run()
            }
            let text = String(
                decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self
            )
            process.waitUntilExit()
            return (process.terminationStatus, text)
        }

        func stage(_ bytes: String) throws -> String {
            let encoded = Data(bytes.utf8).base64EncodedString()
            let result = try run(
                TeamOrchestrator.adoptedRemoteAgentRouteTransactionScript(),
                input: "worker.json\t\(encoded)\n"
            )
            XCTAssertEqual(result.0, 0)
            return try XCTUnwrap(
                TeamOrchestrator.parseAdoptedRouteTransaction(result.1)
            )
        }

        let transactionA = try stage("candidate-a")
        let transactionB = try stage("candidate-b")
        let commitB = try run(try XCTUnwrap(
            TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
                transaction: transactionB, commit: true
            )
        ))
        XCTAssertEqual(commitB.0, 0)
        XCTAssertEqual(try Data(contentsOf: live), Data("candidate-b".utf8))
        let staleCommitA = try run(try XCTUnwrap(
            TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
                transaction: transactionA, commit: true
            )
        ))
        XCTAssertNotEqual(staleCommitA.0, 0)
        XCTAssertEqual(
            try Data(contentsOf: live), Data("candidate-b".utf8),
            "only one concurrent snapshot may replace the canonical route"
        )
        XCTAssertEqual(try run(try XCTUnwrap(
            TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
                transaction: transactionA, commit: false
            )
        )).0, 0)
        XCTAssertEqual(try run(try XCTUnwrap(
            TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
                transaction: transactionB, commit: false
            )
        )).0, 0)
        let transactionC = try stage("candidate-c")
        XCTAssertEqual(try run(try XCTUnwrap(
            TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
                transaction: transactionC, commit: true
            )
        )).0, 0)
        XCTAssertEqual(try Data(contentsOf: live), Data("candidate-c".utf8))
        try Data("later-writer".utf8).write(to: live)
        XCTAssertEqual(try run(try XCTUnwrap(
            TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
                transaction: transactionC, commit: false
            )
        )).0, 0)
        XCTAssertEqual(
            try Data(contentsOf: live), Data("later-writer".utf8),
            "a stale rollback must not overwrite another transaction's installed bytes"
        )
    }

    @MainActor
    func test_adoptedRouteCommitMutexPublishesOneWholeBatch() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-route-race-\(UUID().uuidString)")
        let directory = home.appendingPathComponent(".term-mesh/agent-routes")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: home) }
        for name in ["leader.json", "worker.json"] {
            try Data("old".utf8).write(to: directory.appendingPathComponent(name))
        }
        let environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]

        func stage(_ generation: String) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [
                "-c", TeamOrchestrator.adoptedRemoteAgentRouteTransactionScript(),
            ]
            process.environment = environment
            let input = Pipe()
            let output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = Pipe()
            try process.run()
            let leader = Data("\(generation)-leader".utf8).base64EncodedString()
            let worker = Data("\(generation)-worker".utf8).base64EncodedString()
            input.fileHandleForWriting.write(
                Data("leader.json\t\(leader)\nworker.json\t\(worker)\n".utf8)
            )
            try input.fileHandleForWriting.close()
            let text = String(
                decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self
            )
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return try XCTUnwrap(TeamOrchestrator.parseAdoptedRouteTransaction(text))
        }

        let transactionA = try stage("a")
        let transactionB = try stage("b")
        let gate = home.appendingPathComponent("gate")
        try FileManager.default.createDirectory(at: gate, withIntermediateDirectories: true)

        func commit(_ transaction: String, marker: String, other: String) throws -> Process {
            let body = try XCTUnwrap(
                TeamOrchestrator.adoptedRemoteAgentRouteFinishScript(
                    transaction: transaction, commit: true
                )
            )
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [
                "-c",
                "touch \(gate.appendingPathComponent(marker).path); "
                    + "while [ ! -f \(gate.appendingPathComponent(other).path) ]; do sleep 0.01; done; "
                    + body,
            ]
            process.environment = environment
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            try process.run()
            return process
        }

        let commitA = try commit(transactionA, marker: "a", other: "b")
        let commitB = try commit(transactionB, marker: "b", other: "a")
        commitA.waitUntilExit()
        commitB.waitUntilExit()
        XCTAssertEqual(
            [commitA.terminationStatus, commitB.terminationStatus].filter { $0 == 0 }.count,
            1,
            "the short commit mutex must choose exactly one batch winner"
        )
        let leader = try String(contentsOf: directory.appendingPathComponent("leader.json"))
        let worker = try String(contentsOf: directory.appendingPathComponent("worker.json"))
        XCTAssertTrue(
            (leader == "a-leader" && worker == "a-worker")
                || (leader == "b-leader" && worker == "b-worker"),
            "canonical routes must never contain a mixed transaction generation"
        )
    }

    @MainActor
    func test_stagedRoutePathIsReadOnlyFromAnAbsoluteMarkerLine() {
        XCTAssertEqual(
            TeamOrchestrator.parseRemoteAgentRouteFilePath(
                "some login noise\n__TERMMESH_ROUTE_FILE__=/home/a/.term-mesh/agent-routes/x.json\n"
            ),
            "/home/a/.term-mesh/agent-routes/x.json"
        )
        XCTAssertNil(
            TeamOrchestrator.parseRemoteAgentRouteFilePath("__TERMMESH_ROUTE_FILE__=\n"),
            "an empty path means $HOME never resolved"
        )
        XCTAssertNil(
            TeamOrchestrator.parseRemoteAgentRouteFilePath("__TERMMESH_ROUTE_FILE__=x.json\n"),
            "a relative path is not something the worker environment can name"
        )
        XCTAssertNil(TeamOrchestrator.parseRemoteAgentRouteFilePath("ok\n"))
    }

    /// Run the script the peer would run. This is the one check that proves
    /// the shell text itself — permissions, `$HOME` resolution, the echoed
    /// path, and that a second staging replaces the first in place.
    @MainActor
    func test_routeStagingScriptWritesAnOwnerOnlyFileAndReplacesItInPlace() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-route-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        func stage(_ grantByte: UInt8) throws -> String {
            var grant = Termmesh_Peer_V1_TeamLeaderGrant()
            grant.grantID = Data(repeating: grantByte, count: PeerTeamLeader.grantIDBytes)
            grant.projectID = "name:mesh-test"
            grant.teamUuid = "team-uuid"
            grant.expiresAtUnixSecs = 4_102_444_800

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [
                "-c",
                TeamOrchestrator.remoteAgentRouteStagingScript(agentInstanceID: "A1B2-C3D4"),
            ]
            process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
            let input = Pipe()
            let output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = Pipe()
            try process.run()
            input.fileHandleForWriting.write(TeamOrchestrator.remoteAgentRouteFilePayload(grant))
            try input.fileHandleForWriting.close()
            let text = String(
                decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self
            )
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return try XCTUnwrap(TeamOrchestrator.parseRemoteAgentRouteFilePath(text))
        }

        let path = try stage(0xcd)
        XCTAssertEqual(path, home.path + "/.term-mesh/agent-routes/a1b2-c3d4.json")

        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual(
            (attributes[.posixPermissions] as? NSNumber)?.int16Value, 0o600,
            "tm-agent refuses any route file another account could have written"
        )
        let dirAttributes = try FileManager.default.attributesOfItem(
            atPath: home.path + "/.term-mesh/agent-routes"
        )
        XCTAssertEqual((dirAttributes[.posixPermissions] as? NSNumber)?.int16Value, 0o700)

        let first = try XCTUnwrap(
            try JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: path))
            ) as? [String: Any]
        )
        XCTAssertEqual(first["grant_id_hex"] as? String, String(repeating: "cd", count: 32))

        // What adoption does: same worker, same path, a grant the new viewer
        // owns. Nothing about the running process changes.
        let replaced = try stage(0x99)
        XCTAssertEqual(replaced, path, "the path must not move under a live worker")
        let second = try XCTUnwrap(
            try JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: path))
            ) as? [String: Any]
        )
        XCTAssertEqual(second["grant_id_hex"] as? String, String(repeating: "99", count: 32))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(
                atPath: home.path + "/.term-mesh/agent-routes"
            ),
            ["a1b2-c3d4.json"],
            "the staging temporary must not be left behind"
        )
    }

    @MainActor
    func test_agentRuntimeOwnershipExplainsTheActualLifetime() {
        let fallback = AgentRuntimeOwnership.sshOwned(hostName: "mac-sub")
        XCTAssertEqual(fallback.badgeTitle, "SSH-owned")
        XCTAssertFalse(fallback.isDurableAcrossViewerQuit)
        XCTAssertTrue(fallback.detail?.contains("Stops when term-mesh on this Mac quits") == true)

        let durable = AgentRuntimeOwnership.peerOwned(hostName: "mac-sub")
        XCTAssertEqual(durable.badgeTitle, "Host-owned")
        XCTAssertTrue(durable.isDurableAcrossViewerQuit)
        XCTAssertTrue(durable.detail?.contains("reattach after restart") == true)
    }

    // MARK: Fixtures

    /// Pin both transport defaults for the duration of a test. They live in
    /// `UserDefaults.standard`, which the whole test process shares, so a
    /// routing assertion that reads them implicitly is one unrelated test away
    /// from being about something else.
    @MainActor
    private static func forceNativePanes(_ enabled: Bool) -> () -> Void {
        let defaults = UserDefaults.standard
        let keys = [AgentPipeTransport.enabledKey, AgentPipeTransport.nativePanelKey]
        let previous = keys.map { ($0, defaults.object(forKey: $0)) }
        for key in keys { defaults.set(enabled, forKey: key) }
        return {
            for (key, value) in previous {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
    }

    /// A connected ssh host, minus everything the availability check does not
    /// read. Nothing here reaches a network: the assertions using it all stop
    /// at a guard before the handshake.
    @MainActor
    private static func agentHostEntry(
        sshTarget: String? = "root@jw-server",
        activeSockPath: String = "/tmp/term-mesh-peer-501/jw-server.sock"
    ) -> HostEntry {
        HostEntry(
            id: "ssh:root@jw-server",
            displayName: "jw-server",
            connectionState: .connected,
            workspaces: [],
            activeSockPath: activeSockPath,
            sshTarget: sshTarget,
            remoteSockPath: "/run/user/0/tm-peer.sock"
        )
    }

    // MARK: Ensure recipe

    /// The daemon spawns `executable` + `args` verbatim, so this vector IS the
    /// contract. Three things in it are load-bearing rather than cosmetic and
    /// each has cost a debugging session somewhere:
    ///  - `executable` must be the PEER's bridge, never this Mac's;
    ///  - `--cli` must be present, because the daemon reads
    ///    `SurfaceInfo.agent_cli` back out of the args (there is no field);
    ///  - `--exe` must be absolute, because term-meshd runs under systemd's
    ///    PATH and would not find a `$HOME/.local/bin` CLI by name. It comes
    ///    from `execPath`, the binary the BRIDGE spawns, which for kiro is not
    ///    the file the role is named after.
    @MainActor
    func test_ensureSpec_carriesThePeersBridgeAndAnAbsoluteCLIPath() {
        let spec = TeamOrchestrator.peerAgentSurfaceSpec(
            teamName: "my-team",
            agentInstanceId: "11111111-2222-3333-4444-555555555555",
            cli: "codex",
            workingDirectory: "/root/work/term-mesh",
            model: "gpt-5",
            binaries: TeamOrchestrator.RemoteAgentBinaries(
                cliPath: "/root/.local/bin/codex",
                execPath: "/root/.local/bin/codex",
                bridgePath: "/usr/local/bin/tm-agent-bridge",
                cliAvailable: true
            )
        )

        XCTAssertEqual(spec.executable, "/usr/local/bin/tm-agent-bridge")
        XCTAssertEqual(spec.cwd, "/root/work/term-mesh")
        XCTAssertEqual(spec.kind, SessionHostPanes.agentSurfaceType)
        XCTAssertEqual(spec.restartPolicy, .never)
        XCTAssertEqual(
            Array(spec.args[0..<4]),
            ["--cli", "codex", "--cwd", "/root/work/term-mesh"]
        )
        XCTAssertTrue(spec.args.contains("--exe"))
        XCTAssertEqual(
            spec.args.last, "/root/.local/bin/codex",
            "--exe is what makes the CLI findable from a systemd PATH"
        )
        // The label the daemon will echo back as SurfaceInfo.agent_cli.
        let cliFlag = spec.args.firstIndex(of: "--cli").map { spec.args[$0 + 1] }
        XCTAssertEqual(cliFlag, "codex")
    }

    /// A CLI the probe could not resolve still gets a surface: the bridge
    /// falls back to a bare name, which is right more often than failing.
    @MainActor
    func test_ensureSpec_omitsExeWhenTheProbeResolvedNothing() {
        let spec = TeamOrchestrator.peerAgentSurfaceSpec(
            teamName: "my-team",
            agentInstanceId: UUID().uuidString,
            cli: "kiro",
            workingDirectory: "/root/work",
            model: "sonnet",
            binaries: TeamOrchestrator.RemoteAgentBinaries(
                cliPath: "",
                bridgePath: "/usr/local/bin/tm-agent-bridge",
                cliAvailable: true
            )
        )
        XCTAssertFalse(spec.args.contains("--exe"))
        XCTAssertEqual(Array(spec.args[0..<2]), ["--cli", "kiro"])
    }

    /// Two members of one team must never share an ensure key: the daemon
    /// would answer REUSED and hand the second member the first one's bridge.
    /// The instance id is therefore never the part that gets trimmed.
    @MainActor
    func test_ensureKey_isUniquePerInstanceAndFitsTheProtocolLimit() {
        let instanceA = UUID().uuidString
        let instanceB = UUID().uuidString
        let keyA = TeamOrchestrator.peerAgentEnsureKey(teamName: "team", agentInstanceId: instanceA)
        let keyB = TeamOrchestrator.peerAgentEnsureKey(teamName: "team", agentInstanceId: instanceB)
        XCTAssertNotEqual(keyA, keyB)
        XCTAssertTrue(keyA.contains(instanceA))

        let absurdTeam = String(repeating: "가", count: 400)
        let long = TeamOrchestrator.peerAgentEnsureKey(
            teamName: absurdTeam, agentInstanceId: instanceA
        )
        XCTAssertLessThanOrEqual(
            long.utf8.count, 256,
            "the daemon rejects a key over 256 UTF-8 bytes outright"
        )
        XCTAssertTrue(
            long.contains(instanceA),
            "trimming must eat the team name, never the uniqueness"
        )
    }

    @MainActor
    func test_restartSpec_usesAFreshEnsureKeyWithoutChangingAgentIdentity() {
        let agentInstanceID = "11111111-2222-3333-4444-555555555555"
        let surfaceInstanceID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let binaries = TeamOrchestrator.RemoteAgentBinaries(
            execPath: "/usr/local/bin/codex",
            bridgePath: "/usr/local/bin/tm-agent-bridge",
            cliAvailable: true
        )
        let original = TeamOrchestrator.peerAgentSurfaceSpec(
            teamName: "my-team",
            agentInstanceId: agentInstanceID,
            cli: "codex",
            workingDirectory: "/work",
            model: "gpt-5",
            binaries: binaries
        )
        let replacement = TeamOrchestrator.peerAgentSurfaceSpec(
            teamName: "my-team",
            agentInstanceId: agentInstanceID,
            surfaceInstanceId: surfaceInstanceID,
            cli: "codex",
            workingDirectory: "/work",
            model: "gpt-5",
            binaries: binaries
        )

        XCTAssertNotEqual(original.key, replacement.key)
        XCTAssertEqual(
            replacement.key,
            TeamOrchestrator.peerAgentEnsureKey(
                teamName: "my-team", agentInstanceId: surfaceInstanceID
            )
        )
        XCTAssertEqual(original.args, replacement.args)
    }

    // MARK: Probe parsing

    /// A login shell prints its own greeting around the answer, and
    /// `command -v` also names shell functions and builtins — neither of
    /// which the daemon can spawn.
    @MainActor
    func test_probeParsing_takesAbsolutePathsOutOfLoginShellNoise() {
        let output = """
        Welcome to Ubuntu 24.04 LTS
        __TERMMESH_CLI_AVAILABLE__
        __TERMMESH_CLI_PATH__=/root/.local/bin/codex
        __TERMMESH_BRIDGE_PATH__=/usr/local/bin/tm-agent-bridge
        """
        let parsed = TeamOrchestrator.parseRemoteAgentBinaries(output)
        XCTAssertTrue(parsed.cliAvailable)
        XCTAssertEqual(parsed.cliPath, "/root/.local/bin/codex")
        XCTAssertEqual(parsed.bridgePath, "/usr/local/bin/tm-agent-bridge")

        let noBridge = TeamOrchestrator.parseRemoteAgentBinaries("""
        __TERMMESH_CLI_AVAILABLE__
        __TERMMESH_CLI_PATH__=/usr/bin/kiro-cli
        __TERMMESH_BRIDGE_PATH__=
        """)
        XCTAssertTrue(noBridge.cliAvailable)
        XCTAssertEqual(noBridge.bridgePath, "", "an absent bridge is data, not an error")

        let shellFunction = TeamOrchestrator.parseRemoteAgentBinaries("""
        __TERMMESH_CLI_AVAILABLE__
        __TERMMESH_CLI_PATH__=codex () { ... }
        __TERMMESH_BRIDGE_PATH__=
        """)
        XCTAssertTrue(
            shellFunction.cliAvailable,
            "the terminal path types a bare name, where a function works fine"
        )
        XCTAssertEqual(
            shellFunction.cliPath, "",
            "but --exe needs a path, and a function is not one"
        )

        let missing = TeamOrchestrator.parseRemoteAgentBinaries("""
        __TERMMESH_CLI_PATH__=
        __TERMMESH_BRIDGE_PATH__=/usr/local/bin/tm-agent-bridge
        """)
        XCTAssertFalse(missing.cliAvailable)
    }

    /// The probe has to survive `sh -c '…'` quoting, and it must search the
    /// same PATH the launcher does — a probe that looks elsewhere answers a
    /// different question than the one asked.
    @MainActor
    func test_probeScript_isSingleQuoteSafeAndAsksForBothBinaries() {
        let script = TeamOrchestrator.remoteAgentBinariesProbe(
            cli: "codex", hostBinDirs: ["/opt/tools/bin"]
        )
        XCTAssertTrue(script.contains("tm-agent-bridge"))
        XCTAssertTrue(script.contains("'codex'"))
        XCTAssertTrue(script.contains("/opt/tools/bin"))
        XCTAssertTrue(script.hasPrefix("export PATH="))
    }

    // MARK: Wire shape and teardown

    @MainActor
    func test_ensureAndAttach_sendsAgentKindAndTakesCallbackDelivery() async throws {
        let socketPath = "/tmp/peer-agent-test-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(
            socketPath: socketPath,
            capabilities: [
                PeerCapability.surfaceEnsureV1,
                PeerCapability.surfaceAgentV1,
                PeerCapability.surfaceExitV1,
                PeerCapability.surfaceEnsureEnvV1,
                PeerCapability.surfaceTerminateV1,
            ]
        )
        _ = try host.start()
        defer { host.stop() }

        let hostSpec = PeerPaneHostSpec.direct(sockPath: socketPath)
        let lease = try await PeerPaneHostRegistry.shared.acquire(hostSpec)
        defer { PeerPaneHostRegistry.shared.release(lease) }

        let spec = TeamOrchestrator.peerAgentSurfaceSpec(
            teamName: "my-team",
            agentInstanceId: "abcdef01-0000-0000-0000-000000000000",
            cli: "codex",
            workingDirectory: "/root/work/term-mesh",
            model: "sonnet",
            binaries: TeamOrchestrator.RemoteAgentBinaries(
                cliPath: "/root/.local/bin/codex",
                execPath: "/root/.local/bin/codex",
                bridgePath: "/usr/local/bin/tm-agent-bridge",
                cliAvailable: true
            )
        )

        let ensured = try await PeerPaneSession.ensureAndAttach(
            lease: lease,
            surfaceSpec: spec,
            attachment: PeerRunnerAttachment(title: "reviewer", lifetime: .keepAlive),
            hostSpec: hostSpec,
            agentCli: "codex"
        )
        defer { ensured.session.teardown() }

        let request = try XCTUnwrap(host.ensureRequests().first)
        XCTAssertEqual(request.kind, "agent", "without this the daemon spawns a PTY")
        XCTAssertEqual(request.executable, "/usr/local/bin/tm-agent-bridge")
        XCTAssertEqual(request.cwd, "/root/work/term-mesh")
        // The model is translated per CLI by `bridgeModelArg` — what this
        // pins is the vector's shape and that nothing got dropped between
        // building the spec and putting it on the wire.
        XCTAssertEqual(
            request.args,
            ["--cli", "codex", "--cwd", "/root/work/term-mesh",
             "--model", TeamOrchestrator.bridgeModelArg(cli: "codex", model: "sonnet"),
             "--exe", "/root/.local/bin/codex"]
        )

        let surface = ensured.session.originSurface
        XCTAssertEqual(surface.surfaceType, SessionHostPanes.agentSurfaceType)
        XCTAssertEqual(
            surface.agentCli, "codex",
            "openRemoteAgentPane reads this to pick the renderer"
        )
        guard case .callback = ensured.session.relaySession.ptyDelivery else {
            return XCTFail("an agent surface must not be delivered through the relay helper")
        }
    }

    /// A daemon that never advertised `surface.agent.v1` must be refused
    /// locally — the caller needs a decision it can fall back from, not a
    /// wire error, and no surface may be created on the way to finding out.
    @MainActor
    func test_ensureAndAttach_refusesAgentKindOnAHostWithoutTheCapability() async throws {
        let socketPath = "/tmp/peer-agent-nocap-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(
            socketPath: socketPath,
            capabilities: [PeerCapability.surfaceEnsureV1]
        )
        let hostTask = try host.start()
        defer { host.stop() }

        let hostSpec = PeerPaneHostSpec.direct(sockPath: socketPath)
        let lease = try await PeerPaneHostRegistry.shared.acquire(hostSpec)
        defer { PeerPaneHostRegistry.shared.release(lease) }

        do {
            let ensured = try await PeerPaneSession.ensureAndAttach(
                lease: lease,
                surfaceSpec: TeamOrchestrator.peerAgentSurfaceSpec(
                    teamName: "my-team",
                    agentInstanceId: UUID().uuidString,
                    cli: "codex",
                    workingDirectory: "/root/work",
                    model: "sonnet",
                    binaries: TeamOrchestrator.RemoteAgentBinaries(
                        cliPath: "/root/.local/bin/codex",
                        bridgePath: "/usr/local/bin/tm-agent-bridge",
                        cliAvailable: true
                    )
                ),
                attachment: PeerRunnerAttachment(title: "reviewer", lifetime: .keepAlive),
                hostSpec: hostSpec,
                agentCli: "codex"
            )
            ensured.session.teardown()
            XCTFail("an agent ensure must not be issued to a host without surface.agent.v1")
        } catch {
            XCTAssertTrue(
                String(describing: error).contains(PeerCapability.surfaceAgentV1),
                "the refusal must name the missing capability, got \(error)"
            )
        }
        XCTAssertTrue(
            host.ensureRequests().isEmpty,
            "nothing may be created on a host that cannot own it"
        )
        _ = hostTask
    }

    @MainActor
    func test_ensureAndAttachRejectsInvalidEnvironmentBeforeHostRequest() async throws {
        let socketPath = "/tmp/peer-agent-bad-env-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(
            socketPath: socketPath,
            capabilities: [
                PeerCapability.surfaceEnsureV1,
                PeerCapability.surfaceAgentV1,
                PeerCapability.surfaceExitV1,
                PeerCapability.surfaceEnsureEnvV1,
            ]
        )
        let hostTask = try host.start()
        defer { host.stop() }
        let hostSpec = PeerPaneHostSpec.direct(sockPath: socketPath)
        let lease = try await PeerPaneHostRegistry.shared.acquire(hostSpec)
        defer { PeerPaneHostRegistry.shared.release(lease) }

        do {
            _ = try await PeerPaneSession.ensureAndAttach(
                lease: lease,
                surfaceSpec: TeamOrchestrator.peerAgentSurfaceSpec(
                    teamName: "my-team",
                    agentInstanceId: UUID().uuidString,
                    cli: "codex",
                    workingDirectory: "/root/work",
                    model: "sonnet",
                    binaries: TeamOrchestrator.RemoteAgentBinaries(
                        cliPath: "/root/.local/bin/codex",
                        bridgePath: "/usr/local/bin/tm-agent-bridge",
                        cliAvailable: true
                    )
                ),
                attachment: PeerRunnerAttachment(title: "reviewer", lifetime: .keepAlive),
                hostSpec: hostSpec,
                agentCli: "codex",
                environment: ["유니코드": "invalid"]
            )
            XCTFail("invalid environment must be rejected locally")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("ASCII identifier"))
        }
        XCTAssertTrue(host.ensureRequests().isEmpty)
        _ = hostTask
    }

    /// The cleanup verb. `requestClosePane` cannot do this job: an agent
    /// surface is deliberately never placed in the workspace tree, so a close
    /// by pane id finds nothing and reports success while the bridge keeps
    /// running on the peer.
    @MainActor
    func test_terminatePeerAgentSurface_addressesTheSurfaceRegistryDirectly() async throws {
        let socketPath = "/tmp/peer-agent-term-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(
            socketPath: socketPath,
            capabilities: [
                PeerCapability.surfaceEnsureV1,
                PeerCapability.surfaceAgentV1,
                PeerCapability.surfaceExitV1,
                PeerCapability.surfaceEnsureEnvV1,
                PeerCapability.surfaceTerminateV1,
            ]
        )
        let hostTask = try host.start()
        defer { host.stop() }

        await TeamOrchestrator.terminatePeerAgentSurface(
            hostSockPath: socketPath,
            surfaceID: host.surfaceID
        )

        XCTAssertEqual(host.terminatedIDs(), [host.surfaceID])
        _ = hostTask
    }

    /// Teardown landing in the middle of a reconnect's attach.
    ///
    /// `attemptOwnedSessionReconnect` re-reads `isTorndown` through
    /// `stillEligible()` after every await inside the attempt, so a `stop()`
    /// that arrives while the host is still deciding the attach must cancel
    /// the new connection instead of installing a session onto a pane the user
    /// already closed. Nothing covered that: the whole reconnect path had no
    /// test at all, because reaching it needs a host to dial.
    ///
    /// The `currentSessionSlot.replace` guard further down is NOT what this
    /// exercises — teardown can never interleave there (see the comment at that
    /// guard). `stillEligible()` is the guard that really catches this race,
    /// and it is the one pinned here.
    @MainActor
    func test_ownedReconnectTornDownDuringAttachCancelsWithoutInstalling() async throws {
        let socketPath = "/tmp/peer-reconnect-teardown-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(socketPath: socketPath, capabilities: [])
        let hostTask = try host.start()
        defer { host.stop() }

        let connection = try await PeerRelaySession.connect(hostSockPath: socketPath)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = host.surfaceID
        surface.cols = 80
        surface.rows = 24
        let relay = try await PeerRelaySession.attach(
            connection, surface: surface, ptyDelivery: .callback
        )

        let reconnecting = expectation(description: "reconnect attempt started")
        reconnecting.assertForOverFulfill = false
        var reconnectedCount = 0
        relay.onReconnecting = { _ in reconnecting.fulfill() }
        relay.onReconnected = { reconnectedCount += 1 }

        // Every wait below is an await, never a blocking one. The reconnect is
        // MainActor-isolated and so is this test, so blocking here would stall
        // the work being waited for instead of observing it.
        let attachHeld = expectation(description: "reconnect attach parked on the host")
        attachHeld.assertForOverFulfill = false
        let connectionsClosed = expectation(description: "reconnect connection closed")
        // The dropped original and the reconnect's cancelled connection each end
        // a conversation; the second one is the attempt finishing its unwind.
        connectionsClosed.expectedFulfillmentCount = 2
        connectionsClosed.assertForOverFulfill = false
        host.setOnConnectionClosed { connectionsClosed.fulfill() }
        // The pane's own attach already happened above, so the armed one is the
        // reconnect's — parked so teardown lands inside the attempt.
        host.holdNextAttach { attachHeld.fulfill() }
        try await relay.start()

        // The two guards on the install differ in exactly one observable. If
        // `stillEligible()` catches the teardown, `replaceSession` is never
        // reached and the gate generation stands still; if it were removed and
        // the `currentSessionSlot.replace` backstop caught instead, the CAS
        // would already have advanced it. Both cancel and install nothing, so
        // without this the test cannot tell which guard did the work — and
        // would keep passing with `stillEligible()` deleted.
        let generationBeforeDrop = relay.resumeGenerationForTesting

        XCTAssertTrue(relay.debugDropOwnedTransport())
        await fulfillment(of: [reconnecting, attachHeld], timeout: 15)

        await relay.stop()
        host.releaseHeldAttach()

        await fulfillment(of: [connectionsClosed], timeout: 15)
        XCTAssertEqual(
            relay.resumeGenerationForTesting, generationBeforeDrop,
            "the attempt got as far as committing a replacement generation, so "
                + "the eligibility re-check after the attach did not stop it"
        )
        XCTAssertEqual(
            reconnectedCount, 0,
            "a reconnect completed against a session torn down before it finished"
        )
        _ = hostTask
    }

    /// A lease retired after the reconnect has already committed.
    ///
    /// `stillEligible()` guards the attempt up to `replaceSession`, but
    /// `adopt` and the heartbeat start both suspend after it. A Disconnect
    /// Host landing there used to start a heartbeat on the new session and
    /// report the pane reconnected. The lease here reads as retired from the
    /// moment the generation advances, which is exactly the commit.
    @MainActor
    func test_ownedReconnectLeaseRetiredAfterCommitStartsNoHeartbeat() async throws {
        let socketPath = "/tmp/peer-reconnect-retired-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(socketPath: socketPath, capabilities: [])
        let hostTask = try host.start()
        defer { host.stop() }

        let connection = try await PeerRelaySession.connect(hostSockPath: socketPath)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = host.surfaceID
        surface.cols = 80
        surface.rows = 24
        let relay = try await PeerRelaySession.attach(
            connection, surface: surface, ptyDelivery: .callback
        )
        var generationBeforeDrop: UInt64 = 0
        relay.configureOwnedTransportRecovery(
            generation: 0,
            mayReconnect: { [unowned relay] in
                relay.resumeGenerationForTesting == generationBeforeDrop
            },
            handler: { $0 }
        )

        let settled = expectation(description: "the reconnect either reported success or ended the pane")
        settled.assertForOverFulfill = false
        var reconnectedCount = 0
        relay.onReconnected = {
            reconnectedCount += 1
            settled.fulfill()
        }
        relay.onDisconnect = { settled.fulfill() }
        try await relay.start()
        generationBeforeDrop = relay.resumeGenerationForTesting
        let heartbeatsBeforeDrop = relay.heartbeatMonitoringStartsForTesting

        XCTAssertTrue(relay.debugDropOwnedTransport())
        await fulfillment(of: [settled], timeout: 15)

        XCTAssertGreaterThan(
            relay.resumeGenerationForTesting, generationBeforeDrop,
            "the attempt must reach the commit, or this does not test the post-commit window"
        )
        XCTAssertEqual(
            reconnectedCount, 0,
            "a reconnect that committed onto a retired lease was reported as a success"
        )
        XCTAssertEqual(
            relay.heartbeatMonitoringStartsForTesting, heartbeatsBeforeDrop,
            "a heartbeat started on a session whose lease was retired after the commit"
        )
        await relay.stop()
        _ = hostTask
    }

    @MainActor
    func test_ownedReconnectKeepsSharedTransportAfterSingleSessionEOF() async throws {
        let socketPath = "/tmp/peer-reconnect-session-eof-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(socketPath: socketPath, capabilities: [])
        let hostTask = try host.start()
        defer { host.stop() }

        let connection = try await PeerRelaySession.connect(hostSockPath: socketPath)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = host.surfaceID
        surface.cols = 80
        surface.rows = 24
        let relay = try await PeerRelaySession.attach(
            connection, surface: surface, ptyDelivery: .callback
        )
        var refreshCount = 0
        relay.configureOwnedTransportRecovery(
            generation: 0,
            mayReconnect: { true },
            handler: { generation in
                refreshCount += 1
                return generation + 1
            }
        )

        let sessionClosed = expectation(description: "one peer session closed")
        sessionClosed.assertForOverFulfill = false
        let reconnected = expectation(description: "the pane reattached on its existing transport")
        host.setOnConnectionClosed { sessionClosed.fulfill() }
        relay.onReconnected = { reconnected.fulfill() }
        try await relay.start()

        host.closeActiveConnections()
        await fulfillment(of: [sessionClosed, reconnected], timeout: 10)
        host.setOnConnectionClosed {}

        XCTAssertEqual(refreshCount, 0)
        await relay.stop()
        _ = hostTask
    }

    /// Reconnect Host and post-wake tunnel replacement used to end every pane
    /// on the retired tunnel: the loop saw an inactive lease, sent the helper
    /// a Goodbye, and the mirror respawned each pane with empty scrollback.
    /// Here the first host goes away under a retired lease, the loop must
    /// park rather than end, and a retarget must bring the SAME relay back
    /// through the replacement host's socket.
    @MainActor
    func test_parkedOwnedReconnectResumesThroughRetargetedTransport() async throws {
        let suffix = "\(getpid())-\(UUID().uuidString.prefix(8))"
        let retiredPath = "/tmp/peer-retarget-old-\(suffix).sock"
        let replacementPath = "/tmp/peer-retarget-new-\(suffix).sock"
        let retiredHost = AgentSurfaceMockHost(socketPath: retiredPath, capabilities: [])
        let replacementHost = AgentSurfaceMockHost(socketPath: replacementPath, capabilities: [])
        let retiredTask = try retiredHost.start()
        let replacementTask = try replacementHost.start()
        defer {
            retiredHost.stop()
            replacementHost.stop()
        }

        let connection = try await PeerRelaySession.connect(hostSockPath: retiredPath)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = retiredHost.surfaceID
        surface.cols = 80
        surface.rows = 24
        let relay = try await PeerRelaySession.attach(
            connection, surface: surface, ptyDelivery: .callback
        )
        var leaseActive = true
        relay.configureOwnedTransportRecovery(
            generation: 0,
            mayReconnect: { leaseActive },
            handler: { $0 }
        )

        let parked = expectation(description: "reconnect loop parked on the retired lease")
        parked.assertForOverFulfill = false
        let reconnected = expectation(description: "relay reattached through the replacement")
        var reconnectedCount = 0
        relay.onAwaitingTransportReplacement = { parked.fulfill() }
        relay.onReconnected = {
            reconnectedCount += 1
            reconnected.fulfill()
        }
        var disconnectCount = 0
        relay.onDisconnect = { disconnectCount += 1 }
        try await relay.start()

        relay.awaitTransportReplacementForTesting()
        leaseActive = false
        retiredHost.stop()
        await fulfillment(of: [parked], timeout: 10)

        XCTAssertEqual(relay.transportLiveness, .reconnecting)
        XCTAssertEqual(reconnectedCount, 0)
        XCTAssertEqual(disconnectCount, 0, "a parked pane must not end before its replacement arrives")

        XCTAssertTrue(relay.retargetOwnedTransport(
            hostSockPath: replacementPath,
            hostKey: PeerPaneHostSpec.direct(sockPath: replacementPath).hostKey,
            generation: 1,
            mayReconnect: { true },
            handler: { $0 }
        ))
        await fulfillment(of: [reconnected], timeout: 10)

        XCTAssertEqual(relay.hostSockPath, replacementPath)
        XCTAssertEqual(relay.transportLiveness, .live)
        XCTAssertEqual(disconnectCount, 0)
        await relay.stop()
        _ = retiredTask
        _ = replacementTask
    }

    @MainActor
    func test_retargetDiscardsARefusalFromThePreviousTransport() async throws {
        try await assertRetargetDiscardsHeldAttach(refused: true)
    }

    @MainActor
    func test_retargetDiscardsASuccessFromThePreviousTransport() async throws {
        try await assertRetargetDiscardsHeldAttach(refused: false)
    }

    @MainActor
    private func assertRetargetDiscardsHeldAttach(refused: Bool) async throws {
        let suffix = "\(getpid())-\(UUID().uuidString.prefix(8))"
        let oldPath = "/tmp/peer-inflight-old-\(suffix).sock"
        let newPath = "/tmp/peer-inflight-new-\(suffix).sock"
        let oldHost = AgentSurfaceMockHost(socketPath: oldPath, capabilities: [])
        let newHost = AgentSurfaceMockHost(socketPath: newPath, capabilities: [])
        let oldTask = try oldHost.start()
        let newTask = try newHost.start()
        defer { oldHost.stop(); newHost.stop() }
        let connection = try await PeerRelaySession.connect(hostSockPath: oldPath)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = oldHost.surfaceID
        surface.cols = 80
        surface.rows = 24
        let relay = try await PeerRelaySession.attach(connection, surface: surface, ptyDelivery: .callback)
        relay.configureOwnedTransportRecovery(generation: 0, mayReconnect: { true }, handler: { $0 })
        let oldAttachHeld = expectation(description: "old attach is pending")
        oldHost.holdNextAttach { oldAttachHeld.fulfill() }
        let newAttachHeld = expectation(description: "replacement receives its own attach")
        newHost.holdNextAttach { newAttachHeld.fulfill() }
        var disconnects = 0
        let reconnected = expectation(description: "new transport connected")
        reconnected.assertForOverFulfill = false
        relay.onDisconnect = { disconnects += 1 }
        relay.onReconnected = { reconnected.fulfill() }
        try await relay.start()
        XCTAssertTrue(relay.debugDropOwnedTransport())
        await fulfillment(of: [oldAttachHeld], timeout: 10)
        oldHost.rejectsAttach = refused
        XCTAssertTrue(relay.retargetOwnedTransport(
            hostSockPath: newPath, hostKey: PeerPaneHostSpec.direct(sockPath: newPath).hostKey,
            generation: 0, mayReconnect: { true }, handler: { $0 }
        ))
        oldHost.releaseHeldAttach()
        await fulfillment(of: [newAttachHeld], timeout: 5)
        newHost.releaseHeldAttach()
        await fulfillment(of: [reconnected], timeout: 5)
        XCTAssertFalse(relay.retargetedSurfaceWasRejected)
        XCTAssertEqual(disconnects, 0)
        XCTAssertEqual(relay.transportLiveness, .live)
        await relay.stop()
        _ = oldTask
        _ = newTask
    }

    /// The other exit from a park. A pane closed while waiting for a
    /// replacement must still end its reconnect loop; a continuation nobody
    /// resumes would hold the pump (and, for relay delivery, the helper
    /// process) for the life of the app.
    @MainActor
    func test_parkedOwnedReconnectEndsWhenThePaneIsTornDown() async throws {
        let socketPath = "/tmp/peer-retarget-teardown-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(socketPath: socketPath, capabilities: [])
        let hostTask = try host.start()
        defer { host.stop() }

        let connection = try await PeerRelaySession.connect(hostSockPath: socketPath)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = host.surfaceID
        surface.cols = 80
        surface.rows = 24
        let relay = try await PeerRelaySession.attach(
            connection, surface: surface, ptyDelivery: .callback
        )
        var leaseActive = true
        relay.configureOwnedTransportRecovery(
            generation: 0,
            mayReconnect: { leaseActive },
            handler: { $0 }
        )
        let parked = expectation(description: "reconnect loop parked on the retired lease")
        parked.assertForOverFulfill = false
        relay.onAwaitingTransportReplacement = { parked.fulfill() }
        try await relay.start()

        relay.awaitTransportReplacementForTesting()
        leaseActive = false
        host.stop()
        await fulfillment(of: [parked], timeout: 10)
        XCTAssertTrue(relay.reconnectInFlightForTesting)

        await relay.stop()
        let deadline = Date().addingTimeInterval(5)
        while relay.reconnectInFlightForTesting, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(
            relay.reconnectInFlightForTesting,
            "the parked reconnect loop never resumed after teardown"
        )
        XCTAssertEqual(relay.transportLiveness, .ended)
        XCTAssertFalse(
            relay.retargetOwnedTransport(
                hostSockPath: socketPath,
                hostKey: PeerPaneHostSpec.direct(sockPath: socketPath).hostKey,
                generation: 1,
                mayReconnect: { true },
                handler: { $0 }
            ),
            "an ended relay has nothing left to move"
        )
        _ = hostTask
    }

    @MainActor
    func test_paletteShellNeverAttachesAfterTheHostInstanceChanges() async throws {
        let socketPath = "/tmp/peer-palette-(getpid())-(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(socketPath: socketPath, capabilities: [])
        host.hostInstanceID = Data(repeating: 0xA1, count: 16)
        let hostTask = try host.start()
        defer { host.stop() }

        let registry = PeerPaneHostRegistry.shared
        let spec = PeerPaneHostSpec.direct(sockPath: socketPath)
        let lease = try await registry.acquire(spec)
        defer { registry.release(lease) }

        let verified = try await PeerRelaySession.connect(hostSockPath: socketPath)
        let expected = verified.hostInstanceID
        XCTAssertEqual(expected, Data(repeating: 0xA1, count: 16))
        await verified.cancel()
        host.hostInstanceID = Data(repeating: 0xB2, count: 16)

        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = host.surfaceID
        surface.surfaceType = "terminal"
        do {
            let pane = try await PeerPaneSession.attach(
                lease: lease, surface: surface, title: "shell", spec: spec,
                expectedHostInstanceID: expected
            )
            pane.teardown()
            XCTFail("Attach accepted a replacement host")
        } catch PeerPaneHostAcquireError.hostInstanceChanged(let key) {
            XCTAssertEqual(key, spec.hostKey)
        }
        XCTAssertTrue(host.attachResumeSeqs().isEmpty, "AttachSurface reached the replacement host")
        _ = hostTask
    }

    /// Disconnect Host followed by any acquire of the same host — not only a
    /// sidebar Connect — must announce itself as the replacement, or panes
    /// parked on the retired lease wait for a reconnect that already
    /// happened. The pane then moves its lease ref onto the replacement, so
    /// its teardown releases the lease it now holds and nothing else.
    @MainActor
    func test_paneRetargetMovesItsLeaseRefOntoTheAnnouncedReplacement() async throws {
        let socketPath = "/tmp/peer-retarget-lease-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(socketPath: socketPath, capabilities: [])
        let hostTask = try host.start()
        defer { host.stop() }
        let registry = PeerPaneHostRegistry.shared
        let spec = PeerPaneHostSpec.direct(sockPath: socketPath)
        let key = spec.hostKey
        let savedRetire = registry.hostTransportWillRetire
        let savedReplace = registry.hostTransportDidReplace
        defer {
            registry.hostTransportWillRetire = savedRetire
            registry.hostTransportDidReplace = savedReplace
        }
        var announced: [PeerPaneHostLease] = []
        registry.hostTransportWillRetire = { _ in }
        registry.hostTransportDidReplace = { replaced, lease in
            XCTAssertEqual(replaced, key)
            announced.append(lease)
        }

        let retired = try await registry.acquire(spec)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = host.surfaceID
        surface.cols = 80
        surface.rows = 24
        surface.surfaceType = SessionHostPanes.agentSurfaceType
        let pane = try await PeerPaneSession.attach(
            lease: retired, surface: surface, title: "retarget", spec: spec
        )
        registry.release(retired)

        pane.prepareForHostTransportDisconnect(stopRelay: false)
        XCTAssertEqual(registry.disconnectTransport(for: key), socketPath)
        let replacement = try await registry.acquire(spec)
        XCTAssertEqual(announced.count, 1, "an acquire after Disconnect Host must announce the replacement")
        XCTAssertTrue(announced.first === replacement)

        XCTAssertTrue(pane.retarget(to: replacement))
        XCTAssertTrue(pane.lease === replacement)
        XCTAssertFalse(pane.hostTransportWasDisconnected)
        XCTAssertFalse(pane.retarget(to: replacement), "moving onto the lease it already holds is a no-op")

        registry.release(replacement)
        XCTAssertTrue(
            registry.activeLease(forKey: key) === replacement,
            "the pane's own ref must keep the replacement pooled"
        )
        pane.teardown()
        let deadline = Date().addingTimeInterval(5)
        while registry.activeLease(forKey: key) != nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(
            registry.activeLease(forKey: key),
            "teardown must release the replacement it moved onto, leaving no ref behind"
        )
        _ = hostTask
    }

    /// Across a replaced transport a refused surface usually means the host
    /// restarted. Retrying the same id would spend the whole reconnect
    /// circuit, about two minutes, before the pane could be rebuilt.
    @MainActor
    func test_retargetedReconnectEndsAtOnceWhenTheSurfaceIsRefused() async throws {
        let suffix = "\(getpid())-\(UUID().uuidString.prefix(8))"
        let retiredPath = "/tmp/peer-retarget-refused-old-\(suffix).sock"
        let replacementPath = "/tmp/peer-retarget-refused-new-\(suffix).sock"
        let retiredHost = AgentSurfaceMockHost(socketPath: retiredPath, capabilities: [])
        let replacementHost = AgentSurfaceMockHost(socketPath: replacementPath, capabilities: [])
        let retiredTask = try retiredHost.start()
        let replacementTask = try replacementHost.start()
        defer {
            retiredHost.stop()
            replacementHost.stop()
        }

        let connection = try await PeerRelaySession.connect(hostSockPath: retiredPath)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = retiredHost.surfaceID
        surface.cols = 80
        surface.rows = 24
        let relay = try await PeerRelaySession.attach(
            connection, surface: surface, ptyDelivery: .callback
        )
        var leaseActive = true
        relay.configureOwnedTransportRecovery(
            generation: 0, mayReconnect: { leaseActive }, handler: { $0 }
        )
        let parked = expectation(description: "parked on the retired lease")
        parked.assertForOverFulfill = false
        let ended = expectation(description: "relay ended after the refusal")
        relay.onAwaitingTransportReplacement = { parked.fulfill() }
        relay.onDisconnect = { ended.fulfill() }
        try await relay.start()

        relay.awaitTransportReplacementForTesting()
        leaseActive = false
        retiredHost.stop()
        await fulfillment(of: [parked], timeout: 10)

        replacementHost.redirectsAttach = true
        let retargetedAt = Date()
        XCTAssertTrue(relay.retargetOwnedTransport(
            hostSockPath: replacementPath,
            hostKey: PeerPaneHostSpec.direct(sockPath: replacementPath).hostKey,
            generation: 1, mayReconnect: { true }, handler: { $0 }
        ))
        await fulfillment(of: [ended], timeout: 10)

        XCTAssertTrue(relay.retargetedSurfaceWasRejected)
        XCTAssertLessThan(
            Date().timeIntervalSince(retargetedAt), 5,
            "the refusal must end the pane on the first attempt, not after the circuit"
        )
        XCTAssertEqual(relay.transportLiveness, .ended)
        _ = retiredTask
        _ = replacementTask
    }

    /// A pane whose host restarted while it was away must not resume into the
    /// new process's stream as if it were the old one. The surface id is
    /// back (declared and ensured surfaces are named), so the pane attaches
    /// once from the start, and a callback owner is told the stream restarted
    /// even though the requested and granted positions are both 0.
    @MainActor
    func test_ownedReconnectToARestartedHostAttachesFromTheStart() async throws {
        let socketPath = "/tmp/peer-host-restart-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(
            socketPath: socketPath, capabilities: [PeerCapability.replayRingV1]
        )
        host.hostInstanceID = Data(repeating: 0xA1, count: 16)
        let hostTask = try host.start()
        defer { host.stop() }

        let connection = try await PeerRelaySession.connect(hostSockPath: socketPath)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = host.surfaceID
        surface.cols = 80
        surface.rows = 24
        let relay = try await PeerRelaySession.attach(
            connection, surface: surface, ptyDelivery: .callback
        )
        XCTAssertEqual(relay.hostInstanceID, Data(repeating: 0xA1, count: 16))
        let reconnected = expectation(description: "reconnected")
        var deliveryRestarts = 0
        relay.onReconnected = { reconnected.fulfill() }
        relay.onPtyDeliveryRestart = { deliveryRestarts += 1 }
        try await relay.start()

        host.hostInstanceID = Data(repeating: 0xB2, count: 16)
        XCTAssertTrue(relay.debugDropOwnedTransport())
        await fulfillment(of: [reconnected], timeout: 15)

        XCTAssertEqual(host.attachResumeSeqs().last, 0)
        XCTAssertEqual(deliveryRestarts, 1)
        XCTAssertEqual(relay.hostInstanceID, Data(repeating: 0xB2, count: 16))
        XCTAssertFalse(relay.hostRestartEndedSurface)
        await relay.stop()
        _ = hostTask
    }

    /// The control for the test above: the same host process answering again
    /// is an ordinary reconnect, and equal positions mean nothing restarted.
    @MainActor
    func test_ownedReconnectToTheSameHostLifeDoesNotRestartDelivery() async throws {
        let socketPath = "/tmp/peer-host-same-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(
            socketPath: socketPath, capabilities: [PeerCapability.replayRingV1]
        )
        host.hostInstanceID = Data(repeating: 0xA1, count: 16)
        let hostTask = try host.start()
        defer { host.stop() }

        let connection = try await PeerRelaySession.connect(hostSockPath: socketPath)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = host.surfaceID
        surface.cols = 80
        surface.rows = 24
        let relay = try await PeerRelaySession.attach(
            connection, surface: surface, ptyDelivery: .callback
        )
        let reconnected = expectation(description: "reconnected")
        var deliveryRestarts = 0
        relay.onReconnected = { reconnected.fulfill() }
        relay.onPtyDeliveryRestart = { deliveryRestarts += 1 }
        try await relay.start()

        XCTAssertTrue(relay.debugDropOwnedTransport())
        await fulfillment(of: [reconnected], timeout: 15)

        XCTAssertEqual(deliveryRestarts, 0)
        await relay.stop()
        _ = hostTask
    }

    /// Production zombie (0.315.0): the owned transport closed while the pump
    /// was wedged short of its receive-failure path, so no reconnect loop ever
    /// ran and liveness read only `reconnectInFlight`. The mirror kept the
    /// pane as live for 11 hours.
    @MainActor
    func test_closedOwnedTransportWithAWedgedPumpIsNotReportedLive() async throws {
        let socketPath = "/tmp/peer-zombie-live-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(socketPath: socketPath, capabilities: [])
        let hostTask = try host.start()
        defer { host.stop() }
        let relay = try await attachedCallbackRelay(to: host)
        defer { relay.debugReleaseHostToRelayFailure() }
        try await relay.start()
        XCTAssertEqual(relay.transportLiveness, .live)

        try await dropTransportWithWedgedPump(relay)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(
            relay.reconnectInFlightForTesting,
            "the wedged pump started a reconnect, so this no longer reproduces the zombie"
        )
        XCTAssertEqual(
            relay.transportLiveness, .reconnecting,
            "a pane whose current transport is closed was reported live"
        )

        await relay.stop()
        XCTAssertEqual(relay.transportLiveness, .ended)
        _ = hostTask
    }

    /// Every keystroke into the zombie fails with `.closed`. None of them may
    /// reconnect: a wedged pump would never read the new session. After the
    /// grace the relay ends once, marked as a wedged pump, so its owner
    /// replaces the pane.
    @MainActor
    func test_closedKeySendEndsTheRelayOfAWedgedPumpWithoutReconnecting() async throws {
        let socketPath = "/tmp/peer-zombie-wedge-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(socketPath: socketPath, capabilities: [])
        let hostTask = try host.start()
        defer { host.stop() }
        let relay = try await attachedCallbackRelay(to: host)
        defer { relay.debugReleaseHostToRelayFailure() }
        var disconnects = 0
        var reconnects = 0
        let ended = expectation(description: "relay ended")
        ended.assertForOverFulfill = false
        relay.onDisconnect = {
            disconnects += 1
            ended.fulfill()
        }
        relay.onReconnected = { reconnects += 1 }
        try await relay.start()
        try await dropTransportWithWedgedPump(relay)

        relay.noteKeySendFailureForTesting(CancellationError())
        XCTAssertFalse(
            relay.wedgedPumpCheckIsArmedForTesting,
            "a cancelled send is not evidence the transport is closed"
        )

        let firstFailureAt = Date()
        for _ in 0..<5 {
            relay.noteKeySendFailureForTesting(UnixSocketTransportError.closed)
        }
        XCTAssertTrue(relay.wedgedPumpCheckIsArmedForTesting)
        XCTAssertEqual(relay.transportLiveness, .reconnecting, "the relay ended before the grace")
        XCTAssertFalse(relay.endedOnWedgedPump)

        await fulfillment(of: [ended], timeout: 10)
        XCTAssertGreaterThanOrEqual(
            Date().timeIntervalSince(firstFailureAt),
            Double(PeerRelaySession.wedgedPumpGraceSeconds) - 0.1,
            "the pump was given no time to notice the close by itself"
        )
        XCTAssertTrue(relay.endedOnWedgedPump)
        XCTAssertEqual(relay.transportLiveness, .ended)
        XCTAssertEqual(disconnects, 1)
        XCTAssertEqual(reconnects, 0)
        XCTAssertEqual(
            relay.ownedReconnectLoopStartsForTesting, 0,
            "the input path started a reconnect a wedged pump would never read"
        )
        _ = hostTask
    }

    /// The pump is slow, not wedged: it reaches its receive-failure path
    /// inside the grace. The check a failed key send armed must then leave the
    /// pane to the pump's own reconnect.
    @MainActor
    func test_closedKeySendLeavesAPumpThatNoticedTheCloseByItself() async throws {
        let socketPath = "/tmp/peer-zombie-slow-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(socketPath: socketPath, capabilities: [])
        let hostTask = try host.start()
        defer { host.stop() }
        let relay = try await attachedCallbackRelay(to: host)
        var disconnects = 0
        let reconnected = expectation(description: "reconnected")
        reconnected.assertForOverFulfill = false
        relay.onDisconnect = { disconnects += 1 }
        relay.onReconnected = { reconnected.fulfill() }
        // Parks the pump's reconnect past the grace, so the check expires
        // while the dead session is still the current one.
        let attachHeld = expectation(description: "reconnect attach parked on the host")
        attachHeld.assertForOverFulfill = false
        host.holdNextAttach { attachHeld.fulfill() }
        try await relay.start()
        try await dropTransportWithWedgedPump(relay)

        relay.noteKeySendFailureForTesting(UnixSocketTransportError.closed)
        XCTAssertTrue(relay.wedgedPumpCheckIsArmedForTesting)
        relay.debugReleaseHostToRelayFailure()
        await fulfillment(of: [attachHeld], timeout: 10)
        try await Task.sleep(
            nanoseconds: UInt64(PeerRelaySession.wedgedPumpGraceSeconds) * 1_000_000_000 + 500_000_000
        )
        XCTAssertEqual(disconnects, 0, "a pump that was already reconnecting was ended as wedged")
        XCTAssertFalse(relay.endedOnWedgedPump)
        XCTAssertEqual(relay.transportLiveness, .reconnecting)

        host.releaseHeldAttach()
        await fulfillment(of: [reconnected], timeout: 10)
        XCTAssertEqual(relay.ownedReconnectLoopStartsForTesting, 1)
        XCTAssertEqual(relay.transportLiveness, .live)

        relay.noteKeySendFailureForTesting(UnixSocketTransportError.closed)
        XCTAssertFalse(
            relay.wedgedPumpCheckIsArmedForTesting,
            "a failed send on an open transport armed the wedged-pump check"
        )
        await relay.stop()
        XCTAssertEqual(disconnects, 1)
        _ = hostTask
    }

    @MainActor
    private func attachedCallbackRelay(to host: AgentSurfaceMockHost) async throws -> PeerRelaySession {
        let connection = try await PeerRelaySession.connect(hostSockPath: host.socketPath)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = host.surfaceID
        surface.cols = 80
        surface.rows = 24
        return try await PeerRelaySession.attach(
            connection, surface: surface, ptyDelivery: .callback
        )
    }

    /// The caller releases the hold when it is done: teardown does not, and a
    /// held pump would outlive the test.
    @MainActor
    private func dropTransportWithWedgedPump(_ relay: PeerRelaySession) async throws {
        XCTAssertTrue(relay.debugDropOwnedTransportWithWedgedPump())
        let deadline = Date().addingTimeInterval(5)
        while !relay.transportIsClosedForTesting, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(relay.transportIsClosedForTesting)
    }

    /// A restarted host that no longer has the surface ends the pane on the
    /// first attempt with the restart named, instead of spending the retry
    /// circuit on a shell that ended with the old process.
    @MainActor
    func test_ownedReconnectToARestartedHostWithoutTheSurfaceEndsAtOnce() async throws {
        let socketPath = "/tmp/peer-host-restart-gone-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(socketPath: socketPath, capabilities: [])
        host.hostInstanceID = Data(repeating: 0xA1, count: 16)
        let hostTask = try host.start()
        defer { host.stop() }

        let connection = try await PeerRelaySession.connect(hostSockPath: socketPath)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = host.surfaceID
        surface.cols = 80
        surface.rows = 24
        let relay = try await PeerRelaySession.attach(
            connection, surface: surface, ptyDelivery: .callback
        )
        let ended = expectation(description: "relay ended")
        var attempts = 0
        relay.onReconnecting = { _ in attempts += 1 }
        relay.onDisconnect = { ended.fulfill() }
        try await relay.start()

        host.hostInstanceID = Data(repeating: 0xB2, count: 16)
        host.rejectsAttach = true
        let droppedAt = Date()
        XCTAssertTrue(relay.debugDropOwnedTransport())
        await fulfillment(of: [ended], timeout: 15)

        XCTAssertTrue(relay.hostRestartEndedSurface)
        XCTAssertTrue(relay.hostNoLongerOffersSurface)
        XCTAssertEqual(attempts, 1)
        XCTAssertLessThan(Date().timeIntervalSince(droppedAt), 5)
        _ = hostTask
    }

    /// Only the first attach after a retarget may treat a refusal as final.
    /// Once the retargeted pane is live, a later drop whose reconnect is
    /// refused must go through the ordinary retry circuit again.
    @MainActor
    func test_refusalAfterARetargetHasSettledIsRetriedAsUsual() async throws {
        let suffix = "\(getpid())-\(UUID().uuidString.prefix(8))"
        let retiredPath = "/tmp/peer-retarget-settled-old-\(suffix).sock"
        let replacementPath = "/tmp/peer-retarget-settled-new-\(suffix).sock"
        let retiredHost = AgentSurfaceMockHost(socketPath: retiredPath, capabilities: [])
        let replacementHost = AgentSurfaceMockHost(socketPath: replacementPath, capabilities: [])
        let retiredTask = try retiredHost.start()
        let replacementTask = try replacementHost.start()
        defer {
            retiredHost.stop()
            replacementHost.stop()
        }

        let connection = try await PeerRelaySession.connect(hostSockPath: retiredPath)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = retiredHost.surfaceID
        surface.cols = 80
        surface.rows = 24
        let relay = try await PeerRelaySession.attach(
            connection, surface: surface, ptyDelivery: .callback
        )
        var leaseActive = true
        relay.configureOwnedTransportRecovery(
            generation: 0, mayReconnect: { leaseActive }, handler: { $0 }
        )
        let parked = expectation(description: "parked on the retired lease")
        parked.assertForOverFulfill = false
        let reconnected = expectation(description: "retargeted attach succeeded")
        reconnected.assertForOverFulfill = false
        let retrying = expectation(description: "later refusal enters the retry circuit")
        retrying.assertForOverFulfill = false
        var reconnectingAttempts: [Int] = []
        var disconnects = 0
        relay.onAwaitingTransportReplacement = { parked.fulfill() }
        relay.onReconnected = { reconnected.fulfill() }
        relay.onDisconnect = { disconnects += 1 }
        try await relay.start()

        relay.awaitTransportReplacementForTesting()
        leaseActive = false
        retiredHost.stop()
        await fulfillment(of: [parked], timeout: 10)
        XCTAssertTrue(relay.retargetOwnedTransport(
            hostSockPath: replacementPath,
            hostKey: PeerPaneHostSpec.direct(sockPath: replacementPath).hostKey,
            generation: 1, mayReconnect: { true }, handler: { $0 }
        ))
        await fulfillment(of: [reconnected], timeout: 10)

        replacementHost.redirectsAttach = true
        relay.onReconnecting = { attempt in
            reconnectingAttempts.append(attempt)
            if attempt >= 2 { retrying.fulfill() }
        }
        replacementHost.closeActiveConnections()
        await fulfillment(of: [retrying], timeout: 15)

        XCTAssertFalse(relay.retargetedSurfaceWasRejected)
        XCTAssertEqual(disconnects, 0, "a settled pane must not end on its first refused reconnect")
        XCTAssertNotEqual(relay.transportLiveness, .ended)
        await relay.stop()
        _ = retiredTask
        _ = replacementTask
    }

    /// A Reconnect on a paused pane whose replacement cannot be reached gives
    /// up the park. The pane must then end the way a retired lease always
    /// ended it, so the ordinary disconnected banner and its Reconnect apply.
    @MainActor
    func test_abandoningAParkEndsThePaneThroughTheOrdinaryDisconnect() async throws {
        let socketPath = "/tmp/peer-retarget-abandon-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(socketPath: socketPath, capabilities: [])
        let hostTask = try host.start()
        defer { host.stop() }

        let connection = try await PeerRelaySession.connect(hostSockPath: socketPath)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = host.surfaceID
        surface.cols = 80
        surface.rows = 24
        let relay = try await PeerRelaySession.attach(
            connection, surface: surface, ptyDelivery: .callback
        )
        var leaseActive = true
        relay.configureOwnedTransportRecovery(
            generation: 0, mayReconnect: { leaseActive }, handler: { $0 }
        )
        let parked = expectation(description: "parked on the retired lease")
        parked.assertForOverFulfill = false
        let ended = expectation(description: "relay ended after abandoning the park")
        relay.onAwaitingTransportReplacement = { parked.fulfill() }
        relay.onDisconnect = { ended.fulfill() }
        try await relay.start()

        relay.awaitTransportReplacementForTesting()
        leaseActive = false
        host.stop()
        await fulfillment(of: [parked], timeout: 10)
        XCTAssertTrue(relay.isAwaitingTransportReplacement)

        relay.abandonTransportReplacement()
        await fulfillment(of: [ended], timeout: 10)
        XCTAssertFalse(relay.isAwaitingTransportReplacement)
        XCTAssertFalse(relay.reconnectInFlightForTesting)
        XCTAssertEqual(relay.transportLiveness, .ended)
        _ = hostTask
    }

    @MainActor
    func test_ownedReconnectRefreshesTransportAfterReconnectHandshakeFails() async throws {
        let socketPath = "/tmp/peer-reconnect-refresh-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(socketPath: socketPath, capabilities: [])
        let hostTask = try host.start()
        defer { host.stop() }

        let connection = try await PeerRelaySession.connect(hostSockPath: socketPath)
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = host.surfaceID
        surface.cols = 80
        surface.rows = 24
        let relay = try await PeerRelaySession.attach(
            connection, surface: surface, ptyDelivery: .callback
        )
        var refreshCount = 0
        relay.configureOwnedTransportRecovery(
            generation: 0,
            mayReconnect: { true },
            handler: { generation in
                refreshCount += 1
                return generation + 1
            }
        )

        let reconnected = expectation(description: "the pane reattached after tunnel refresh")
        relay.onReconnected = { reconnected.fulfill() }
        try await relay.start()

        host.closeNextConnectionAfterAuthentication()
        host.closeActiveConnections()
        await fulfillment(of: [reconnected], timeout: 15)

        XCTAssertEqual(refreshCount, 1)
        await relay.stop()
        _ = hostTask
    }

    /// Best effort, both ways: an unreachable host and an empty id are
    /// no-ops rather than a second failure stacked on the one being unwound.
    @MainActor
    func test_terminatePeerAgentSurface_isANoOpWithNothingToTalkTo() async {
        await TeamOrchestrator.terminatePeerAgentSurface(
            hostSockPath: "", surfaceID: Data(repeating: 1, count: 16)
        )
        await TeamOrchestrator.terminatePeerAgentSurface(
            hostSockPath: "/tmp/does-not-exist-\(getpid()).sock",
            surfaceID: Data(repeating: 1, count: 16)
        )
    }

    @MainActor
    func test_failedLeaderCompensationTerminatesOwnerBeforeForgettingAndTeardown() async {
        let surfaceID = Data(repeating: 0x7a, count: 16)
        let owner = PeerPaneHostSpec.ssh(
            target: "mac-sub", remoteSockPath: "/owner/term-meshd-peer.sock",
            port: nil, identityFile: nil
        )
        var events: [String] = []
        await TeamOrchestrator.compensateFailedLeaderSurface(
            hostKey: "ssh:mac-sub", surfaceID: surfaceID, owningHostSpec: owner,
            terminate: { spec, actual in
                XCTAssertEqual(spec.hostKey.remoteSockPath, "/owner/term-meshd-peer.sock")
                XCTAssertEqual(actual, surfaceID)
                events.append("terminate")
                return true
            },
            forgetManaged: { _, actual in
                XCTAssertEqual(actual, surfaceID)
                events.append("forget")
            },
            enqueueCleanup: { _, _, _ in events.append("enqueue") },
            teardownLocal: { events.append("teardown") }
        )
        XCTAssertEqual(events, ["terminate", "forget", "teardown"])
    }

    @MainActor
    func test_failedLeaderCompensationPersistsOwnerTombstoneBeforeTeardown() async {
        let surfaceID = Data(repeating: 0x7b, count: 16)
        let owner = PeerPaneHostSpec.ssh(
            target: "mac-sub", remoteSockPath: "/owner/term-meshd-peer.sock",
            port: nil, identityFile: nil
        )
        var events: [String] = []
        var tombstone: (String, Data, String?)?
        await TeamOrchestrator.compensateFailedLeaderSurface(
            hostKey: "ssh:mac-sub", surfaceID: surfaceID, owningHostSpec: owner,
            terminate: { _, _ in events.append("terminate"); return false },
            forgetManaged: { _, _ in events.append("forget") },
            enqueueCleanup: { host, actual, endpoint in
                tombstone = (host, actual, endpoint)
                events.append("enqueue")
            },
            teardownLocal: { events.append("teardown") }
        )
        XCTAssertEqual(events, ["terminate", "enqueue", "teardown"])
        XCTAssertEqual(tombstone?.0, "ssh:mac-sub")
        XCTAssertEqual(tombstone?.1, surfaceID)
        XCTAssertEqual(tombstone?.2, "/owner/term-meshd-peer.sock")
        XCTAssertEqual(
            TeamOrchestrator.failedLeaderOwningSocketPath(
                .direct(sockPath: "/direct/term-meshd-peer.sock")
            ),
            "/direct/term-meshd-peer.sock"
        )
    }

    // MARK: Compensation after a committed ensure

    /// The ensure is the point of no return on the host, and the attach can
    /// still fail after it. Without compensation that failure produced the
    /// worst object in the system: a `tm-agent-bridge` running on the peer
    /// whose surface id nobody kept — not in the workspace tree (agent
    /// surfaces are never placed there), not in `ManagedPeerSurfaceStore`, not
    /// in any roster, so reachable by no cleanup UI at all. The caller then
    /// fell through to the terminal path and started a SECOND CLI in the same
    /// checkout, while telling the user "nothing was left running there".
    @MainActor
    func test_ensureAndAttach_takesTheSurfaceBackDownWhenTheAttachFails() async throws {
        let socketPath = "/tmp/peer-agent-orphan-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(
            socketPath: socketPath,
            capabilities: [
                PeerCapability.surfaceEnsureV1,
                PeerCapability.surfaceAgentV1,
                PeerCapability.surfaceExitV1,
                PeerCapability.surfaceEnsureEnvV1,
                PeerCapability.surfaceTerminateV1,
            ]
        )
        host.redirectsAttach = true
        let hostTask = try host.start()
        defer { host.stop() }

        let hostSpec = PeerPaneHostSpec.direct(sockPath: socketPath)
        let lease = try await PeerPaneHostRegistry.shared.acquire(hostSpec)
        defer { PeerPaneHostRegistry.shared.release(lease) }

        do {
            let ensured = try await PeerPaneSession.ensureAndAttach(
                lease: lease,
                surfaceSpec: TeamOrchestrator.peerAgentSurfaceSpec(
                    teamName: "my-team",
                    agentInstanceId: UUID().uuidString,
                    cli: "codex",
                    workingDirectory: "/root/work",
                    model: "sonnet",
                    binaries: TeamOrchestrator.RemoteAgentBinaries(
                        cliPath: "/root/.local/bin/codex",
                        execPath: "/root/.local/bin/codex",
                        bridgePath: "/usr/local/bin/tm-agent-bridge",
                        cliAvailable: true
                    )
                ),
                attachment: PeerRunnerAttachment(title: "reviewer", lifetime: .keepAlive),
                hostSpec: hostSpec,
                agentCli: "codex"
            )
            ensured.session.teardown()
            XCTFail("a redirected attach must not be reported as a successful one")
        } catch {
            // The failure itself is expected; what it must not do is keep the
            // surface.
        }

        XCTAssertEqual(host.ensureRequests().count, 1, "the ensure did commit a child")
        XCTAssertEqual(
            host.terminatedIDs(), [host.surfaceID],
            "the failed attach must spend the ensured surface id on the way out — "
                + "it is the only thing that can ever name that bridge again"
        )
        _ = hostTask
    }

    /// The remote-agent caller cannot rely on the best-effort compensation
    /// RPC: the same disconnect that breaks attach can break terminate too.
    /// It must durably record the ensured id before unwinding so reconnect can
    /// retry until the host confirms TERMINATED/NOT_FOUND.
    @MainActor
    func test_ensureAndAttach_durablyQueuesAgentWhenPostEnsureCleanupFails() async throws {
        let suiteName = "PostEnsureAgentCleanup-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("could not create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let hostKey = "ssh:root@peer:/run/user/1000/term-mesh.sock"
        var cleanupAttempts = 0
        let cleanup = PendingPeerAgentSurfaceCleanupStore(
            defaults: defaults,
            observeNotifications: false,
            automaticRetryDelay: 60,
            hostSockPathProvider: { _ in "/tmp/unreachable-peer.sock" },
            terminator: { _, _, _, _ in
                cleanupAttempts += 1
                return false
            }
        )
        let socketPath = "/tmp/peer-agent-durable-cleanup-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(
            socketPath: socketPath,
            capabilities: [
                PeerCapability.surfaceEnsureV1,
                PeerCapability.surfaceAgentV1,
                PeerCapability.surfaceExitV1,
                PeerCapability.surfaceEnsureEnvV1,
                PeerCapability.surfaceTerminateV1,
            ]
        )
        host.redirectsAttach = true
        let hostTask = try host.start()
        defer { host.stop() }

        let hostSpec = PeerPaneHostSpec.direct(sockPath: socketPath)
        let lease = try await PeerPaneHostRegistry.shared.acquire(hostSpec)
        defer { PeerPaneHostRegistry.shared.release(lease) }

        do {
            _ = try await PeerPaneSession.ensureAndAttach(
                lease: lease,
                surfaceSpec: TeamOrchestrator.peerAgentSurfaceSpec(
                    teamName: "my-team",
                    agentInstanceId: UUID().uuidString,
                    cli: "codex",
                    workingDirectory: "/root/work",
                    model: "sonnet",
                    binaries: TeamOrchestrator.RemoteAgentBinaries(
                        cliPath: "/root/.local/bin/codex",
                        execPath: "/root/.local/bin/codex",
                        bridgePath: "/usr/local/bin/tm-agent-bridge",
                        cliAvailable: true
                    )
                ),
                attachment: PeerRunnerAttachment(title: "reviewer", lifetime: .keepAlive),
                hostSpec: hostSpec,
                agentCli: "codex",
                onAgentPostEnsureFailure: { surfaceID in
                    TeamOrchestrator.enqueuePendingPeerAgentSurfaceCleanup(
                        hostKey: hostKey,
                        surfaceID: surfaceID,
                        cleanup: cleanup
                    )
                }
            )
            XCTFail("a redirected attach must fail")
        } catch {
            // Expected after ensure committed the remote child.
        }

        for _ in 0..<20 where cleanupAttempts == 0 {
            await Task.yield()
        }
        XCTAssertGreaterThanOrEqual(cleanupAttempts, 1, "the scheduler should try immediately")
        XCTAssertEqual(cleanup.pendingRecords.first?.surfaceID, host.surfaceID)
        XCTAssertTrue(
            host.terminatedIDs().isEmpty,
            "the caller-owned compensation must not race a second one-shot terminate"
        )
        let restored = PendingPeerAgentSurfaceCleanupStore(
            defaults: defaults,
            observeNotifications: false
        )
        XCTAssertEqual(restored.pendingRecords.first?.hostKey, hostKey)
        XCTAssertEqual(restored.pendingRecords.first?.surfaceID, host.surfaceID)
        _ = hostTask
    }

    /// A saved *runner* surface is the opposite case and must survive the same
    /// failure: it is keyed to a profile the user re-launches, and reusing that
    /// exact surface is the contract
    /// (`test_savedRunnerRepeatedLaunchReusesExactEnsuredSurfaceID`).
    /// Terminating one because an attach blipped would throw away the session
    /// it exists to preserve.
    @MainActor
    func test_ensureAndAttach_leavesATerminalRunnerSurfaceAloneWhenTheAttachFails() async throws {
        let socketPath = "/tmp/peer-runner-orphan-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let host = AgentSurfaceMockHost(
            socketPath: socketPath,
            capabilities: [
                PeerCapability.surfaceEnsureV1,
                PeerCapability.surfaceTerminateV1,
            ]
        )
        host.redirectsAttach = true
        let hostTask = try host.start()
        defer { host.stop() }

        let hostSpec = PeerPaneHostSpec.direct(sockPath: socketPath)
        let lease = try await PeerPaneHostRegistry.shared.acquire(hostSpec)
        defer { PeerPaneHostRegistry.shared.release(lease) }

        do {
            let ensured = try await PeerPaneSession.ensureAndAttach(
                lease: lease,
                surfaceSpec: PeerRunnerSurfaceSpec(
                    key: "runner/build",
                    cwd: "/root/work",
                    executable: "/bin/bash"
                ),
                attachment: PeerRunnerAttachment(title: "Runner", lifetime: .keepAlive),
                hostSpec: hostSpec
            )
            ensured.session.teardown()
            XCTFail("a redirected attach must not be reported as a successful one")
        } catch {
        }

        XCTAssertEqual(host.ensureRequests().count, 1)
        XCTAssertTrue(
            host.terminatedIDs().isEmpty,
            "a runner surface outlives its attach on purpose — that is what makes "
                + "re-launching a saved profile reuse the same session"
        )
        _ = hostTask
    }
}

// MARK: - Peer-owned agent lifecycle (Phase 3 repairs)

/// The paths that have to know a peer-owned agent from every other kind of
/// member, and what each of them gets wrong when it does not.
///
/// The trap they all share: a peer-owned agent is the first member to have
/// BOTH an `AgentPanel` on this Mac and a `remoteSurfaceID` on a peer. Every
/// pre-existing branch treated those as mutually exclusive.
final class PeerOwnedAgentLifecycleTests: XCTestCase {

    @MainActor
    func testPublishedRecipientsDistinguishesDaemonFailureFromEmptySuccess() async throws {
        let fingerprint = String(repeating: "a", count: 64)
        let principal = try XCTUnwrap(PeerMeshHostPrincipal(fingerprint: fingerprint))
        let scope = #"{"scope":"published","verified_fingerprint":"untrusted"}"#
        let failed = GhosttyPaneSurfaceProvider(publishedRecipientsRPC: { received, timeout in
            XCTAssertEqual(received, fingerprint)
            XCTAssertEqual(timeout, 2)
            return nil
        })
        let result = await failed.callTeamMethod("team.recipients", paramsJSON: scope, hostPrincipal: principal)
        XCTAssertEqual(result, .failure(PeerTeamCallFailure(
            code: PeerTeamCall.ErrorCode.hostError, message: "published recipients lookup unavailable"
        )))

        let empty = #"{"recipients":[]}"#
        let available = GhosttyPaneSurfaceProvider(publishedRecipientsRPC: { _, _ in empty })
        let emptyResult = await available.callTeamMethod("team.recipients", paramsJSON: scope, hostPrincipal: principal)
        XCTAssertEqual(emptyResult, .success(empty))

        let unverified = GhosttyPaneSurfaceProvider(publishedRecipientsRPC: { _, _ in
            XCTFail("an unverified peer must not call the daemon")
            return nil
        })
        let unverifiedResult = await unverified.callTeamMethod("team.recipients", paramsJSON: scope, hostPrincipal: nil)
        XCTAssertEqual(unverifiedResult, .success(empty))
    }

    @MainActor
    func testPublishedRecipientsReturnsErrorAfterDaemonDeadline() async throws {
        let principal = try XCTUnwrap(PeerMeshHostPrincipal(fingerprint: String(repeating: "a", count: 64)))
        let provider = GhosttyPaneSurfaceProvider(publishedRecipientsRPC: { _, timeout in
            XCTAssertEqual(timeout, 2)
            let unresponsiveDaemon = DispatchSemaphore(value: 0)
            XCTAssertEqual(unresponsiveDaemon.wait(timeout: .now() + .seconds(timeout)), .timedOut)
            return nil
        })
        let result = await provider.callTeamMethod(
            "team.recipients", paramsJSON: #"{"scope":"published"}"#, hostPrincipal: principal
        )
        XCTAssertEqual(result, .failure(PeerTeamCallFailure(
            code: PeerTeamCall.ErrorCode.hostError, message: "published recipients lookup unavailable"
        )))
    }


    /// A sender (`asyncTeamMeshRoute`) accepts a mesh receipt only when it
    /// echoes its `request_id` and `agent_id` and says `submitted` or
    /// `delivered`, as the daemon host answers. The Mac app host answers in
    /// the same shape, and says it can.
    /// A peer's UI team method (`team.recipients`, `team.status`, ...) used
    /// to reach the socket bridge on the main actor. That bridge waits on a
    /// semaphore for a Task that needs the main actor, so every such call
    /// held main for the 5 s timeout and answered `timeout`. Run from the
    /// main actor, as the peer server runs it.
    @MainActor
    func testPeerTeamUIMethodAnswersWithoutHoldingTheMainActor() async {
        let provider = GhosttyPaneSurfaceProvider()
        for method in ["team.recipients", "team.status"] {
            let started = Date()
            let reply = await provider.callTeamMethod(
                method, paramsJSON: #"{"team_name":"no-such-team-\#(UUID().uuidString)"}"#
            )
            let elapsed = Date().timeIntervalSince(started)
            XCTAssertLessThan(elapsed, 2, "\(method) took \(elapsed) s")
            switch reply {
            case .failure(let failure):
                XCTAssertNotEqual(failure.code, "timeout", "\(method): \(failure.message)")
            case .success(let body):
                XCTFail("\(method) found a team that does not exist: \(body)")
            case nil:
                XCTFail("\(method): the host reported no team subsystem")
            }
        }
    }

    /// A UI method that outlives its timeout answers `timeout`, and its work
    /// Task is cancelled so a late result cannot act after that answer.
    @MainActor
    func testPeerTeamCallTimeoutCancelsTheLateWork() async {
        let cancelled = expectation(description: "late work sees cancellation")
        let started = Date()
        let reply = await TerminalController.racePeerTeamCall(
            timeoutSeconds: 0.1,
            work: {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { cancelled.fulfill() }
                return "late"
            },
            timedOut: { "timed-out" }
        )
        XCTAssertEqual(reply, "timed-out")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        await fulfillment(of: [cancelled], timeout: 2)
    }

    /// Work that finishes first answers with its own result, once, and the
    /// timeout never answers after it.
    @MainActor
    func testPeerTeamCallAnswerBeatsTheTimeout() async {
        let timedOutCalled = expectation(description: "timeout answer")
        timedOutCalled.isInverted = true
        let started = Date()
        let reply = await TerminalController.racePeerTeamCall(
            timeoutSeconds: 0.3,
            work: { "answer" },
            timedOut: {
                timedOutCalled.fulfill()
                return "timed-out"
            }
        )
        XCTAssertEqual(reply, "answer")
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.3)
        await fulfillment(of: [timedOutCalled], timeout: 0.6)
    }

    func testMacHostMeshReceiptMatchesTheDaemonContract() async {
        let requestID = UUID().uuidString
        let receipt = TerminalController.meshSendReceipt(agentID: "worker-id", requestID: requestID)
        XCTAssertEqual(receipt["request_id"] as? String, requestID)
        XCTAssertEqual(receipt["agent_id"] as? String, "worker-id")
        XCTAssertEqual(receipt["state"] as? String, "submitted")
        XCTAssertEqual(receipt["delivered"] as? Bool, false)
        let local = TerminalController.meshSendReceipt(agentID: "worker-id", requestID: nil)
        XCTAssertNotNil((local["request_id"] as? String).flatMap(UUID.init(uuidString:)))
        let supported = await GhosttyPaneSurfaceProvider().supportsMeshSend()
        XCTAssertTrue(supported)
    }

    /// A mesh send offers its recipient one answer by default, for 900 s;
    /// `reply` and `reply_ttl_seconds` must have the right JSON types.
    func testMeshReplyRequestDefaultsAndBounds() throws {
        let parse = { (params: [String: Any]) in TerminalController.meshReplyRequest(params) }
        let plain = try XCTUnwrap(parse([:]))
        XCTAssertTrue(plain.offer)
        XCTAssertEqual(plain.ttlSeconds, 900)
        XCTAssertFalse(try XCTUnwrap(parse(["reply": false])).offer)
        XCTAssertEqual(try XCTUnwrap(parse(["reply_ttl_seconds": 3600])).ttlSeconds, 3600)
        for bad: [String: Any] in [
            ["reply_ttl_seconds": 0], ["reply_ttl_seconds": 3601], ["reply_ttl_seconds": true],
            ["reply_ttl_seconds": 1.5], ["reply_ttl_seconds": "60"], ["reply": 1], ["reply": "false"],
        ] {
            XCTAssertNil(parse(bad), "\(bad)")
        }
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(#"{"reply":true,"reply_ttl_seconds":60}"#.utf8)
        ) as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(parse(decoded)).ttlSeconds, 60)
    }

    /// The grant names only a sender this app checked, never its token.
    func testMeshReplySenderIsCheckedBeforeAGrantNamesIt() {
        let leaderOK: (String, String) -> Bool = { $0 == "t" && $1 == "tok" }
        let paneOK: (String, String, String) -> Bool = { $0 == "t" && $1 == "i" && $2 == "p" }
        let check = { (claimed: [String: Any]?) in
            TerminalController.verifiedMeshReplySender(
                claimed, leaderTokenValid: leaderOK, agentPaneMatches: paneOK
            )
        }
        XCTAssertEqual(
            check(["kind": "leader", "team_name": "t", "leader_request_token": "tok"]),
            ["kind": "leader", "team_name": "t"]
        )
        XCTAssertNil(check(["kind": "leader", "team_name": "t", "leader_request_token": "wrong"]))
        XCTAssertEqual(
            check(["kind": "agent", "team_name": "t", "agent_instance_id": "i", "panel_id": "p"]),
            ["kind": "agent", "team_name": "t", "agent_instance_id": "i"]
        )
        XCTAssertNil(check(["kind": "agent", "team_name": "t", "agent_instance_id": "i", "panel_id": "other"]))
        XCTAssertNil(check(["kind": "published", "team_name": "t"]))
        XCTAssertNil(check(nil))
    }

    /// An offer goes only with a checked sender, to a host that advertised
    /// `team.mesh_reply.v1` and sent its key; a grant follows only a slot.
    func testMeshReplyOfferNeedsTheCapabilityAKeyAndASlot() {
        let sender = ["kind": "leader", "team_name": "t"]
        let key = Data(repeating: 7, count: 32)
        let replying = PeerCapabilities([PeerCapability.teamMeshReplyV1])
        XCTAssertEqual(
            TerminalController.meshReplyOffer(
                ttlSeconds: 60, sender: sender, hostCapabilities: replying, peerKey: key
            )?["ttl_seconds"] as? Int,
            60
        )
        XCTAssertNil(TerminalController.meshReplyOffer(
            ttlSeconds: 60, sender: sender, hostCapabilities: PeerCapabilities([]), peerKey: key
        ))
        XCTAssertNil(TerminalController.meshReplyOffer(
            ttlSeconds: 60, sender: sender, hostCapabilities: replying, peerKey: nil
        ))
        XCTAssertNil(TerminalController.meshReplyOffer(
            ttlSeconds: 60, sender: nil, hostCapabilities: replying, peerKey: key
        ))
        XCTAssertNil(TerminalController.meshReplyGrantTTL(offeredTTL: 60, receipt: [:]))
        XCTAssertNil(TerminalController.meshReplyGrantTTL(
            offeredTTL: 60, receipt: ["reply_slot": ["ttl_seconds": true]]
        ))
        XCTAssertEqual(TerminalController.meshReplyGrantTTL(
            offeredTTL: 60, receipt: ["reply_slot": ["ttl_seconds": 30]]
        ), 30)
        XCTAssertEqual(TerminalController.meshReplyGrantTTL(
            offeredTTL: 60, receipt: ["reply_slot": ["ttl_seconds": 900]]
        ), 60)
    }

    /// A recipient reads the answer time from a valid offer on a request
    /// with a UUID id, and nothing else.
    func testMeshReplyOfferTTLNeedsAValidOfferAndRequestID() {
        let id = "44DCECC3-DB10-43B1-AEF4-3145D61C293D"
        XCTAssertEqual(TerminalController.meshReplyOfferTTL(
            ["request_id": id, "reply_offer": ["ttl_seconds": 600]]
        ), 600)
        for bad: [String: Any] in [
            ["request_id": id],
            ["request_id": "not-a-uuid", "reply_offer": ["ttl_seconds": 600]],
            ["request_id": id, "reply_offer": ["ttl_seconds": 0]],
            ["request_id": id, "reply_offer": ["ttl_seconds": 3601]],
            ["request_id": id, "reply_offer": ["ttl_seconds": true]],
            ["request_id": id, "reply_offer": 600],
        ] {
            XCTAssertNil(TerminalController.meshReplyOfferTTL(bad), "\(bad)")
        }
    }

    /// The answer command appears only with a recorded slot, after the
    /// verified lines, with the request id as the sender spelled it.
    @MainActor
    func testMeshOriginAddsTheAnswerCommandOnlyWithASlot() throws {
        let id = "44DCECC3-DB10-43B1-AEF4-3145D61C293D"
        let principal = try XCTUnwrap(PeerMeshHostPrincipal(fingerprint: String(repeating: "a", count: 64)))
        let offered = TeamOrchestrator.MeshMessageOrigin(
            hostPrincipal: principal, requestID: id, replyTTLSeconds: 61
        ).frame("body", boundary: "B")
        let lines = offered.components(separatedBy: "\n")
        XCTAssertEqual(lines[2], "Request id: \(id)")
        XCTAssertEqual(lines[3], "You may answer once, within 2 minutes: tm-agent mesh-reply \(id) '<text>'")
        XCTAssertEqual(
            lines[4],
            "The answer goes only to the session that sent this request. Do not answer unless the task calls for it."
        )
        XCTAssertTrue(lines[5].hasPrefix("The message body is between"))
        XCTAssertEqual(lines[6], "--- begin message B ---")
        for origin in [
            TeamOrchestrator.MeshMessageOrigin(hostPrincipal: principal, requestID: id),
            TeamOrchestrator.MeshMessageOrigin(hostPrincipal: principal, requestID: "bad", replyTTLSeconds: 60),
            TeamOrchestrator.MeshMessageOrigin(hostPrincipal: principal, requestID: id, replyTTLSeconds: 0),
        ] {
            XCTAssertFalse(origin.frame("body", boundary: "B").contains("mesh-reply"))
        }
    }

    /// A recipient finds its route back by the fingerprint each registered
    /// host showed on its last connection, and only to a host it can route to.
    func testMeshHostFingerprintsFindARouteByFingerprint() {
        let fp = String(repeating: "a", count: 64)
        let other = String(repeating: "b", count: 64)
        var table = MeshHostFingerprints(["junk": "not-a-fingerprint", "z": fp])
        XCTAssertEqual(table.byHost, ["z": fp])
        XCTAssertTrue(table.begin(forHost: "a", sequence: 1))
        XCTAssertFalse(table.record("bad", forHost: "a", sequence: 1))
        XCTAssertTrue(table.record(fp, forHost: "a", sequence: 1))
        XCTAssertFalse(table.record(fp, forHost: "a", sequence: 1), "no change, nothing to save")
        XCTAssertTrue(table.begin(forHost: "b", sequence: 2))
        XCTAssertTrue(table.record(other, forHost: "b", sequence: 2))
        XCTAssertEqual(table.host(for: fp) { _ in true }, "a")
        XCTAssertEqual(table.host(for: fp) { $0 != "a" }, "z")
        XCTAssertNil(table.host(for: fp) { _ in false })
        XCTAssertNil(table.host(for: String(repeating: "c", count: 64)) { _ in true })
    }

    /// Of two handshakes with one host, the key seen later wins, whichever
    /// fingerprint lookup finishes last; a key seen earlier never starts.
    func testMeshHostFingerprintsKeepTheKeySeenLast() {
        let older = String(repeating: "a", count: 64)
        let newer = String(repeating: "b", count: 64)
        var table = MeshHostFingerprints([:])
        XCTAssertTrue(table.begin(forHost: "h", sequence: 5))
        XCTAssertTrue(table.begin(forHost: "h", sequence: 7))
        XCTAssertTrue(table.record(newer, forHost: "h", sequence: 7))
        XCTAssertFalse(table.record(older, forHost: "h", sequence: 5), "an older key finished late")
        XCTAssertEqual(table.byHost["h"], newer)
        XCTAssertFalse(table.begin(forHost: "h", sequence: 6))
        XCTAssertFalse(table.begin(forHost: "h", sequence: 7))
    }

    /// The store saves the fingerprint the daemon gives for a handshake key,
    /// and an older handshake whose lookup ends last does not overwrite it.
    @MainActor
    func testRemoteHostStoreSavesTheFingerprintOfTheNewestHandshake() async throws {
        let suite = "termmesh.test.meshfp.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = "test-host-\(UUID().uuidString)"
        let store = RemoteHostStore.shared
        let older = String(repeating: "c", count: 64)
        let newer = String(repeating: "d", count: 64)
        let (olderGate, release) = AsyncStream<Void>.makeStream()
        let base = UInt64.max / 2 + UInt64.random(in: 0..<1_000_000)
        let slow = try XCTUnwrap(store.recordMeshHostKey(
            Data(repeating: 1, count: 32), sequence: base, forHost: host,
            fingerprint: { _ in
                for await _ in olderGate { break }
                return older
            },
            defaults: defaults
        ))
        let fast = try XCTUnwrap(store.recordMeshHostKey(
            Data(repeating: 2, count: 32), sequence: base + 1, forHost: host,
            fingerprint: { _ in newer }, defaults: defaults
        ))
        await fast.value
        release.yield()
        await slow.value
        XCTAssertEqual(store.meshHostFingerprints.byHost[host], newer)
        let saved = defaults.dictionary(forKey: MeshHostFingerprints.defaultsKey) as? [String: String]
        XCTAssertEqual(saved?[host], newer)
        XCTAssertNil(store.recordMeshHostKey(
            Data(repeating: 3, count: 32), sequence: base, forHost: host,
            fingerprint: { _ in older }, defaults: defaults
        ))
    }

    /// The key a real handshake's challenge carried is the key the store
    /// fingerprints and saves for that host (#1348 L4): connect, read the
    /// connection's key, record it, and find it in UserDefaults.
    @MainActor
    func testHandshakeKeyIsFingerprintedAndSavedForTheHost() async throws {
        let socket = "/tmp/tm-meshkey-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: socket) }
        let hostKey = Data((0..<32).map { UInt8($0) })
        let server = PeerServer(socketPath: socket, provider: MeshKeyHostProvider(publicKey: hostKey))
        try await server.start()
        defer { Task { await server.stop() } }

        let connection = try await PeerRelaySession.connect(hostSockPath: socket)
        defer { Task { await connection.cancel() } }
        let peerKey = try XCTUnwrap(connection.meshHostPeerKey, "the handshake kept the challenge key")
        XCTAssertEqual(peerKey, hostKey)
        XCTAssertGreaterThan(connection.meshHostKeySequence, 0)

        let suite = "termmesh.test.meshkey.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = "test-host-\(UUID().uuidString)"
        let fingerprint = String(repeating: "e", count: 64)
        let fingerprinted = SeenKeys()
        let task = try XCTUnwrap(RemoteHostStore.shared.recordMeshHostKey(
            peerKey, sequence: connection.meshHostKeySequence, forHost: host,
            fingerprint: { key in
                await fingerprinted.add(key)
                return fingerprint
            },
            defaults: defaults
        ))
        await task.value
        let seen = await fingerprinted.keys
        XCTAssertEqual(seen, [hostKey])
        let saved = defaults.dictionary(forKey: MeshHostFingerprints.defaultsKey) as? [String: String]
        XCTAssertEqual(saved?[host], fingerprint)
    }

    /// A daemon forward is taken only with this launch's token and a well
    /// formed fingerprint, and only the mesh fields go on to the send path.
    func testMeshTeamForwardNeedsTheTokenAndPassesOnlyMeshFields() throws {
        let token = MeshAppRoute.token
        let fingerprint = String(repeating: "a", count: 64)
        let forward: [String: Any] = [
            "delivery_mode": "mesh", "team_name": "t", "agent_id": "a", "text": "hi",
            "request_id": "44DCECC3-DB10-43B1-AEF4-3145D61C293D", "reply_offer": ["ttl_seconds": 60],
            "verified_fingerprint": fingerprint, "route_token": token, "scope": "published",
        ]
        let taken = try XCTUnwrap(TerminalController.meshTeamForward(forward, token: token))
        XCTAssertEqual(taken.principal.fingerprint, fingerprint)
        XCTAssertEqual(Set(taken.params.keys), ["delivery_mode", "team_name", "agent_id", "text", "request_id", "reply_offer"])
        XCTAssertGreaterThanOrEqual(token.count, 32)
        XCTAssertTrue(MeshAppRoute.tokenMatches(token))
        XCTAssertFalse(MeshAppRoute.tokenMatches(nil))
        XCTAssertFalse(MeshAppRoute.tokenMatches(String(token.dropLast())))

        var wrongToken = forward
        wrongToken["route_token"] = String(token.dropLast()) + "x"
        var noToken = forward
        noToken["route_token"] = nil
        var badFingerprint = forward
        badFingerprint["verified_fingerprint"] = "forged"
        var notMesh = forward
        notMesh["delivery_mode"] = "direct"
        for params in [wrongToken, noToken, badFingerprint, notMesh] {
            XCTAssertNil(TerminalController.meshTeamForward(params, token: token))
        }
    }

    /// A daemon that restarted has forgotten the app's route. The next Hello
    /// that names it as the session owner must register again, and finish
    /// before the Hello goes out, so a host sending right after it finds the
    /// route (#1355 L2, L3).
    func testAHelloAfterADaemonRestartRegistersBeforeItReturns() {
        let daemon = FakeRouteDaemon()
        let registrar = MeshAppRoute.Registrar(token: "tok") { method, params, _ in
            daemon.answer(method: method, params: params)
        }
        XCTAssertTrue(offMain { registrar.register(socketPath: "/tmp/app.sock") })
        XCTAssertEqual(daemon.route, "/tmp/app.sock")

        daemon.restart()
        XCTAssertTrue(offMain { registrar.registerBeforeAdvertising() })
        XCTAssertEqual(daemon.route, "/tmp/app.sock", "the Hello went out before the route was back")
        XCTAssertEqual(daemon.calls, 2)
    }

    /// No socket known yet: nothing to register, and the Hello is not held.
    func testAHelloBeforeTheControlSocketStartsRegistersNothing() {
        let daemon = FakeRouteDaemon()
        let registrar = MeshAppRoute.Registrar(token: "tok") { method, params, _ in
            daemon.answer(method: method, params: params)
        }
        XCTAssertFalse(offMain { registrar.registerBeforeAdvertising() })
        XCTAssertEqual(daemon.calls, 0)
    }

    /// A daemon that does not answer fails the registration; the Hello still
    /// goes out after the call's own time limit.
    func testAnUnansweredRegistrationReportsFailure() {
        let registrar = MeshAppRoute.Registrar(token: "tok") { _, _, _ in nil }
        XCTAssertFalse(offMain { registrar.register(socketPath: "/tmp/app.sock") })
        XCTAssertFalse(offMain { registrar.registerBeforeAdvertising() })
    }

    /// Registration blocks on the daemon and refuses the main thread, which
    /// is where XCTest runs a test.
    private func offMain<T>(_ body: @escaping @Sendable () -> T) -> T {
        let done = DispatchSemaphore(value: 0)
        let box = OSAllocatedUnfairLock<T?>(uncheckedState: nil)
        Thread {
            let value = body()
            box.withLockUnchecked { $0 = value }
            done.signal()
        }.start()
        done.wait()
        return box.withLockUnchecked { $0! }
    }

    /// A settle the daemon does not confirm is retried within the claim lease
    /// and reported as unsettled when every attempt fails (#1349 L2).
    func testMeshReplySettleRetriesWithinTheLeaseAndReportsFailure() async {
        let calls = SettleCalls()
        let slept = SettleCalls()
        let failing = await TerminalController.settleMeshReplyClaim(
            claimID: "c", delivered: true,
            sleep: { await slept.add("\($0)") },
            call: { params in
                await calls.add("\(params["claim_id"] ?? "")/\(params["delivered"] ?? "")")
                return nil
            }
        )
        XCTAssertFalse(failing)
        let attempts = await calls.items
        XCTAssertEqual(attempts.count, TerminalController.meshReplySettleDelays.count)
        XCTAssertEqual(Set(attempts), ["c/true"])
        let pauses = await slept.items
        XCTAssertEqual(pauses.count, TerminalController.meshReplySettleDelays.count - 1)
        let budget = TerminalController.meshReplySettleDelays.reduce(Duration.zero, +)
            + .seconds(2 * TerminalController.meshReplySettleDelays.count)
        XCTAssertLessThan(budget, .seconds(30), "the retries must end inside the daemon's claim lease")

        let answers = SettleAnswers([nil, #"{"settled":false}"#, "not json", #"{"settled":true,"state":"used"}"#])
        let eventually = await TerminalController.settleMeshReplyClaim(
            claimID: "c", delivered: true, sleep: { _ in }, call: { _ in await answers.next() }
        )
        XCTAssertTrue(eventually)
        let used = await answers.used
        XCTAssertEqual(used, 4, "it stops at the first confirmed settle")
    }

    /// `mesh-reply` takes the first usable slot among the candidate ids and
    /// otherwise reports why; a reply counts only when the sender's host
    /// submitted it.
    func testMeshReplySlotSelectionAndReceiptReasons() {
        let fingerprint = String(repeating: "f", count: 64)
        let usable: [String: Any] = [
            "request_id": "44DCECC3-DB10-43B1-AEF4-3145D61C293D",
            "peer_fingerprint": fingerprint, "route_host_key": "mac-a",
        ]
        XCTAssertEqual(
            try TerminalController.meshReplySlot(from: [["reason": "reply_slot_not_found"], usable]).get(),
            TerminalController.MeshReplySlot(
                requestID: "44DCECC3-DB10-43B1-AEF4-3145D61C293D",
                peerFingerprint: fingerprint, routeHostKey: "mac-a"
            )
        )
        let refusal = { (answers: [[String: Any]]) -> String? in
            if case let .failure(refused) = TerminalController.meshReplySlot(from: answers) { return refused.reason }
            return nil
        }
        XCTAssertEqual(refusal([]), "reply_slot_not_found")
        XCTAssertEqual(
            refusal([["reason": "reply_slot_expired"], ["reason": "reply_slot_not_found"]]),
            "reply_slot_expired"
        )
        var badKey = usable
        badKey["peer_fingerprint"] = "short"
        XCTAssertEqual(refusal([badKey]), "reply_slot_not_found")
        var noRoute = usable
        noRoute["route_host_key"] = ""
        XCTAssertEqual(refusal([noRoute]), "reply_slot_not_found")

        var ok = Termmesh_Peer_V1_TeamCallResponse()
        ok.ok = true
        XCTAssertNil(TerminalController.meshReplyFailure(response: ok, receipt: ["state": "submitted"]))
        XCTAssertEqual(
            TerminalController.meshReplyFailure(response: ok, receipt: ["state": "claimed"]),
            "invalid_reply_receipt"
        )
        var refused = Termmesh_Peer_V1_TeamCallResponse()
        refused.errorCode = "mesh_reply_failed"
        refused.errorMessage = "reply_grant_used"
        XCTAssertEqual(
            TerminalController.meshReplyFailure(response: refused, receipt: ["reason": "reply_grant_expired"]),
            "reply_grant_expired"
        )
        XCTAssertEqual(TerminalController.meshReplyFailure(response: refused, receipt: nil), "reply_grant_used")
    }

    /// A Mac host takes mesh replies, refuses one without request id or text
    /// before reaching the daemon, and maps a team agent's delivery failure to
    /// the receipt reasons the daemon host uses.
    @MainActor
    func testMacHostTakesMeshRepliesAndMapsAgentFailures() async throws {
        let provider = GhosttyPaneSurfaceProvider()
        let supported = await provider.supportsMeshReply()
        XCTAssertTrue(supported)
        let principal = try XCTUnwrap(PeerMeshHostPrincipal(fingerprint: String(repeating: "b", count: 64)))
        for params in [#"{"text":"x"}"#, #"{"request_id":"r"}"#, "not json"] {
            let receipt = await provider.receiveMeshReply(paramsJSON: params, hostPrincipal: principal)
            let response = PeerTeamCall.meshReplyResponse(receipt: receipt)
            XCTAssertFalse(response.ok, params)
            XCTAssertEqual(response.errorMessage, "invalid_reply", params)
        }
        XCTAssertEqual(TerminalController.meshReplyFailure(forAgentReason: "recipient_not_found"), "reply_sender_gone")
        XCTAssertEqual(TerminalController.meshReplyFailure(forAgentReason: "team_not_found"), "reply_sender_gone")
        XCTAssertEqual(TerminalController.meshReplyFailure(forAgentReason: "session_not_running"), "reply_sender_busy")
        XCTAssertEqual(
            TerminalController.meshReplyFailure(forAgentReason: "worker_inbox_requires_team_authority"),
            "reply_sender_unavailable"
        )
    }

    /// A reply the daemon already framed is spoken as mesh without a second
    /// header; an origin frames once; plain text stays the person's.
    @MainActor
    func testMeshDeliveryFramesOnceAndNeverSpeaksAsThePersonForMesh() {
        let principal = PeerMeshHostPrincipal(fingerprint: String(repeating: "c", count: 64))
        let origin = TeamOrchestrator.MeshMessageOrigin(
            hostPrincipal: principal, requestID: UUID().uuidString
        )
        let framedReply = "[term-mesh] Reply from a session on another host\nbody"

        let reply = TeamOrchestrator.meshDelivery(framedReply, origin: nil, preframed: true)
        XCTAssertEqual(reply.text, framedReply)
        XCTAssertEqual(reply.speaker, .mesh)

        let both = TeamOrchestrator.meshDelivery(framedReply, origin: origin, preframed: true)
        XCTAssertEqual(both.text, framedReply, "a preframed reply must not be framed again")
        XCTAssertEqual(both.speaker, .mesh)

        let message = TeamOrchestrator.meshDelivery("hello", origin: origin, preframed: false)
        XCTAssertEqual(message.speaker, .mesh)
        XCTAssertEqual(message.text.components(separatedBy: "--- begin message").count, 2)
        XCTAssertTrue(message.text.contains("\nhello\n"))

        let plain = TeamOrchestrator.meshDelivery("hello", origin: nil, preframed: false)
        XCTAssertEqual(plain.text, "hello")
        XCTAssertEqual(plain.speaker, .person)
        XCTAssertEqual(AgentSession.Speaker.mesh.displayLabel, "mesh")
    }

    /// A GUI peer's mesh `team.send` used to stop at the synchronous bridge
    /// with `mesh_send_requires_async_peer_route`. It now reaches the same
    /// mesh dispatcher as the local socket, which answers with the
    /// recipient's real outcome. Each refusal returns before any input path:
    /// the worker's inbox registration stays untouched, and nothing is typed.
    @MainActor
    func testGUIPeerMeshSendReachesTheMeshDispatcherAndRefusesWithoutInput() async throws {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "mesh-peer-\(UUID().uuidString)"
        let bare = UUID()
        let inboxPanel = UUID()
        func member(_ name: String, _ id: String, panel: UUID) -> TeamOrchestrator.AgentMember {
            TeamOrchestrator.AgentMember(
                id: "\(name)@\(teamName)", agentInstanceId: id,
                name: name, teamName: teamName, cli: "claude",
                launchCommand: "claude", model: "sonnet", agentType: "executor",
                color: "green", instructions: "", workspaceId: UUID(),
                panelId: panel, createdAt: Date()
            )
        }
        orchestrator.installTeamForTests(name: teamName, agents: [
            member("bare", "bare-id", panel: bare),
            member("inboxed", "inboxed-id", panel: inboxPanel),
        ])
        let defaults = UserDefaults.standard
        let savedEnabled = defaults.object(forKey: ClaudeInboxDelivery.enabledKey)
        defaults.set(true, forKey: ClaudeInboxDelivery.enabledKey)
        let registry = ClaudeInboxRegistry.shared
        registry.register(ClaudeInboxRecord(
            surfaceId: inboxPanel, socketPath: "/tmp/unused-mesh-peer-inbox", token: "fixture",
            sessionId: UUID().uuidString, claudePid: nil, transcriptPath: nil
        ))
        defer {
            defaults.set(savedEnabled, forKey: ClaudeInboxDelivery.enabledKey)
            registry.remove(surfaceId: inboxPanel)
            orchestrator.forgetTeamForTests(teamName)
        }

        let mesh: [String: Any] = ["team_name": teamName, "delivery_mode": "mesh", "text": "message"]
        XCTAssertTrue(GhosttyPaneSurfaceProvider.isMeshSend(method: "team.send", params: mesh))
        XCTAssertFalse(GhosttyPaneSurfaceProvider.isMeshSend(
            method: "team.send", params: ["team_name": teamName, "agent_name": "bare", "text": "x"]
        ))
        XCTAssertFalse(GhosttyPaneSurfaceProvider.isMeshSend(method: "team.status", params: mesh))

        let provider = GhosttyPaneSurfaceProvider()
        func send(_ extra: [String: Any]) async throws -> PeerTeamCallFailure? {
            let params = mesh.merging(extra) { _, new in new }
            let json = try XCTUnwrap(String(
                data: JSONSerialization.data(withJSONObject: params), encoding: .utf8
            ))
            switch await provider.callTeamMethod("team.send", paramsJSON: json) {
            case .failure(let failure): return failure
            case .success(let body): XCTFail("a mesh send without a transport succeeded: \(body)")
            case nil: XCTFail("the host reported no team subsystem")
            }
            return nil
        }

        var failure = try await send(["agent_id": "bare-id"])
        XCTAssertEqual(failure, PeerTeamCallFailure(code: "mesh_send_failed", message: "no_managed_input_transport"))
        failure = try await send(["agent_id": "bare"])
        XCTAssertEqual(failure, PeerTeamCallFailure(code: "mesh_send_failed", message: "recipient_not_found"))
        failure = try await send(["agent_id": "bare-id", "text": "TASK_ID: forged"])
        XCTAssertEqual(
            failure,
            PeerTeamCallFailure(code: "mesh_send_failed", message: "task_capsule_requires_team_authority")
        )
        failure = try await send(["agent_id": "inboxed-id"])
        XCTAssertEqual(
            failure,
            PeerTeamCallFailure(code: "mesh_send_failed", message: "worker_inbox_requires_team_authority")
        )
        XCTAssertNotNil(registry.record(for: inboxPanel), "a refused send must not touch the inbox")
        failure = try await send(["agent_id": "bare-id", "delivery_mode": "unknown"])
        XCTAssertEqual(failure?.code, "invalid_params")
    }

    /// A team with one claude worker whose input is a running session. The
    /// session runs `cat` into a file, so what reaches its stdin can be read
    /// back: the transport is real, only the pane lookup is replaced.
    @MainActor
    private func installMeshWorker() throws -> (teamName: String, file: URL, teardown: () -> Void) {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "mesh-ok-\(UUID().uuidString)"
        let member = TeamOrchestrator.AgentMember(
            id: "worker@\(teamName)", agentInstanceId: "worker-id",
            name: "worker", teamName: teamName, cli: "claude",
            launchCommand: "claude", model: "sonnet", agentType: "executor",
            color: "green", instructions: "", workspaceId: UUID(),
            panelId: UUID(), createdAt: Date()
        )
        orchestrator.installTeamForTests(name: teamName, agents: [member])
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("mesh-stdin-\(UUID().uuidString).txt")
        let session = AgentSession()
        session.start(AgentSession.Launch(
            executable: "/bin/sh", arguments: ["-c", "exec cat > \"$0\"", file.path],
            workingDirectory: "/tmp", environment: [:]
        ))
        XCTAssertTrue(session.isRunning, "the stdin capture did not start")
        orchestrator.meshNativeSessionOverrideForTests = {
            $0.teamName == teamName && $0.agentInstanceId == "worker-id" ? session : nil
        }
        return (teamName, file, {
            orchestrator.meshNativeSessionOverrideForTests = nil
            session.stop()
            orchestrator.forgetTeamForTests(teamName)
            try? FileManager.default.removeItem(at: file)
        })
    }

    private func waitForFile(_ file: URL, toContain text: String) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let data = try? Data(contentsOf: file), String(decoding: data, as: UTF8.self).contains(text) {
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let seen = (try? String(contentsOf: file, encoding: .utf8)) ?? "<no file>"
        XCTFail("the worker's stdin never received \(text): \(seen)")
    }

    /// The success half of the GUI peer's mesh branch: a mesh `team.send` to
    /// a worker with a running session writes to that session's stdin and
    /// answers with the daemon-shaped receipt, carrying the sender's
    /// request id back.
    @MainActor
    func testGUIPeerMeshSendDeliversToARunningWorkerAndAnswersWithTheReceipt() async throws {
        let worker = try installMeshWorker()
        defer { worker.teardown() }
        let requestID = "aBcDeF01-2345-4789-aBcD-ef0123456789"
        let text = "mesh hello \(UUID().uuidString.prefix(8))"
        let json = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: [
            "team_name": worker.teamName, "agent_id": "worker-id", "text": text,
            "delivery_mode": "mesh", "request_id": requestID,
        ]), encoding: .utf8))

        let fingerprint = String(repeating: "a5", count: 32)
        let principal = try XCTUnwrap(PeerMeshHostPrincipal(fingerprint: fingerprint))
        switch await GhosttyPaneSurfaceProvider().callTeamMethod(
            "team.send", paramsJSON: json, hostPrincipal: principal
        ) {
        case .success(let body):
            let receipt = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any], body
            )
            XCTAssertEqual(receipt["request_id"] as? String, requestID)
            XCTAssertEqual(receipt["agent_id"] as? String, "worker-id")
            XCTAssertEqual(receipt["state"] as? String, "submitted")
            XCTAssertEqual(receipt["delivered"] as? Bool, false)
        case .failure(let failure):
            XCTFail("a deliverable mesh send failed: \(failure)")
        case nil:
            XCTFail("the host reported no team subsystem")
        }
        try await waitForFile(worker.file, toContain: text)
        let recorded = try String(contentsOf: worker.file, encoding: .utf8)
        XCTAssertTrue(recorded.contains("Sender host key fingerprint (verified): " + fingerprint))
        XCTAssertTrue(recorded.contains("Request id: " + requestID))
        XCTAssertEqual(AgentSession.Speaker.mesh.displayLabel, "mesh")
    }

    @MainActor
    func testLocalMeshTextRemainsPersonInputWithoutAHeader() async throws {
        let worker = try installMeshWorker()
        defer { worker.teardown() }
        let text = "local mesh message"
        let reason = await TeamOrchestrator.shared.sendMeshText(
            teamName: worker.teamName, agentID: "worker-id", text: text
        )
        XCTAssertNil(reason)
        try await waitForFile(worker.file, toContain: text)
        let recorded = try String(contentsOf: worker.file, encoding: .utf8)
        XCTAssertFalse(recorded.contains("[term-mesh]"), recorded)

    }

    /// The sender's side of a mesh send to another host: the route picks the
    /// host from its `host_key`, negotiates `team.mesh_send.v1` with it, and
    /// accepts its receipt. The host here is a real `PeerServer` running the
    /// app's own provider on a unix socket, so the request crosses the wire
    /// and is delivered to the worker's stdin before the receipt comes back.
    @MainActor
    func testMeshRouteDeliversThroughACapableRemoteHost() async throws {
        let worker = try installMeshWorker()
        defer { worker.teardown() }
        let socketPath = "/tmp/tm-mesh-route-\(UUID().uuidString.prefix(8)).sock"
        let server = PeerServer(socketPath: socketPath, provider: GhosttyPaneSurfaceProvider())
        try await server.start()
        defer {
            Task { await server.stop() }
            try? FileManager.default.removeItem(atPath: socketPath)
        }
        let deadline = Date().addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: socketPath) {
            guard Date() < deadline else { return XCTFail("peer socket was not created") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let hostKey = "mesh-route-\(UUID().uuidString)"
        RemoteHostStore.shared.installMeshRouteFixture(hostID: hostKey, sockPath: socketPath)
        defer { RemoteHostStore.shared.removeTeamRosterPollFixture(hostID: hostKey) }

        let requestID = UUID().uuidString
        let text = "routed hello \(UUID().uuidString.prefix(8))"
        let response = await TerminalController.shared.asyncTeamMeshRoute(params: [
            "team_name": worker.teamName, "agent_id": "worker-id", "text": text,
            "host_key": hostKey, "request_id": requestID,
        ], id: 3)
        let envelope = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any], response
        )
        let result = try XCTUnwrap(envelope["result"] as? [String: Any], response)
        XCTAssertEqual(result["request_id"] as? String, requestID)
        XCTAssertEqual(result["agent_id"] as? String, "worker-id")
        XCTAssertEqual(result["state"] as? String, "submitted")
        XCTAssertEqual(result["delivered"] as? Bool, false)
        try await waitForFile(worker.file, toContain: text)
    }

    @MainActor
    func testMeshRouteDoesNotSendToAPeerWithOnlyLegacyTeamCall() async throws {
        actor Wire {
            var input: [Data]
            var writes = 0
            init(_ input: [Data]) { self.input = input }
            func read() throws -> Data {
                guard !input.isEmpty else { throw CancellationError() }
                return input.removeFirst()
            }
            func write() { writes += 1 }
        }
        var hello = Termmesh_Peer_V1_Envelope()
        hello.hello.protocolVersion = "1.0.0"
        hello.hello.capabilities = [PeerCapability.teamCallV1]
        var challenge = Termmesh_Peer_V1_Envelope()
        challenge.authChallenge.supportedMethods = ["ssh-passthrough"]
        var result = Termmesh_Peer_V1_Envelope()
        result.authResult.accepted = true
        let wire = Wire(try [hello, challenge, result].map(encodeFrame))
        let session = PeerSession(read: { try await wire.read() }, write: { _ in await wire.write() })
        try await session.handshake()
        do {
            _ = try await TerminalController.callMeshRecipient(session: session, paramsJSON: "{}")
            XCTFail("legacy peer accepted mesh delivery")
        } catch let error as PeerSessionError {
            XCTAssertEqual(error, .capabilityNotNegotiated("team.mesh_send.v1"))
        }
        let writes = await wire.writes
        XCTAssertEqual(writes, 2, "only the handshake may write to a legacy peer")
    }

    @MainActor
    func testPublishedMeshRouteRequiresRemoteHostAndPreservesRequestID() async throws {
        let requestID = UUID().uuidString
        let response = await TerminalController.shared.asyncTeamMeshRoute(params: [
            "scope": "published", "agent_id": UUID().uuidString,
            "host_key": "missing-\(UUID().uuidString)", "text": "hello", "request_id": requestID,
        ], id: 1)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
        let error = try XCTUnwrap(json["error"] as? [String: Any])
        let receipt = try XCTUnwrap(error["data"] as? [String: Any])
        XCTAssertEqual(error["message"] as? String, "host_key_not_found")
        XCTAssertEqual(receipt["request_id"] as? String, requestID)
        XCTAssertEqual(receipt["state"] as? String, "failed")
    }

    @MainActor
    func testPublishedMeshSendRejectsFingerprintWithoutConnectionPrincipal() async throws {
        let result = await GhosttyPaneSurfaceProvider().callTeamMethod(
            "team.send",
            paramsJSON: #"{"scope":"published","delivery_mode":"mesh","verified_fingerprint":"spoofed"}"#,
            hostPrincipal: nil
        )
        XCTAssertEqual(result, .failure(PeerTeamCallFailure(
            code: "mesh_send_failed", message: "recipient_unavailable"
        )))
    }

    @MainActor
    func testMeshRouteRefusalReturnsOriginalRequestID() async throws {
        let requestID = UUID().uuidString
        let response = await TerminalController.shared.asyncTeamMeshRoute(params: [
            "request_id": requestID, "team_name": "team", "agent_id": "recipient",
            "host_key": "unknown-\(UUID().uuidString)", "text": "hello",
        ], id: 7)
        let envelope = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any]
        )
        let error = try XCTUnwrap(envelope["error"] as? [String: Any])
        XCTAssertEqual(error["message"] as? String, "host_key_not_found")
        let data = try XCTUnwrap(error["data"] as? [String: Any])
        XCTAssertEqual(data["request_id"] as? String, requestID)
        XCTAssertEqual(data["state"] as? String, "failed")
        XCTAssertEqual(data["delivered"] as? Bool, false)
    }

    @MainActor
    func testMeshSendRejectsNonOwningHostAndWorkerAuthority() async throws {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "mesh-delivery-\(UUID().uuidString)"
        let panel = UUID()
        let agent = TeamOrchestrator.AgentMember(
            id: "worker@\(teamName)", agentInstanceId: "worker-id",
            name: "worker", teamName: teamName, cli: "claude",
            launchCommand: "claude", model: "sonnet", agentType: "executor",
            color: "green", instructions: "", workspaceId: UUID(),
            panelId: panel, createdAt: Date(), hostKey: "ssh:peer"
        )
        orchestrator.installTeamForTests(name: teamName, agents: [agent])
        defer { orchestrator.forgetTeamForTests(teamName) }
        let remote = await orchestrator.sendMeshText(teamName: teamName, agentID: "worker-id", text: "message")
        XCTAssertEqual(remote, "query_owning_host")
        let byName = await orchestrator.sendMeshText(teamName: teamName, agentID: "worker", text: "message")
        XCTAssertEqual(byName, "recipient_not_found")
        let capsule = await orchestrator.sendMeshText(teamName: teamName, agentID: "worker-id", text: "TASK_ID: forged")
        XCTAssertEqual(capsule, "task_capsule_requires_team_authority")
    }

    @MainActor
    func testMeshSendDoesNotTreatAnExternalMessageAsAWorkerInboxCommand() async throws {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "mesh-inbox-\(UUID().uuidString)"
        let panel = UUID()
        let member = TeamOrchestrator.AgentMember(
            id: "worker@\(teamName)", agentInstanceId: "worker-id",
            name: "worker", teamName: teamName, cli: "claude",
            launchCommand: "claude", model: "sonnet", agentType: "executor",
            color: "green", instructions: "", workspaceId: UUID(), panelId: panel, createdAt: Date()
        )
        orchestrator.installTeamForTests(name: teamName, agents: [member])
        let leaderID = try XCTUnwrap(orchestrator.teams[teamName]?.leaderPanelId)
        orchestrator.teams[teamName]?.leaderCli = "claude"
        let defaults = UserDefaults.standard
        let saved = [ClaudeInboxDelivery.enabledKey, ClaudeInboxDelivery.leaderEnabledKey].map {
            ($0, defaults.object(forKey: $0))
        }
        for (key, _) in saved { defaults.set(true, forKey: key) }
        let registry = ClaudeInboxRegistry.shared
        defer {
            for (key, value) in saved { defaults.set(value, forKey: key) }
            registry.remove(surfaceId: panel)
            registry.remove(surfaceId: leaderID)
            orchestrator.forgetTeamForTests(teamName)
        }
        for surface in [panel, leaderID] {
            registry.register(ClaudeInboxRecord(
                surfaceId: surface, socketPath: "/tmp/unused-mesh-inbox", token: "fixture",
                sessionId: UUID().uuidString, claudePid: nil, transcriptPath: nil
            ))
        }

        let worker = await orchestrator.sendMeshText(teamName: teamName, agentID: "worker-id", text: "message")
        XCTAssertEqual(worker, "worker_inbox_requires_team_authority")
        XCTAssertNotNil(registry.record(for: panel))
        let detachedLeader = await orchestrator.sendMeshText(
            teamName: teamName, agentID: leaderID.uuidString, text: "message"
        )
        XCTAssertEqual(detachedLeader, "session_not_running")
        let leaderRecord = try XCTUnwrap(registry.record(for: leaderID))
        let missingTranscript: ClaudeInboxDelivery.Outcome = await withCheckedContinuation { continuation in
            ClaudeInboxDelivery.deliver(text: "message", to: leaderRecord, requireCurrentRegistration: true) {
                continuation.resume(returning: $0)
            }
        }
        XCTAssertEqual(missingTranscript, .notDelivered("no_transcript_path"))
    }

    @MainActor
    func testMeshRecipientRoleAndHostKeyAreIndependentOfDisplayNames() throws {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "mesh-recipient-\(UUID().uuidString)"
        let remoteKey = "ssh:\(UUID().uuidString)"
        let member = TeamOrchestrator.AgentMember(
            id: "leader@\(teamName)", agentInstanceId: "member-id",
            name: "leader", teamName: teamName, cli: "codex",
            launchCommand: "codex", model: "sonnet", agentType: "executor",
            color: "green", instructions: "", workspaceId: UUID(),
            panelId: UUID(), createdAt: Date(), hostKey: remoteKey
        )
        orchestrator.installTeamForTests(name: teamName, agents: [member])
        defer { orchestrator.forgetTeamForTests(teamName) }

        let rows = try XCTUnwrap(orchestrator.meshRecipients(
            teamName: teamName, projectID: nil, hostname: "local-display"
        ))
        XCTAssertEqual(rows.count, 2)
        let leader = try XCTUnwrap(rows.first { $0["role"] as? String == "leader" })
        let worker = try XCTUnwrap(rows.first { $0["role"] as? String == "member" })
        XCTAssertEqual(leader["agent_id"] as? String, orchestrator.teams[teamName]?.leaderPanelId.uuidString)
        XCTAssertEqual(leader["host"] as? String, "local-display")
        XCTAssertTrue(leader["host_key"] is NSNull)
        XCTAssertEqual(worker["agent_id"] as? String, member.agentInstanceId)
        XCTAssertEqual(worker["agent_name"] as? String, "leader")
        XCTAssertEqual(worker["host_key"] as? String, remoteKey)
        XCTAssertEqual(worker["host"] as? String, "Unknown host")
        XCTAssertEqual(worker["unavailable_reason"] as? String, "query_owning_host")
    }

    /// `--exe` names an executable, not a role. kiro is the one CLI where
    /// those differ: the role is `kiro`, the ACP server the bridge spawns is
    /// `kiro-cli` (`daemon/tm-agent-bridge/src/main.rs` defaults to it, and
    /// `defaultLaunchCommand` has said the same for as long as kiro has been
    /// supported). Resolving `kiro` and passing it as `--exe` overrode that
    /// correct default with a launcher that cannot speak ACP.
    @MainActor
    func test_bridgeExecutableName_isTheBinaryNotTheRole() {
        XCTAssertEqual(TeamOrchestrator.peerAgentExecutableName(cli: "kiro"), "kiro-cli")
        XCTAssertEqual(TeamOrchestrator.peerAgentExecutableName(cli: "codex"), "codex")
        XCTAssertEqual(TeamOrchestrator.peerAgentExecutableName(cli: "cursor"), "cursor")
    }

    /// The probe asks for both names because they have different consumers:
    /// the terminal path types the ROLE at a login shell, `--exe` needs the
    /// binary the bridge spawns.
    @MainActor
    func test_probeScript_asksForTheBridgesExecutableTooNotJustTheRole() {
        let kiro = TeamOrchestrator.remoteAgentBinariesProbe(cli: "kiro", hostBinDirs: [])
        XCTAssertTrue(kiro.contains("'kiro'"), "the terminal path still types the role name")
        XCTAssertTrue(
            kiro.contains("'kiro-cli'"),
            "and --exe still needs the binary tm-agent-bridge actually spawns"
        )
    }

    /// Two markers, two answers. A host where `kiro` is a wrapper and
    /// `kiro-cli` is the real server must not have the wrapper's path end up
    /// on the bridge's command line.
    @MainActor
    func test_probeParsing_keepsTheRolePathAndTheExecutablePathApart() {
        let parsed = TeamOrchestrator.parseRemoteAgentBinaries("""
        __TERMMESH_CLI_AVAILABLE__
        __TERMMESH_CLI_PATH__=/usr/local/bin/kiro
        __TERMMESH_EXE_PATH__=/root/.local/bin/kiro-cli
        __TERMMESH_BRIDGE_PATH__=/usr/local/bin/tm-agent-bridge
        """)
        XCTAssertEqual(parsed.cliPath, "/usr/local/bin/kiro")
        XCTAssertEqual(parsed.execPath, "/root/.local/bin/kiro-cli")
        XCTAssertEqual(parsed.bridgePath, "/usr/local/bin/tm-agent-bridge")

        let spec = TeamOrchestrator.peerAgentSurfaceSpec(
            teamName: "team",
            agentInstanceId: UUID().uuidString,
            cli: "kiro",
            workingDirectory: "/root/work",
            model: "sonnet",
            binaries: parsed
        )
        XCTAssertEqual(
            spec.args.last, "/root/.local/bin/kiro-cli",
            "--exe must be the ACP server, never the launcher named after the role"
        )
    }

    /// An absent executable path is data: `--exe` is omitted and the bridge
    /// falls back to its own default, which for kiro is already `kiro-cli`.
    @MainActor
    func test_ensureSpec_stillOmitsExeWhenNoExecutableWasResolved() {
        let spec = TeamOrchestrator.peerAgentSurfaceSpec(
            teamName: "team",
            agentInstanceId: UUID().uuidString,
            cli: "kiro",
            workingDirectory: "/root/work",
            model: "sonnet",
            binaries: TeamOrchestrator.RemoteAgentBinaries(
                cliPath: "/usr/local/bin/kiro",
                execPath: "",
                bridgePath: "/usr/local/bin/tm-agent-bridge",
                cliAvailable: true
            )
        )
        XCTAssertFalse(
            spec.args.contains("--exe"),
            "the role's own path is not a substitute for the executable's"
        )
    }

    @MainActor
    func test_claudeEnsureSpecRunsDirectStreamJsonAndKeepsRendererMetadataOutOfArgv() {
        let spec = TeamOrchestrator.peerAgentSurfaceSpec(
            teamName: "team",
            agentInstanceId: "claude-instance",
            cli: "claude",
            workingDirectory: "/root/work",
            model: "opus",
            binaries: TeamOrchestrator.RemoteAgentBinaries(
                cliPath: "/root/.local/bin/claude",
                bridgePath: "",
                cliAvailable: true
            )
        )

        XCTAssertEqual(spec.executable, "/bin/sh")
        XCTAssertEqual(spec.kind, SessionHostPanes.agentSurfaceType)
        XCTAssertEqual(spec.args.prefix(2), ["-c", spec.args[1]])
        XCTAssertTrue(spec.args[1].contains("/root/.local/bin/claude"))
        XCTAssertTrue(spec.args[1].contains("--input-format"))
        XCTAssertTrue(spec.args[1].contains("stream-json"))
        XCTAssertTrue(spec.args[1].contains("--model"))
        XCTAssertTrue(spec.args[1].contains("opus"))
        XCTAssertEqual(Array(spec.args.suffix(2)), ["--cli", "claude"])
        XCTAssertFalse(
            spec.args[1].contains("--cli"),
            "renderer metadata must stay in shell positional args, not Claude's argv"
        )
    }

    /// Which daemon holds a surface decides who can reopen its pane.
    /// `SessionHostPanes.reconcile()` lists this Mac's daemon socket and
    /// nothing else, so answering "yes, local" for a peer surface is what
    /// silently retired a team member on the first healthy stream rewind.
    @MainActor
    func test_isLocalSessionHost_separatesThisMacsDaemonFromEveryPeer() {
        XCTAssertFalse(
            Workspace.isLocalSessionHost(
                .ssh(
                    target: "root@jw-server",
                    remoteSockPath: "/run/user/0/tm-peer.sock",
                    port: nil,
                    identityFile: nil
                )
            ),
            "an ssh peer is never reopened by the local poller"
        )
        XCTAssertFalse(
            Workspace.isLocalSessionHost(.direct(sockPath: "/tmp/some-other-daemon.sock"))
        )
        XCTAssertFalse(
            Workspace.isLocalSessionHost(.direct(sockPath: "")),
            "an empty path matches nothing, including an unset daemon path"
        )
        let daemonPath = TermMeshDaemon.shared.daemonPeerSocketPath
        if !daemonPath.isEmpty {
            XCTAssertTrue(Workspace.isLocalSessionHost(.direct(sockPath: daemonPath)))
        }
    }

    /// A peer-owned hard restart must replace the pane inside its live peer
    /// workspace. If that workspace is gone, fail before spawning anything and
    /// keep the old surface addressable so the user does not lose the session.
    @MainActor
    func test_peerOwnedRestartRequiresLiveWorkspaceBeforeReplacement() async {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "peer-owned-recycle-\(UUID().uuidString.prefix(8))"
        defer { orchestrator.forgetTeamForTests(teamName) }

        let member = TeamOrchestrator.AgentMember(
            id: "reviewer@\(teamName)",
            name: "reviewer",
            teamName: teamName,
            cli: "codex",
            launchCommand: "codex",
            model: "sonnet",
            agentType: "reviewer",
            color: "green",
            instructions: "",
            workspaceId: UUID(),
            panelId: UUID(),
            createdAt: Date(),
            remoteSurfaceID: Data(repeating: 0x5A, count: 16),
            remoteSurfaceSpawned: true,
            remoteAgentSurface: true,
            hostKey: "ssh:root@jw-server",
            originalAgentWorkDir: "/root/work/term-mesh"
        )
        orchestrator.installTeamForTests(name: teamName, agents: [member])

        let outcome = await orchestrator.restartAgentPaneHard(
            teamName: teamName,
            agentName: "reviewer"
        )
        guard case .failure(let error) = outcome else {
            return XCTFail("a peer-owned agent without a live workspace must not be replaced")
        }
        XCTAssertEqual(error.code, "workspace_missing")
        XCTAssertEqual(
            orchestrator.teams[teamName]?.agents.first?.remoteSurfaceID,
            Data(repeating: 0x5A, count: 16),
            "the failure must leave the surface id in the roster — it is the last "
                + "thing that can address the bridge"
        )
    }

    /// A remote ensure can take long enough for another agent to be added or
    /// detached. Committing the old Team value would erase that newer change;
    /// the replacement must patch only the member it originally observed.
    @MainActor
    func test_peerOwnedRestartRosterCASPreservesConcurrentMembersAndRejectsStaleTarget() {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "peer-owned-restart-cas-\(UUID().uuidString.prefix(8))"
        defer { orchestrator.forgetTeamForTests(teamName) }

        let oldPanelID = UUID()
        let oldSurfaceID = Data(repeating: 0x41, count: 16)
        let replacementPanelID = UUID()
        let replacementSurfaceID = Data(repeating: 0x42, count: 16)
        let siblingSurfaceID = Data(repeating: 0x51, count: 16)
        let old = TeamOrchestrator.AgentMember(
            id: "reviewer@\(teamName)",
            agentInstanceId: "reviewer-instance",
            name: "reviewer",
            teamName: teamName,
            cli: "codex",
            launchCommand: "codex",
            model: "sonnet",
            agentType: "reviewer",
            color: "green",
            instructions: "",
            workspaceId: UUID(),
            panelId: oldPanelID,
            createdAt: Date(),
            remoteSurfaceID: oldSurfaceID,
            remoteSurfaceSpawned: true,
            remoteAgentSurface: true,
            hostKey: "ssh:root@peer"
        )
        let sibling = TeamOrchestrator.AgentMember(
            id: "tester@\(teamName)",
            agentInstanceId: "tester-instance",
            name: "tester",
            teamName: teamName,
            cli: "claude",
            launchCommand: "claude",
            model: "sonnet",
            agentType: "tester",
            color: "blue",
            instructions: "",
            workspaceId: old.workspaceId,
            panelId: UUID(),
            createdAt: Date(),
            remoteSurfaceID: siblingSurfaceID,
            remoteSurfaceSpawned: true,
            remoteAgentSurface: true,
            hostKey: "ssh:root@peer"
        )
        var replacement = old
        replacement.panelId = replacementPanelID
        replacement.remoteSurfaceID = replacementSurfaceID
        orchestrator.installTeamForTests(name: teamName, agents: [old, sibling])

        guard let current = orchestrator.teams[teamName],
              let updated = TeamOrchestrator.teamByReplacingPeerOwnedAgent(
                  current: current,
                  expected: old,
                  replacement: replacement
              ) else {
            return XCTFail("the live target should be replaceable")
        }
        XCTAssertEqual(updated.agents.count, 2)
        XCTAssertEqual(updated.agents[0].panelId, replacementPanelID)
        XCTAssertEqual(updated.agents[1].remoteSurfaceID, siblingSurfaceID)

        XCTAssertNil(TeamOrchestrator.teamByReplacingPeerOwnedAgent(
            current: updated,
            expected: old,
            replacement: replacement
        ), "a stale completion must not overwrite the already replaced member")
        let rolledBack = TeamOrchestrator.teamByReplacingPeerOwnedAgent(
            current: updated,
            expected: replacement,
            replacement: old
        )
        XCTAssertEqual(rolledBack?.agents[0].panelId, oldPanelID)
        XCTAssertEqual(rolledBack?.agents[1].remoteSurfaceID, siblingSurfaceID)
    }

    @MainActor
    func testEndedPeerOwnedAgentRetirementRequiresExactSurfaceAndPreservesSiblings() {
        let teamName = "ended-peer-agent"
        let endedSurface = Data(repeating: 0x61, count: 16)
        let siblingSurface = Data(repeating: 0x62, count: 16)
        let workspaceID = UUID()
        let ended = TeamOrchestrator.AgentMember(
            id: "executor@\(teamName)", agentInstanceId: "executor-instance",
            name: "executor", teamName: teamName, cli: "claude",
            launchCommand: "claude", model: "sonnet", agentType: "executor",
            color: "green", instructions: "", workspaceId: workspaceID,
            panelId: UUID(), createdAt: Date(), remoteSurfaceID: endedSurface,
            remoteSurfaceSpawned: true, remoteAgentSurface: true, hostKey: "ssh:peer"
        )
        let sibling = TeamOrchestrator.AgentMember(
            id: "tester@\(teamName)", agentInstanceId: "tester-instance",
            name: "tester", teamName: teamName, cli: "codex",
            launchCommand: "codex", model: "gpt", agentType: "tester",
            color: "blue", instructions: "", workspaceId: workspaceID,
            panelId: UUID(), createdAt: Date(), remoteSurfaceID: siblingSurface,
            remoteSurfaceSpawned: true, remoteAgentSurface: true, hostKey: "ssh:peer"
        )
        let current = TeamOrchestrator.Team(
            id: teamName, leaderSessionId: UUID().uuidString, leaderMode: "adopted",
            leaderModel: "opus", leaderCli: "claude", leaderPanelId: UUID(),
            workingDirectory: "/tmp", workspaceId: workspaceID,
            agents: [ended, sibling], createdAt: Date(), gitRepoRoot: nil,
            worktreeMode: "off", ownsRemotePresentation: true
        )

        let result = TeamOrchestrator.teamByRetiringEndedPeerOwnedAgent(
            current: current, agentInstanceID: ended.agentInstanceId, surfaceID: endedSurface
        )
        XCTAssertEqual(result?.retired.agentInstanceId, ended.agentInstanceId)
        XCTAssertEqual(result?.team.agents.map(\.agentInstanceId), [sibling.agentInstanceId])
        XCTAssertNil(TeamOrchestrator.teamByRetiringEndedPeerOwnedAgent(
            current: current,
            agentInstanceID: ended.agentInstanceId,
            surfaceID: Data(repeating: 0x63, count: 16)
        ), "a stale surface-exit callback must not retire a replacement")
    }

    @MainActor
    func testEndedPeerOwnedAgentRetirementRunsOnlyInTheOwnerViewer() {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "ended-owner-guard-\(UUID().uuidString.prefix(8))"
        defer { orchestrator.forgetTeamForTests(teamName) }
        let surfaceID = Data(repeating: 0x71, count: 16)
        let workspace = Workspace(title: "owner-guard")
        let member = TeamOrchestrator.AgentMember(
            id: "executor@\(teamName)", agentInstanceId: "executor-instance",
            name: "executor", teamName: teamName, cli: "claude",
            launchCommand: "claude", model: "sonnet", agentType: "executor",
            color: "green", instructions: "", workspaceId: workspace.id,
            panelId: UUID(), createdAt: Date(), remoteSurfaceID: surfaceID,
            remoteSurfaceSpawned: true, remoteAgentSurface: true, hostKey: "ssh:peer"
        )

        orchestrator.installTeamForTests(name: teamName, agents: [member])
        orchestrator.retireEndedPeerOwnedAgent(
            panelID: member.panelId!, surfaceID: surfaceID,
            exitCode: 0, signal: 0, reason: "exited", workspace: workspace
        )
        XCTAssertEqual(orchestrator.teams[teamName]?.agents.count, 1)

        orchestrator.forgetTeamForTests(teamName)
        orchestrator.installTeamForTests(
            name: teamName, agents: [member], ownsRemotePresentation: true
        )
        orchestrator.retireEndedPeerOwnedAgent(
            panelID: member.panelId!, surfaceID: surfaceID,
            exitCode: 0, signal: 0, reason: "exited", workspace: workspace
        )
        XCTAssertEqual(orchestrator.teams[teamName]?.agents.count, 0)
    }

    /// Exit values as term-meshd reports them: a normal exit is
    /// `(code, 0, "exited")`, a signal is `(0, sig, "signaled")`. Measured on a
    /// daemon restart: codex `(0, 15, "signaled")`, claude `(143, 0, "exited")`.
    func testEndedPeerAgentExitClassification() {
        let cases: [(exitCode: Int32, signal: Int32, reason: String, retire: Bool, respawn: Bool)] = [
            (0, 0, "exited", true, false),
            (0, 15, "signaled", false, true),
            (0, 9, "signaled", false, true),
            (143, 0, "exited", false, true),
            (129, 0, "exited", false, true),
            (130, 0, "exited", false, true),
            (137, 0, "exited", false, true),
            (1, 0, "exited", false, false),
            (139, 0, "exited", false, false),
            (0, 11, "signaled", false, false),
            (0, 0, "unknown", false, false),
        ]
        for c in cases {
            XCTAssertEqual(
                TeamOrchestrator.shouldRetireEndedPeerAgent(
                    exitCode: c.exitCode, signal: c.signal, reason: c.reason
                ),
                c.retire, "retire \(c)"
            )
            XCTAssertEqual(
                TeamOrchestrator.shouldAutoRespawnEndedPeerAgent(
                    exitCode: c.exitCode, signal: c.signal, reason: c.reason
                ),
                c.respawn, "respawn \(c)"
            )
        }
    }

    @MainActor
    func testSignalEndedPeerOwnedAgentStaysInRosterForRepair() {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "ended-keep-\(UUID().uuidString.prefix(8))"
        defer { orchestrator.forgetTeamForTests(teamName) }
        let surfaceID = Data(repeating: 0x72, count: 16)
        let workspace = Workspace(title: "keep-for-repair")
        let member = TeamOrchestrator.AgentMember(
            id: "executor@\(teamName)", agentInstanceId: "executor-keep",
            name: "executor", teamName: teamName, cli: "codex",
            launchCommand: "codex", model: "gpt", agentType: "executor",
            color: "green", instructions: "", workspaceId: workspace.id,
            panelId: UUID(), createdAt: Date(), remoteSurfaceID: surfaceID,
            remoteSurfaceSpawned: true, remoteAgentSurface: true, hostKey: "ssh:peer"
        )
        orchestrator.installTeamForTests(
            name: teamName, agents: [member], ownsRemotePresentation: true
        )
        orchestrator.remoteAgentRouteKeepalives[member.agentInstanceId] = .init(
            teamName: teamName, task: Task {}
        )

        orchestrator.retireEndedPeerOwnedAgent(
            panelID: member.panelId!, surfaceID: surfaceID,
            exitCode: 0, signal: 15, reason: "signaled", workspace: workspace
        )
        XCTAssertEqual(
            orchestrator.teams[teamName]?.agents.map(\.remoteSurfaceID), [surfaceID],
            "Repair replaces a dead surface only while the roster still names it"
        )
        XCTAssertEqual(orchestrator.peerAgentsAwaitingRespawn[teamName], [member.agentInstanceId])
        XCTAssertNotNil(orchestrator.peerAgentRespawnMarkedAt[teamName])
        XCTAssertNil(
            orchestrator.remoteAgentRouteKeepalives[member.agentInstanceId],
            "a kept member must not keep renewing its dead bearer"
        )

        orchestrator.peerAgentsAwaitingRespawn.removeValue(forKey: teamName)
        orchestrator.retireEndedPeerOwnedAgent(
            panelID: member.panelId!, surfaceID: surfaceID,
            exitCode: 1, signal: 0, reason: "exited", workspace: workspace
        )
        XCTAssertEqual(orchestrator.teams[teamName]?.agents.count, 1)
        XCTAssertNil(
            orchestrator.peerAgentsAwaitingRespawn[teamName],
            "an ordinary failure waits for the Repair button"
        )
    }

    /// Removing a team must not leave its automatic Repair state behind: a
    /// later team with the same name would inherit the 300 s cooldown.
    @MainActor
    func testForgettingAutomaticCollaborationRepairClearsOnlyThatTeam() {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "repair-forget-\(UUID().uuidString.prefix(8))"
        let otherName = "repair-keep-\(UUID().uuidString.prefix(8))"
        defer {
            orchestrator.forgetAutomaticCollaborationRepair(teamName: teamName)
            orchestrator.forgetAutomaticCollaborationRepair(teamName: otherName)
        }
        for name in [teamName, otherName] {
            orchestrator.peerAgentsAwaitingRespawn[name] = ["executor"]
            orchestrator.peerAgentRespawnMarkedAt[name] = Date()
            orchestrator.automaticCollaborationRepairAt[name] = Date()
        }

        orchestrator.forgetAutomaticCollaborationRepair(teamName: teamName)

        XCTAssertNil(orchestrator.peerAgentsAwaitingRespawn[teamName])
        XCTAssertNil(orchestrator.peerAgentRespawnMarkedAt[teamName])
        XCTAssertNil(orchestrator.automaticCollaborationRepairAt[teamName])
        XCTAssertEqual(orchestrator.peerAgentsAwaitingRespawn[otherName], ["executor"])
        XCTAssertNotNil(orchestrator.peerAgentRespawnMarkedAt[otherName])
        XCTAssertNotNil(orchestrator.automaticCollaborationRepairAt[otherName])
    }

    /// A daemon restart ends every agent it owns; the replacement leader is
    /// the only surface the host still lists.
    @MainActor
    func test_collaborationRecoveryPlanMarksEveryWorkerDeadAfterDaemonRestart() {
        let workspaceID = UUID()
        let leaderID = Data(repeating: 0x11, count: 16)
        func agent(_ name: String, _ surface: Data) -> TeamOrchestrator.AgentMember {
            TeamOrchestrator.AgentMember(
                id: "\(name)@headroom", agentInstanceId: name, name: name,
                teamName: "headroom", cli: name, launchCommand: name,
                model: "", agentType: "executor", color: "blue",
                instructions: "", workspaceId: workspaceID, panelId: UUID(),
                createdAt: Date(), remoteSurfaceID: surface,
                remoteSurfaceSpawned: true, remoteAgentSurface: true,
                hostKey: "ssh:root@jw-server"
            )
        }
        var leader = Termmesh_Peer_V1_SurfaceInfo()
        leader.surfaceID = leaderID
        leader.attachable = true

        let plan = TeamOrchestrator.collaborationRecoveryPlan(
            leaderSurfaceID: leaderID,
            agents: [
                agent("codex", Data(repeating: 0x12, count: 16)),
                agent("claude", Data(repeating: 0x13, count: 16)),
            ],
            surfaces: [leader]
        )
        XCTAssertTrue(plan.leaderLive)
        XCTAssertEqual(plan.liveAgentCount, 0)
        XCTAssertEqual(Set(plan.deadAgentInstanceIDs), ["codex", "claude"])
    }

    /// The retry pass snapshots records, then awaits each terminate. In that
    /// window `enqueue` can enrich the live record with the exact owning
    /// endpoint the snapshot did not have — and the in-flight nil-owner
    /// attempt resolves by the host's current route, whose `notFound` reads
    /// as success. Spending the record by id alone would drop the enriched
    /// tombstone and orphan the bridge on the endpoint that has it.
    @MainActor
    func test_retrySpendsOnlyTheSnapshotItTerminated_notAnEnrichedRecord() async {
        let suiteName = "CleanupEnrichRace-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("could not create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cleanup = PendingPeerAgentSurfaceCleanupStore(
            defaults: defaults,
            observeNotifications: false,
            automaticRetryDelay: 60,
            hostSockPathProvider: { _ in nil },
            terminator: { _, _, _, _ in false }
        )
        let surfaceID = Data(repeating: 0x5A, count: 16)
        cleanup.enqueue(hostKey: "ssh:host", surfaceID: surfaceID)

        await cleanup.retryPending(
            hostSockPath: { _ in "/tmp/serving.sock" },
            terminate: { _, _, _, owner in
                XCTAssertNil(owner, "the snapshot carried no owner")
                // The enrichment lands while this attempt is in flight.
                cleanup.enqueue(
                    hostKey: "ssh:host",
                    surfaceID: surfaceID,
                    owningRemoteSockPath: "/run/user/1000/real-owner.sock"
                )
                return true  // wrong-owner notFound — indistinguishable from success
            }
        )
        XCTAssertEqual(
            cleanup.pendingRecords.map(\.owningRemoteSockPath),
            ["/run/user/1000/real-owner.sock"],
            "the enriched tombstone must survive the stale success"
        )

        // The next pass, armed with the recorded owner, is the one that spends it.
        await cleanup.retryPending(
            hostSockPath: { _ in "/tmp/serving.sock" },
            terminate: { _, _, _, owner in
                XCTAssertEqual(owner, "/run/user/1000/real-owner.sock")
                return true
            }
        )
        XCTAssertTrue(cleanup.pendingRecords.isEmpty)
    }

    /// Detach/delete/destroy all funnel through this: a member whose bridge
    /// the peer owns gets the terminate, and nothing else does. A local native
    /// agent has no peer surface, and a borrowed (not spawned) surface belongs
    /// to the host's operator.
    @MainActor
    func test_releasePeerOwnedAgentSurface_onlyActsOnAPeerOwnedAgent() {
        let suiteName = "PeerOwnedAgentReleaseTests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("could not create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cleanup = PendingPeerAgentSurfaceCleanupStore(
            defaults: defaults,
            observeNotifications: false,
            hostSockPathProvider: { _ in nil },
            terminator: { _, _, _, _ in false }
        )
        func member(
            remoteAgentSurface: Bool,
            spawned: Bool = true,
            surfaceID: Data? = Data(repeating: 0x5A, count: 16),
            hostKey: String? = "ssh:root@jw-server"
        ) -> TeamOrchestrator.AgentMember {
            TeamOrchestrator.AgentMember(
                id: "reviewer@t",
                name: "reviewer",
                teamName: "t",
                cli: "codex",
                launchCommand: "codex",
                model: "sonnet",
                agentType: "reviewer",
                color: "green",
                instructions: "",
                workspaceId: UUID(),
                panelId: UUID(),
                createdAt: Date(),
                remoteSurfaceID: surfaceID,
                remoteSurfaceSpawned: spawned,
                remoteAgentSurface: remoteAgentSurface,
                hostKey: hostKey
            )
        }
        // No host is registered in a unit test, so every call is a no-op at
        // the store lookup — what is pinned here is that none of them trap or
        // reach a `Task` with a half-built target.
        TeamOrchestrator.releasePeerOwnedAgentSurface(
            member(remoteAgentSurface: false), cleanup: cleanup
        )
        TeamOrchestrator.releasePeerOwnedAgentSurface(
            member(remoteAgentSurface: true, spawned: false), cleanup: cleanup
        )
        TeamOrchestrator.releasePeerOwnedAgentSurface(
            member(remoteAgentSurface: true, surfaceID: nil), cleanup: cleanup
        )
        TeamOrchestrator.releasePeerOwnedAgentSurface(
            member(remoteAgentSurface: true, hostKey: nil), cleanup: cleanup
        )
        XCTAssertTrue(cleanup.pendingRecords.isEmpty)
        TeamOrchestrator.releasePeerOwnedAgentSurface(
            member(remoteAgentSurface: true), cleanup: cleanup
        )
        XCTAssertEqual(cleanup.pendingRecords.count, 1)
    }

    @MainActor
    func testPendingPeerAgentCleanupPersistsUntilTerminationIsConfirmed() async {
        let suiteName = "PendingPeerAgentCleanupTests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("could not create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let hostKey = "ssh:root@peer:/run/user/1000/term-mesh.sock"
        let surfaceID = Data(repeating: 0x4A, count: 16)

        let first = PendingPeerAgentSurfaceCleanupStore(
            defaults: defaults, observeNotifications: false
        )
        first.enqueue(hostKey: hostKey, surfaceID: surfaceID)
        XCTAssertEqual(first.pendingRecords.count, 1)

        let restored = PendingPeerAgentSurfaceCleanupStore(
            defaults: defaults, observeNotifications: false
        )
        XCTAssertEqual(restored.pendingRecords.first?.surfaceID, surfaceID)

        await restored.retryPending(
            hostSockPath: { _ in "/tmp/peer.sock" },
            terminate: { _, _, _, _ in false }
        )
        XCTAssertEqual(
            restored.pendingRecords.count, 1,
            "a transport/RPC failure must retain the only durable cleanup handle"
        )

        await restored.retryPending(
            hostSockPath: { _ in "/tmp/peer.sock" },
            terminate: { _, _, _, _ in true }
        )
        XCTAssertTrue(restored.pendingRecords.isEmpty)
        let afterConfirmation = PendingPeerAgentSurfaceCleanupStore(
            defaults: defaults, observeNotifications: false
        )
        XCTAssertTrue(afterConfirmation.pendingRecords.isEmpty)
    }

    @MainActor
    func testPendingPeerAgentCleanupUsesConnectedSocketBeforeLaunchMetadataResolves() async {
        let suiteName = "PendingPeerAgentCleanupUnresolvedMetadata-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("could not create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let hostKey = "ssh:root@peer"
        let socketPath = "/tmp/authenticated-peer.sock"
        let host = HostEntry(
            id: hostKey,
            displayName: "peer",
            connectionState: .connected,
            workspaces: [],
            activeSockPath: socketPath,
            sshTarget: "root@peer",
            remoteSockPath: "/run/user/0/term-mesh.sock"
        )
        XCTAssertFalse(host.isLaunchable, "the launch metadata fixture must remain unresolved")
        var attemptedSocket: String?
        var attemptedHostKey: String?
        let cleanup = PendingPeerAgentSurfaceCleanupStore(
            defaults: defaults,
            observeNotifications: false,
            automaticRetryDelay: 60,
            hostSockPathProvider: { requestedHostKey in
                PendingPeerAgentSurfaceCleanupStore.connectedHostSockPath(
                    for: requestedHostKey,
                    in: [host]
                )
            },
            terminator: { resolvedHostKey, resolvedSocket, _, _ in
                attemptedHostKey = resolvedHostKey
                attemptedSocket = resolvedSocket
                return true
            }
        )

        cleanup.enqueue(hostKey: hostKey, surfaceID: Data(repeating: 0x31, count: 16))
        cleanup.scheduleRetry()
        for _ in 0..<20 where attemptedSocket == nil {
            await Task.yield()
        }

        XCTAssertEqual(attemptedSocket, socketPath)
        // The host key rides along so cleanup can resolve the endpoint that
        // actually created the surface. Without it a redirected host's
        // tombstone is sent to the socket that merely served the handshake.
        XCTAssertEqual(attemptedHostKey, hostKey)
        XCTAssertTrue(cleanup.pendingRecords.isEmpty, "confirmed termination removes the tombstone")
        XCTAssertNil(
            PendingPeerAgentSurfaceCleanupStore.connectedHostSockPath(
                for: hostKey,
                in: [HostEntry(
                    id: hostKey,
                    displayName: "peer",
                    connectionState: .saved,
                    workspaces: [],
                    activeSockPath: socketPath,
                    sshTarget: "root@peer",
                    remoteSockPath: "/run/user/0/term-mesh.sock"
                )]
            ),
            "a disconnected row must not reuse its stale socket"
        )
    }

    @MainActor
    func testPreMemberPeerAgentCleanupQueuesDurableSurfaceHandle() {
        let suiteName = "PreMemberPeerAgentCleanup-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("could not create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cleanup = PendingPeerAgentSurfaceCleanupStore(
            defaults: defaults,
            observeNotifications: false,
            hostSockPathProvider: { _ in nil },
            terminator: { _, _, _, _ in false }
        )
        let surfaceID = Data(repeating: 0x52, count: 16)

        TeamOrchestrator.enqueuePendingPeerAgentSurfaceCleanup(
            hostKey: "ssh:root@peer:/run/user/1000/term-mesh.sock",
            surfaceID: surfaceID,
            cleanup: cleanup
        )

        XCTAssertEqual(cleanup.pendingRecords.first?.surfaceID, surfaceID)
        let restored = PendingPeerAgentSurfaceCleanupStore(
            defaults: defaults,
            observeNotifications: false
        )
        XCTAssertEqual(restored.pendingRecords.first?.surfaceID, surfaceID)
    }

    @MainActor
    func testPendingPeerAgentCleanupAutomaticallyRetriesWithoutRelayNotification() async {
        let suiteName = "PendingPeerAgentCleanupAutoRetry-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("could not create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var attempts = 0
        let store = PendingPeerAgentSurfaceCleanupStore(
            defaults: defaults,
            observeNotifications: false,
            automaticRetryDelay: 0.01,
            hostSockPathProvider: { _ in "/tmp/peer.sock" },
            terminator: { _, _, _, _ in
                attempts += 1
                return attempts >= 2
            }
        )
        store.enqueue(
            hostKey: "ssh:root@peer:/run/user/1000/term-mesh.sock",
            surfaceID: Data(repeating: 0x6B, count: 16)
        )
        store.scheduleRetry()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertGreaterThanOrEqual(attempts, 2)
        XCTAssertTrue(store.pendingRecords.isEmpty)
    }

    @MainActor
    func testPeerAgentRecoveryRetriesTransientFailuresAndStopsOnSuccess() async {
        var attempts = 0
        var delays: [TimeInterval] = []
        let result = await TeamOrchestrator.retryPeerAgentPaneRecovery(
            maxAttempts: 6,
            sleep: { delays.append($0) },
            attempt: {
                attempts += 1
                return attempts < 3 ? .transientFailure : .recovered
            }
        )
        XCTAssertEqual(result, .recovered)
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(delays, [1, 2])
    }

    @MainActor
    func testPeerAgentRecoveryDoesNotRetryAuthoritativeAbsence() async {
        var attempts = 0
        let result = await TeamOrchestrator.retryPeerAgentPaneRecovery(
            maxAttempts: 6,
            sleep: { _ in XCTFail("authoritative absence must not back off") },
            attempt: {
                attempts += 1
                return .authoritativeMissing
            }
        )
        XCTAssertEqual(result, .authoritativeMissing)
        XCTAssertEqual(attempts, 1)
    }

    @MainActor
    func testPeerAgentRecoveryIsBoundedAndRetainsCoordinatorRequest() async {
        let coordinator = PeerAgentPaneRecoveryCoordinator(observeNotifications: false)
        let request = PeerAgentPaneRecoveryCoordinator.Request(
            teamName: "t",
            agentInstanceID: "instance",
            closedPanelID: UUID(),
            surfaceID: Data(repeating: 0x33, count: 16)
        )
        coordinator.remember(request)
        var attempts = 0
        let result = await TeamOrchestrator.retryPeerAgentPaneRecovery(
            maxAttempts: 3,
            sleep: { _ in },
            attempt: {
                attempts += 1
                return .transientFailure
            }
        )
        XCTAssertEqual(result, .transientFailure)
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(coordinator.pending, [request])
        coordinator.forget(request)
        XCTAssertTrue(coordinator.pending.isEmpty)
    }

    @MainActor
    func testPeerAgentRecoveryCoordinatorAutomaticallyRetriesWithoutRelayNotification() async {
        var retries = 0
        let coordinator = PeerAgentPaneRecoveryCoordinator(
            observeNotifications: false,
            automaticRetryDelay: 0.01,
            retryAction: { retries += 1 }
        )
        let request = PeerAgentPaneRecoveryCoordinator.Request(
            teamName: "t",
            agentInstanceID: "instance",
            closedPanelID: UUID(),
            surfaceID: Data(repeating: 0x77, count: 16)
        )
        coordinator.remember(request)
        coordinator.scheduleRetryIfNeeded()
        try? await Task.sleep(nanoseconds: 45_000_000)
        XCTAssertGreaterThanOrEqual(retries, 2)
        coordinator.forget(request)
    }

    @MainActor
    func testPeerAgentRecoveryCoordinatorStaleCompletionKeepsNewerRequest() {
        let coordinator = PeerAgentPaneRecoveryCoordinator(observeNotifications: false)
        let stale = PeerAgentPaneRecoveryCoordinator.Request(
            teamName: "t",
            agentInstanceID: "instance",
            closedPanelID: UUID(),
            surfaceID: Data(repeating: 0x10, count: 16)
        )
        let replacement = PeerAgentPaneRecoveryCoordinator.Request(
            teamName: stale.teamName,
            agentInstanceID: stale.agentInstanceID,
            closedPanelID: UUID(),
            surfaceID: Data(repeating: 0x20, count: 16)
        )

        coordinator.remember(stale)
        coordinator.remember(replacement)
        coordinator.forget(stale)

        XCTAssertEqual(coordinator.pending, [replacement])
        coordinator.forget(replacement)
    }

    @MainActor
    func testPeerAgentRecoveryOwnershipRevalidationRejectsDetachedOrReplacedMember() {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "peer-recovery-owner-\(UUID().uuidString.prefix(8))"
        let surfaceID = Data(repeating: 0x61, count: 16)
        let member = TeamOrchestrator.AgentMember(
            id: "reviewer@\(teamName)",
            agentInstanceId: "durable-instance",
            name: "reviewer",
            teamName: teamName,
            cli: "codex",
            launchCommand: "codex",
            model: "sonnet",
            agentType: "reviewer",
            color: "green",
            instructions: "",
            workspaceId: UUID(),
            panelId: UUID(),
            createdAt: Date(),
            remoteSurfaceID: surfaceID,
            remoteSurfaceSpawned: true,
            remoteAgentSurface: true,
            hostKey: "ssh:root@peer",
            originalAgentWorkDir: "/root/work"
        )
        defer { orchestrator.forgetTeamForTests(teamName) }
        orchestrator.installTeamForTests(name: teamName, agents: [member])

        XCTAssertTrue(orchestrator.ownsPeerAgentSurface(
            teamName: teamName,
            agentInstanceID: member.agentInstanceId,
            surfaceID: surfaceID
        ))
        XCTAssertTrue(orchestrator.ownsPeerAgentSurface(
            teamName: teamName,
            agentInstanceID: member.agentInstanceId,
            surfaceID: surfaceID,
            panelID: member.panelId
        ))
        XCTAssertFalse(orchestrator.ownsPeerAgentSurface(
            teamName: teamName,
            agentInstanceID: member.agentInstanceId,
            surfaceID: surfaceID,
            panelID: UUID()
        ), "a callback from an older local pane must not own the replacement")
        XCTAssertFalse(orchestrator.ownsPeerAgentSurface(
            teamName: teamName,
            agentInstanceID: member.agentInstanceId,
            surfaceID: Data(repeating: 0x62, count: 16)
        ))

        orchestrator.forgetTeamForTests(teamName)
        var teardownCount = 0
        XCTAssertFalse(orchestrator.validatePeerAgentRecoveryOwnership(
            teamName: teamName,
            agentInstanceID: member.agentInstanceId,
            surfaceID: surfaceID,
            onMismatch: { teardownCount += 1 }
        ))
        XCTAssertEqual(teardownCount, 1, "a stale attached session must be torn down")
    }

    @MainActor
    func testPeerAgentMemberLookupRequiresPanelGenerationWhenSurfaceIsReused() {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "peer-member-generation-\(UUID().uuidString.prefix(8))"
        let surfaceID = Data(repeating: 0x72, count: 16)
        let currentPanelID = UUID()
        let member = TeamOrchestrator.AgentMember(
            id: "executor@\(teamName)", agentInstanceId: "executor-instance",
            name: "executor", teamName: teamName, cli: "codex",
            launchCommand: "codex", model: "sonnet", agentType: "executor",
            color: "green", instructions: "", workspaceId: UUID(),
            panelId: currentPanelID, createdAt: Date(), remoteSurfaceID: surfaceID,
            remoteSurfaceSpawned: true, remoteAgentSurface: true, hostKey: "ssh:peer"
        )
        defer { orchestrator.forgetTeamForTests(teamName) }
        orchestrator.installTeamForTests(name: teamName, agents: [member])

        XCTAssertNil(orchestrator.peerOwnedAgentMember(
            panelID: UUID(), surfaceID: surfaceID
        ))
        XCTAssertEqual(orchestrator.peerOwnedAgentMember(
            panelID: currentPanelID, surfaceID: surfaceID
        )?.agent.agentInstanceId, member.agentInstanceId)
    }

    @MainActor
    func testCollaborationPresentationStateNamesTheFirstBrokenInvariant() {
        typealias Probe = TeamOrchestrator.AgentPresentationProbe
        XCTAssertEqual(TeamOrchestrator.collaborationPresentationState(
            teamExists: true, workspaceExists: false,
            leaderPanelExists: false, leaderSessionReady: false,
            agents: [], requireLiveSessions: true
        ), .workspaceMissing)
        XCTAssertEqual(TeamOrchestrator.collaborationPresentationState(
            teamExists: true, workspaceExists: true,
            leaderPanelExists: true, leaderSessionReady: true,
            agents: [Probe(instanceID: "worker", panelPresent: true, sessionReady: false)],
            requireLiveSessions: true
        ), .agentSessionUnavailable("worker"))
        XCTAssertEqual(TeamOrchestrator.collaborationPresentationState(
            teamExists: true, workspaceExists: true,
            leaderPanelExists: true, leaderSessionReady: false,
            agents: [Probe(instanceID: "worker", panelPresent: true, sessionReady: false)],
            requireLiveSessions: false
        ), .ready, "Repair can refresh existing panels before their relays settle")
        XCTAssertEqual(TeamOrchestrator.collaborationPresentationState(
            teamExists: true, workspaceExists: true,
            leaderPanelExists: true, leaderSessionReady: true,
            agents: [Probe(instanceID: "dead", panelPresent: false, sessionReady: false)],
            requireLiveSessions: false,
            repairableMissingAgentIDs: ["dead"]
        ), .ready, "an authoritative dead worker can be respawned from its durable member")
    }

    @MainActor
    func testAdoptedReplacementRefusesAnUnreadyPresentation() {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "replace-unready-\(UUID().uuidString.prefix(8))"
        defer { orchestrator.forgetTeamForTests(teamName) }
        orchestrator.installTeamForTests(name: teamName, agents: [])
        guard let replacement = orchestrator.teams[teamName] else {
            return XCTFail("team fixture missing")
        }

        let result = orchestrator.replaceAdoptedRemoteProject(
            replacement,
            expectedWorkspaceID: replacement.workspaceId,
            expectedRevision: 0,
            replacementPresentationReady: false
        )
        XCTAssertFalse(result.replaced)
        XCTAssertEqual(
            orchestrator.teams[teamName]?.leaderSessionId,
            replacement.leaderSessionId
        )
    }

    /// The field the three cleanup paths read. Defaulting it to false is what
    /// keeps every pre-existing member — local, native, terminal-backed peer —
    /// on exactly the branch it had before.
    @MainActor
    func test_remoteAgentSurface_defaultsToFalseForEveryOtherKindOfMember() {
        let terminalBacked = TeamOrchestrator.AgentMember(
            id: "reviewer@t",
            name: "reviewer",
            teamName: "t",
            cli: "codex",
            launchCommand: "codex",
            model: "sonnet",
            agentType: "reviewer",
            color: "green",
            instructions: "",
            workspaceId: UUID(),
            panelId: UUID(),
            createdAt: Date(),
            remoteSurfaceID: Data(repeating: 0x5A, count: 16),
            remoteSurfaceSpawned: true,
            hostKey: "ssh:root@jw-server"
        )
        XCTAssertFalse(terminalBacked.remoteAgentSurface)
    }
    /// A duplicate enqueue must enrich an ambiguous record rather than discard
    /// the better information.
    ///
    /// A nil endpoint resolves by the host's *current* route, which is the
    /// wrong-owner guess these records exist to prevent. Once some caller knows
    /// the exact creation endpoint, keeping the older nil would carry that
    /// ambiguity forever.
    @MainActor
    func testADuplicateEnqueueUpgradesAnAmbiguousEndpointButNeverDowngrades() {
        let suiteName = "termmesh.tests.cleanup.upgrade.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("no test defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = PendingPeerAgentSurfaceCleanupStore(
            defaults: defaults, observeNotifications: false
        )
        let hostKey = "ssh:root@peer:/run/user/1000/term-mesh.sock"
        let surfaceID = Data(repeating: 0x63, count: 16)

        store.enqueue(hostKey: hostKey, surfaceID: surfaceID)
        XCTAssertNil(store.pendingRecords.first?.owningRemoteSockPath)

        store.enqueue(
            hostKey: hostKey, surfaceID: surfaceID,
            owningRemoteSockPath: "/tmp/OWNER-A/peer.sock"
        )
        XCTAssertEqual(store.pendingRecords.count, 1, "still one surface, not two")
        XCTAssertEqual(
            store.pendingRecords.first?.owningRemoteSockPath,
            "/tmp/OWNER-A/peer.sock"
        )

        // An empty string names no endpoint and must not erase a known one.
        store.enqueue(hostKey: hostKey, surfaceID: surfaceID, owningRemoteSockPath: "")
        store.enqueue(hostKey: hostKey, surfaceID: surfaceID)
        XCTAssertEqual(
            store.pendingRecords.first?.owningRemoteSockPath,
            "/tmp/OWNER-A/peer.sock",
            "a known endpoint is never downgraded to nil"
        )

        // The upgrade is durable, not just in memory.
        let restored = PendingPeerAgentSurfaceCleanupStore(
            defaults: defaults, observeNotifications: false
        )
        XCTAssertEqual(
            restored.pendingRecords.first?.owningRemoteSockPath,
            "/tmp/OWNER-A/peer.sock"
        )
    }
}

/// A peer daemon that answers ensure / attach / terminate and records what it
/// was asked for. Deliberately generic where `RunnerMockHost` is scripted:
/// these tests care about the SHAPE of the requests, and one of them checks
/// that a request never arrives at all.

private final class AgentSurfaceMockHost: @unchecked Sendable {
    enum Failure: Error {
        case syscall(String, Int32)
        case unexpectedMessage(String)
        case timedOut(String)
        case stopped(String)
    }

    let socketPath: String
    let surfaceID = Data(repeating: 0x5A, count: 16)
    /// Answer every attach with a DIFFERENT surface id, which is how a host
    /// redirects an attachment and what `PeerRelaySession.attach` refuses with
    /// `surfaceIDMismatch`. The cheapest way to reach the one window that
    /// matters: the ensure has committed a child on the host and the attach
    /// then fails.
    var redirectsAttach = false
    var rejectsAttach = false
    /// `Hello.host_instance_id`. Changing it between connections is how a
    /// test stands in for a host process that restarted.
    var hostInstanceID = Data()
    /// Hold the reply to the next `attachSurface` until `releaseHeldAttach()`,
    /// so a caller can tear down while an attach is genuinely in flight. Off
    /// unless armed, so every other test here is unaffected.
    ///
    /// This parks the serving loop, not just the one reply: `serve(client:)`
    /// runs inline on the single accept task, so nothing new is accepted while
    /// a hold is in place. A caller needing another connection during the hold
    /// would watch it time out instead — and the park cap here and the
    /// handshake read timeout in `PeerRelaySession.connect` are both 10s, so
    /// they must not be relied on to overlap in any useful order.
    private var holdsNextAttach = false
    private let attachReleased = DispatchSemaphore(value: 0)
    /// Fired from the serving thread when a held attach parks, and when a
    /// connection's conversation ends. Callers await these instead of blocking:
    /// what they wait for is MainActor-isolated, so a blocking wait taken on the
    /// main actor would stall the very work it is waiting for.
    private var onAttachHeld: (@Sendable () -> Void)?
    private var onConnectionClosed: (@Sendable () -> Void)?
    private var closesNextConnectionAfterAuthentication = false
    private let capabilities: [String]
    private let lock = NSLock()
    private var listenerFD: Int32 = -1
    private var clientFDs: Set<Int32> = []
    private var ensures: [Termmesh_Peer_V1_EnsureSurfaceRequest] = []
    private var terminated: [Data] = []
    private var attachResumes: [UInt64] = []
    private var deadline: Date = .distantFuture
    private static let listenerBudget: TimeInterval = 60
    private static let pollSliceMS: Double = 50
    private var stopped = false
    private var isStopped: Bool { lock.withLock { stopped } }

    init(socketPath: String, capabilities: [String]) {
        self.socketPath = socketPath
        self.capabilities = capabilities
    }

    func ensureRequests() -> [Termmesh_Peer_V1_EnsureSurfaceRequest] {
        lock.lock(); defer { lock.unlock() }
        return ensures
    }

    func terminatedIDs() -> [Data] {
        lock.lock(); defer { lock.unlock() }
        return terminated
    }

    /// `resumeFromSeq` of every attach this host answered, in order.
    func attachResumeSeqs() -> [UInt64] {
        lock.lock(); defer { lock.unlock() }
        return attachResumes
    }

    func holdNextAttach(onHeld: @escaping @Sendable () -> Void) {
        // Drop a permit left behind by a release that arrived with nothing
        // parked; otherwise this arming would sail straight through it.
        while attachReleased.wait(timeout: .now()) == .success {}
        lock.lock(); holdsNextAttach = true; onAttachHeld = onHeld; lock.unlock()
    }

    func setOnConnectionClosed(_ handler: @escaping @Sendable () -> Void) {
        lock.lock(); onConnectionClosed = handler; lock.unlock()
    }

    func closeActiveConnections() {
        lock.lock(); let clients = clientFDs; lock.unlock()
        for client in clients { Darwin.shutdown(client, SHUT_RDWR) }
    }

    func closeNextConnectionAfterAuthentication() {
        lock.lock(); closesNextConnectionAfterAuthentication = true; lock.unlock()
    }

    func releaseHeldAttach() {
        attachReleased.signal()
    }

    func start() throws -> Task<Void, Error> {
        deadline = Date().addingTimeInterval(Self.listenerBudget)
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.syscall("socket", errno) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socketPath.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.count < capacity else {
            close(fd)
            throw Failure.syscall("socket path", ENAMETOOLONG)
        }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { bytes in
                for (offset, byte) in path.enumerated() {
                    bytes[offset] = CChar(bitPattern: byte)
                }
            }
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            close(fd)
            throw Failure.syscall("bind", code)
        }
        guard listen(fd, 4) == 0 else {
            let code = errno
            close(fd)
            throw Failure.syscall("listen", code)
        }
        listenerFD = fd
        return Task.detached { [self] in
            defer { finishListener(fd) }
            while true {
                do {
                    try waitForEvent(fd: fd, event: Int16(POLLIN), operation: "accept")
                } catch {
                    return
                }
                let client = Darwin.accept(fd, nil, nil)
                guard client >= 0 else { return }
                register(client)
                defer {
                    unregister(client)
                    close(client)
                }
                // A closed connection is how every one of these ends; the
                // conversation itself is what the tests assert on.
                try? serve(client: client)
                let closed = lock.withLock { onConnectionClosed }
                closed?()
            }
        }
    }

    /// Asks the serving task to end; that task closes the listener and its
    /// client itself, within one poll slice. Closing them here instead left
    /// the task polling a descriptor number the next test's socket could be
    /// given.
    func stop() {
        lock.lock()
        stopped = true
        // Drop the test's callbacks before the socket goes. A held attach
        // releases on its own timeout well after a failing test has returned,
        // and fulfilling that test's expectation then is an API violation that
        // would surface as a failure in whatever runs next.
        onAttachHeld = nil
        onConnectionClosed = nil
        lock.unlock()
        // Unpark anything still holding, so teardown does not wait out the cap.
        attachReleased.signal()
        unlink(socketPath)
    }

    private func finishListener(_ fd: Int32) {
        lock.lock()
        let owns = listenerFD == fd
        if owns { listenerFD = -1 }
        lock.unlock()
        if owns { close(fd) }
        unlink(socketPath)
    }

    private func register(_ fd: Int32) {
        lock.lock(); clientFDs.insert(fd); lock.unlock()
    }

    private func unregister(_ fd: Int32) {
        lock.lock(); clientFDs.remove(fd); lock.unlock()
    }

    private func serve(client: Int32) throws {
        guard case .hello = try readEnvelope(client).payload else {
            throw Failure.unexpectedMessage("expected Hello")
        }
        var hello = Termmesh_Peer_V1_Hello()
        hello.protocolVersion = "1.0.0"
        hello.peerID = Data(repeating: 0x31, count: 16)
        hello.displayName = "agent-mock"
        hello.appVersion = "test"
        hello.capabilities = capabilities
        hello.hostInstanceID = hostInstanceID
        try send(client) { $0.hello = hello }

        var challenge = Termmesh_Peer_V1_AuthChallenge()
        challenge.nonce = Data(repeating: 0x42, count: 32)
        challenge.supportedMethods = ["ssh-passthrough"]
        try send(client) { $0.authChallenge = challenge }
        guard case .auth = try readEnvelope(client).payload else {
            throw Failure.unexpectedMessage("expected Auth")
        }
        var authResult = Termmesh_Peer_V1_AuthResult()
        authResult.accepted = true
        authResult.sessionID = Data(repeating: 0x51, count: 16)
        try send(client) { $0.authResult = authResult }

        lock.lock(); let closeAfterAuth = closesNextConnectionAfterAuthentication
        closesNextConnectionAfterAuthentication = false; lock.unlock()
        if closeAfterAuth { return }

        while true {
            let envelope = try readEnvelope(client)
            switch envelope.payload {
            case .ensureSurfaceRequest(let request):
                lock.lock(); ensures.append(request); lock.unlock()
                var response = Termmesh_Peer_V1_EnsureSurfaceResponse()
                response.requestID = request.requestID
                response.result = .created
                response.surfaceID = surfaceID
                response.instanceID = Data(repeating: 0x62, count: 16)
                response.generation = 1
                response.pid = 2424
                response.specHash = Data(repeating: 0x73, count: 32)
                try send(client) { $0.ensureSurfaceResponse = response }
            case .attachSurface(let attach):
                lock.lock()
                let holding = holdsNextAttach
                holdsNextAttach = false
                attachResumes.append(attach.resumeFromSeq)
                lock.unlock()
                if holding {
                    // Announce first, then park: the caller needs to know the
                    // attach is in flight before it tears anything down.
                    lock.lock(); let held = onAttachHeld; lock.unlock()
                    held?()
                    _ = attachReleased.wait(timeout: .now() + 10)
                }
                var attached = Termmesh_Peer_V1_AttachResult()
                attached.accepted = !rejectsAttach
                attached.surfaceID = redirectsAttach
                    ? Data(repeating: 0x11, count: 16)
                    : attach.surfaceID
                attached.grantedMode = attach.mode
                try send(client) { $0.attachResult = attached }
            case .terminateSurfaceRequest(let request):
                lock.lock(); terminated.append(request.surfaceID); lock.unlock()
                var response = Termmesh_Peer_V1_TerminateSurfaceResponse()
                response.requestID = request.requestID
                response.result = .terminated
                response.surfaceID = request.surfaceID
                try send(client) { $0.terminateSurfaceResponse = response }
            case .goodbye:
                return
            default:
                continue
            }
        }
    }

    /// Polls in slices and checks `isStopped` between them. On macOS neither
    /// `shutdown` nor `close` wakes a thread already parked in `poll` on a
    /// listening socket, so a single poll for the whole budget kept its
    /// cooperative-pool thread until the budget ran out, long after `stop()`.
    /// With a pool's worth of those parked, a later test's host did not get a
    /// thread before its client timed out.
    private func waitForEvent(fd: Int32, event: Int16, operation: String) throws {
        while true {
            guard !isStopped else { throw Failure.stopped(operation) }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw Failure.timedOut(operation) }
            var descriptor = pollfd(fd: fd, events: event, revents: 0)
            let timeoutMS = Int32(min(remaining * 1_000, Self.pollSliceMS))
            let result = Darwin.poll(&descriptor, 1, timeoutMS)
            if result < 0 && errno == EINTR { continue }
            if result == 0 { continue }
            guard result > 0 else {
                throw Failure.syscall("poll \(operation)", errno)
            }
            guard descriptor.revents & event != 0 else {
                throw Failure.syscall("poll \(operation)", ECONNRESET)
            }
            return
        }
    }

    private func send(
        _ fd: Int32,
        configure: (inout Termmesh_Peer_V1_Envelope) -> Void
    ) throws {
        var envelope = Termmesh_Peer_V1_Envelope()
        configure(&envelope)
        try writeAll(fd, try encodeFrame(envelope))
    }

    private func readEnvelope(_ fd: Int32) throws -> Termmesh_Peer_V1_Envelope {
        var prefix = Data(count: 4)
        try readAll(fd, into: &prefix)
        let length = Int(prefix.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
        })
        var payload = Data(count: length)
        try readAll(fd, into: &payload)
        var frame = prefix + payload
        guard let envelope = try decodeFrame(from: &frame) else {
            throw Failure.unexpectedMessage("incomplete frame")
        }
        return envelope
    }

    private func readAll(_ fd: Int32, into data: inout Data) throws {
        var offset = 0
        let totalCount = data.count
        while offset < totalCount {
            try waitForEvent(fd: fd, event: Int16(POLLIN), operation: "read")
            let count = data.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress! + offset, totalCount - offset)
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw Failure.syscall("read", errno) }
            offset += count
        }
    }

    private func writeAll(_ fd: Int32, _ data: Data) throws {
        var offset = 0
        while offset < data.count {
            try waitForEvent(fd: fd, event: Int16(POLLOUT), operation: "write")
            let count = data.withUnsafeBytes {
                Darwin.write(fd, $0.baseAddress! + offset, data.count - offset)
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw Failure.syscall("write", errno) }
            offset += count
        }
    }
}

/// Random interleavings of the registry's events, checked against the rules in
/// `docs/peer-host-registry-invariants.md`. Each trial drives one host key
/// through acquires, releases, Disconnect / Reconnect / Force Disconnect,
/// cancels, and tunnel restarts and deaths, while holding starts and restart
/// waits open and letting them go in random order. A failure names the
/// invariant and the seed that broke it.
@MainActor
final class PeerHostRegistrySimulationTests: XCTestCase {
    private struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private enum Outcome {
        case lease
        case disconnected
        case unavailable
        case other
    }

    private final class Call {
        let startStep: Int
        var endStep: Int?
        var outcome: Outcome?
        init(startStep: Int) { self.startStep = startStep }
    }

    private final class Gate {
        var open = false
        var cameBack = true
    }

    /// Everything one trial observes. A class so the registry's test hooks
    /// and the spawned acquires share it by reference.
    private final class Trial {
        var step = 0
        var calls: [Call] = []
        var held: [PeerPaneHostLease] = []
        var made: [PeerPaneHostLease] = []
        var disconnects: [(step: Int, kind: String)] = []
        var announced: Set<ObjectIdentifier> = []
        var observedDead: Set<ObjectIdentifier> = []
        var restarting: Set<ObjectIdentifier> = []
        var dead: Set<ObjectIdentifier> = []
        var startGates: [Gate] = []
        var restartGates: [(gate: Gate, lease: PeerPaneHostLease)] = []
        var violations: [String] = []
    }

    /// Relative weights of the events a trial picks from.
    private struct Mix {
        var acquire = 25, release = 13, disconnect = 7, reconnect = 8, force = 5
        var cancel = 4, restart = 7, die = 5, openStart = 13, openRestart = 13

        /// Many replacements that restart or die while restart waiters are
        /// still joining them — the interleavings behind I5 and I8, which a
        /// uniform mix reaches about once in thousands of trials.
        static let replacementChurn = Mix(
            acquire: 22, release: 8, disconnect: 2, reconnect: 16, force: 1,
            cancel: 2, restart: 12, die: 14, openStart: 11, openRestart: 12
        )
    }

    private static let trials: UInt64 = 1000
    private static let stepsPerTrial = 30
    /// Every wait in a trial is bounded, so a broken invariant fails the test
    /// rather than hanging it.
    private static let trialDeadlineSeconds: TimeInterval = 3
    /// Stop once this many trials have broken something: enough to show every
    /// invariant involved, without a broken registry stalling every remaining
    /// trial until its deadline.
    private static let failingTrialsToReport = 20

    func test_registryKeepsItsInvariantsUnderRandomInterleavings() async throws {
        await assertInvariantsHold(mix: Mix())
    }

    func test_registryKeepsItsInvariantsUnderReplacementChurn() async throws {
        await assertInvariantsHold(mix: .replacementChurn)
    }

    private func assertInvariantsHold(mix: Mix) async {
        // Every seed runs, and each invariant reports its first few
        // breaks, so one noisy invariant cannot hide another.
        var byInvariant: [String: [String]] = [:]
        var failingTrials = 0
        for seed in 1...Self.trials {
            let violations = await runTrial(seed: seed, mix: mix)
            if !violations.isEmpty { failingTrials += 1 }
            if failingTrials > Self.failingTrialsToReport { break }
            for violation in violations {
                var invariant = String(violation.prefix(while: { $0 != " " }))
                if violation.contains("Force Disconnect") { invariant += "-F" }
                byInvariant[invariant, default: []].append(violation)
            }
        }
        let report = byInvariant.keys.sorted().flatMap { invariant -> [String] in
            let all = byInvariant[invariant] ?? []
            return ["\(invariant): \(all.count) break(s)"] + all.prefix(3).map { "  " + $0 }
        }
        XCTAssertTrue(
            byInvariant.isEmpty,
            "registry invariants broken:\n" + report.joined(separator: "\n")
        )
    }

    private func runTrial(seed: UInt64, mix: Mix) async -> [String] {
        let registry = PeerPaneHostRegistry.shared
        var rng = SplitMix64(state: seed)
        let sockPath = "/tmp/psp-sim-\(getpid())-\(seed).sock"
        let spec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let key = spec.hostKey
        let trial = Trial()
        let hardStop = Date().addingTimeInterval(Self.trialDeadlineSeconds)

        let savedRetire = registry.hostTransportWillRetire
        let savedReplace = registry.hostTransportDidReplace
        defer {
            registry.hostTransportWillRetire = savedRetire
            registry.hostTransportDidReplace = savedReplace
            registry.livenessOverrideForTests = nil
            registry.restartWaitOverrideForTests = nil
            registry.startDelayForTests = nil
            registry.replacementJoinDeadlineForTests = nil
            registry.leaseMadeForTests = nil
            registry.deadLeaseObservedForTests = nil
        }

        registry.hostTransportWillRetire = { _ in }
        registry.hostTransportDidReplace = { _, lease in
            let id = ObjectIdentifier(lease)
            if trial.announced.contains(id) {
                trial.violations.append("I7 seed \(seed): one lease was announced as a replacement twice")
            }
            if registry.activeLease(forKey: key) !== lease {
                trial.violations.append("I7 seed \(seed): the announced replacement is not the pooled lease")
            }
            trial.announced.insert(id)
        }
        registry.leaseMadeForTests = { trial.made.append($0) }
        registry.deadLeaseObservedForTests = { trial.observedDead.insert(ObjectIdentifier($0)) }
        registry.replacementJoinDeadlineForTests = 0.15
        registry.livenessOverrideForTests = { lease in
            let id = ObjectIdentifier(lease)
            if trial.dead.contains(id) { return .dead }
            if trial.restarting.contains(id) { return .waitForRestart }
            return .usable
        }
        registry.startDelayForTests = { _ in
            // Half the starts land at once, so replacements get pooled and
            // can die while restart waiters are still on their way to them.
            guard Bool.random(using: &rng) else { return }
            let gate = Gate()
            trial.startGates.append(gate)
            while !gate.open, !Task.isCancelled, Date() < hardStop {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        registry.restartWaitOverrideForTests = { lease in
            let gate = Gate()
            trial.restartGates.append((gate, lease))
            while !gate.open, Date() < hardStop {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            if gate.cameBack { trial.restarting.remove(ObjectIdentifier(lease)) }
            return gate.cameBack
        }

        func spawnAcquire() {
            let call = Call(startStep: trial.step)
            trial.calls.append(call)
            Task { @MainActor in
                do {
                    let lease = try await registry.acquire(spec)
                    trial.held.append(lease)
                    call.outcome = .lease
                } catch PeerPaneHostAcquireError.hostDisconnected {
                    call.outcome = .disconnected
                } catch PeerPaneHostAcquireError.replacementUnavailable {
                    call.outcome = .unavailable
                } catch PeerPaneHostAcquireError.replacementDied {
                    call.outcome = .unavailable
                } catch {
                    call.outcome = .other
                }
                call.endStep = trial.step
                // I8 checked as each acquire finishes: a later acquire may
                // retire the dead lease and hide that this one left it pooled.
                if let pooled = registry.activeLease(forKey: key),
                   trial.observedDead.contains(ObjectIdentifier(pooled)) {
                    trial.violations.append(
                        "I8 seed \(seed): an acquire from step \(call.startStep) judged the pooled lease dead and left it pooled"
                    )
                }
            }
        }

        func releaseHeld(at index: Int) {
            registry.release(trial.held.remove(at: index))
        }

        for _ in 0..<Self.stepsPerTrial {
            trial.step += 1
            let weights = [
                mix.acquire, mix.release, mix.disconnect, mix.reconnect, mix.force,
                mix.cancel, mix.restart, mix.die, mix.openStart, mix.openRestart,
            ]
            var roll = Int.random(in: 0..<weights.reduce(0, +), using: &rng)
            var event = 0
            while roll >= weights[event] {
                roll -= weights[event]
                event += 1
            }
            switch event {
            case 0:
                spawnAcquire()
            case 1:
                if !trial.held.isEmpty {
                    releaseHeld(at: Int.random(in: 0..<trial.held.count, using: &rng))
                }
            case 2:
                registry.disconnectTransport(for: key)
                trial.disconnects.append((trial.step, "Disconnect Host"))
            case 3:
                registry.disconnectTransport(for: key, replacementFollows: true)
                let token = registry.pendingReplacementToken(for: key)
                if Bool.random(using: &rng) {
                    spawnAcquire()
                } else {
                    registry.abandonPendingReplacement(for: key, token: token)
                }
            case 4:
                // Force Disconnect as RemoteHostStore performs it on the
                // registry: end the transport, then every connection closes
                // and releases its reference.
                registry.endTransportForForceDisconnect(for: key)
                while !trial.held.isEmpty { releaseHeld(at: 0) }
                trial.disconnects.append((trial.step, "Force Disconnect"))
            case 5:
                registry.cancelPendingAcquire(for: key)
            case 6:
                if let pooled = registry.activeLease(forKey: key) {
                    trial.restarting.insert(ObjectIdentifier(pooled))
                }
            case 7:
                if let pooled = registry.activeLease(forKey: key) {
                    trial.dead.insert(ObjectIdentifier(pooled))
                }
            case 8:
                let closed = trial.startGates.filter { !$0.open }
                if !closed.isEmpty {
                    closed[Int.random(in: 0..<closed.count, using: &rng)].open = true
                }
            default:
                let closed = trial.restartGates.filter { !$0.gate.open }
                if !closed.isEmpty {
                    let pick = closed[Int.random(in: 0..<closed.count, using: &rng)]
                    pick.gate.cameBack = Bool.random(using: &rng)
                    pick.gate.open = true
                }
            }
            for _ in 0..<3 { await Task.yield() }
        }

        // Let everything settle: open every gate until no acquire is left.
        trial.step += 1
        while trial.calls.contains(where: { $0.outcome == nil }), Date() < hardStop {
            for gate in trial.startGates where !gate.open { gate.open = true }
            for entry in trial.restartGates where !entry.gate.open {
                entry.gate.cameBack = Bool.random(using: &rng)
                entry.gate.open = true
            }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        let unfinished = trial.calls.filter { $0.outcome == nil }.count
        if unfinished > 0 {
            trial.violations.append("I6 seed \(seed): \(unfinished) acquire(s) never finished")
        }

        // I3: no caller that was waiting before a disconnect ends up with a lease.
        for call in trial.calls {
            guard case .lease = call.outcome, let end = call.endStep else { continue }
            if let disconnect = trial.disconnects.first(where: { call.startStep < $0.step && $0.step <= end }) {
                trial.violations.append(
                    "I3 seed \(seed): an acquire from step \(call.startStep) got a lease at step \(end), after the \(disconnect.kind) at step \(disconnect.step)"
                )
            }
        }
        // I4: an acquire is reported disconnected only if a disconnect landed while it ran.
        for call in trial.calls {
            guard case .disconnected = call.outcome, let end = call.endStep else { continue }
            if !trial.disconnects.contains(where: { call.startStep < $0.step && $0.step <= end }) {
                trial.violations.append(
                    "I4 seed \(seed): an acquire from step \(call.startStep) failed as disconnected with no disconnect while it ran"
                )
            }
        }
        // I8: a lease judged dead is not left pooled.
        if let pooled = registry.activeLease(forKey: key),
           trial.observedDead.contains(ObjectIdentifier(pooled)) {
            trial.violations.append("I8 seed \(seed): a lease judged dead was left in the pool")
        }

        // I1 / I2: once every holder releases, nothing stays pooled and every
        // lease any start made has been torn down.
        while !trial.held.isEmpty { releaseHeld(at: 0) }
        if registry.activeLease(forKey: key) != nil {
            trial.violations.append("I2 seed \(seed): a lease stayed pooled after every holder released it")
        }
        let leaked = trial.made.filter { $0.canReconnectTransport }.count
        if leaked > 0 {
            trial.violations.append("I1 seed \(seed): \(leaked) lease(s) were never torn down")
        }
        // Leave nothing for the next trial: a key left mid-replacement would
        // otherwise carry its state into a later test using the same path.
        registry.disconnectTransport(for: key)
        return trial.violations
    }
}

/// A viewer color reset must enter the host's output only between whole
/// escape sequences and characters: a host sequence can be split across
/// relay frames, and a reset inside it would break both.
final class RelayColorResetPlacementTests: XCTestCase {
    private let reset = RelayColorResetPlacement.reset

    func testResetWaitsForTheHostsFirstBytes() {
        var placement = RelayColorResetPlacement()
        XCTAssertNil(placement.request(), "the host's pinned colors have not arrived yet")
        XCTAssertEqual(placement.afterWriting(Data("\u{1b}]11;rgb:0d0d/1111/1717\u{7}$ ".utf8)), reset)
    }

    func testResetGoesOutAtOnceBetweenSequences() {
        var placement = RelayColorResetPlacement()
        XCTAssertNil(placement.afterWriting(Data("prompt $ ".utf8)))
        XCTAssertEqual(placement.request(), reset)
    }

    func testResetWaitsOutASequenceSplitAcrossFrames() {
        let splits: [(String, [UInt8], [UInt8])] = [
            ("CSI", Array("\u{1b}[38;5".utf8), Array(";208m".utf8)),
            ("OSC with BEL", Array("\u{1b}]0;ti".utf8), Array("tle\u{7}".utf8)),
            ("OSC with ST", Array("\u{1b}]0;title\u{1b}".utf8), Array("\\".utf8)),
            ("DCS", Array("\u{1b}P1$r".utf8), Array("0m\u{1b}\\".utf8)),
            ("DCS with BEL in its payload", Array("\u{1b}Ptmux;\u{7}".utf8), Array("x\u{1b}\\".utf8)),
            ("APC with BEL", Array("\u{1b}_G\u{7}".utf8), Array("\u{1b}\\".utf8)),
            ("8-bit CSI after ESC", [0x1B, 0x9B, 0x33], Array("1m".utf8)),
            ("8-bit OSC after ESC", [0x1B, 0x9D, 0x30, 0x3B], [0x74, 0x07]),
            ("8-bit DCS inside CSI", Array("\u{1b}[1".utf8) + [0x90, 0x71], Array("\u{1b}\\".utf8)),
            ("bare ESC", [0x1B], Array("[H".utf8)),
            ("ESC intermediate", Array("\u{1b}(".utf8), Array("B".utf8)),
            ("UTF-8", [0xED, 0x95], [0x9C]),
        ]
        for (name, head, tail) in splits {
            var placement = RelayColorResetPlacement()
            XCTAssertNil(placement.afterWriting(Data("x".utf8)), name)
            XCTAssertNil(placement.afterWriting(Data(head)), name)
            XCTAssertNil(placement.request(), "\(name): must not land inside the sequence")
            XCTAssertEqual(placement.afterWriting(Data(tail)), reset, name)
        }
    }

    func testEmptyFirstFrameDoesNotLetTheResetPrecedeTheHostsBytes() {
        var placement = RelayColorResetPlacement()
        XCTAssertNil(placement.request())
        XCTAssertNil(placement.afterWriting(Data()), "nothing from the host yet")
        XCTAssertEqual(placement.afterWriting(Data("\u{1b}]11;rgb:0d0d/1111/1717\u{7}".utf8)), reset)
    }

    func testEightBitSTEndsAnAPCString() {
        var placement = RelayColorResetPlacement()
        XCTAssertNil(placement.afterWriting(Data("\u{1b}_Gpayload".utf8)))
        XCTAssertNil(placement.request())
        XCTAssertEqual(placement.afterWriting(Data([0x9C])), reset)
    }

    func testHighBytesInsideOSCArePayload() {
        var placement = RelayColorResetPlacement()
        XCTAssertNil(placement.afterWriting(Data("\u{1b}]0;".utf8) + Data([0x9C])))
        XCTAssertNil(placement.request(), "0x9C is OSC payload, not ST")
        XCTAssertEqual(placement.afterWriting(Data([0x07])), reset)
    }

    func testCancelEndsASequence() {
        var placement = RelayColorResetPlacement()
        XCTAssertNil(placement.afterWriting(Data("\u{1b}[12".utf8)))
        XCTAssertNil(placement.request())
        XCTAssertEqual(placement.afterWriting(Data([0x18])), reset)
    }

    func testFastPathMatchesTheByteAtATimeWalkAcrossFrameSplits() {
        var rng = SplitMix64(seed: 0x7E57_C010_0B5E_ED01)
        let pieces: [[UInt8]] = [
            Array("plain ascii text ".utf8), [0x0A, 0x0D, 0x09, 0x18, 0x1A, 0x07],
            Array("\u{1b}[38;5;208m".utf8), Array("\u{1b}]0;title\u{7}".utf8),
            Array("\u{1b}]8;;x\u{1b}\\".utf8), Array("\u{1b}P1$r0m\u{1b}\\".utf8),
            Array("\u{1b}_Gpayload".utf8) + [0x9C], Array("한글 é".utf8),
            [0x1B, 0x9B, 0x33, 0x6D], [0x9D, 0x30, 0x3B, 0x07], [0xED, 0x95], [0x9C, 0x80, 0xFF],
            [0x1B], [0x1B, 0x28, 0x42],
        ]
        for _ in 0..<200 {
            var stream: [UInt8] = []
            for _ in 0..<40 { stream += pieces[Int(rng.next() % UInt64(pieces.count))] }

            var byByte = RelayColorResetPlacement()
            var expected: [Bool] = []
            for byte in stream {
                byByte.referenceAdvance(over: Data([byte]))
                var probe = byByte
                expected.append(probe.request() != nil)
            }

            var chunked = RelayColorResetPlacement()
            var offset = 0
            while offset < stream.count {
                let end = min(stream.count, offset + 1 + Int(rng.next() % 64))
                _ = chunked.afterWriting(Data(stream[offset..<end]))
                var probe = chunked
                XCTAssertEqual(probe.request() != nil, expected[end - 1], "after \(end) of \(stream)")
                offset = end
            }
        }
    }

    private struct SplitMix64 {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    func testOneRequestWritesOneReset() {
        var placement = RelayColorResetPlacement()
        XCTAssertNil(placement.afterWriting(Data("ok".utf8)))
        XCTAssertEqual(placement.request(), reset)
        XCTAssertNil(placement.afterWriting(Data("more".utf8)))
    }

    /// The writer queue orders the reset with the frames around it.
    func testWriterPutsTheResetAfterTheFrameThatCompletesASequence() async throws {
        let written = FrameLog()
        let writer = RelayFrameWriter(
            writeFrame: { type, payload in written.append(type, payload) },
            onFailure: { _ in }
        )
        let head = Data("\u{1b}[38;5".utf8)
        let tail = Data(";208mtext".utf8)

        try await writer.enqueue(type: 0x01, payload: head)
        writer.requestColorReset()
        try await writer.enqueue(type: 0x01, payload: tail)
        try await written.waitForCount(3)

        XCTAssertEqual(written.payloads, [head, tail, reset])
    }

    private final class FrameLog: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [(UInt8, Data)] = []

        func append(_ type: UInt8, _ payload: Data) {
            lock.lock()
            frames.append((type, payload))
            lock.unlock()
        }

        var payloads: [Data] {
            lock.lock()
            defer { lock.unlock() }
            return frames.map(\.1)
        }

        func waitForCount(_ count: Int, timeout: TimeInterval = 5) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while payloads.count < count {
                guard Date() < deadline else {
                    XCTFail("wrote \(payloads.count) frames, expected \(count)")
                    return
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
    }
}

final class RelaySocketFdReuseTests: XCTestCase {
    private func makeSocketPair(file: StaticString = #filePath, line: UInt = #line) -> (Int32, Int32) {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0, file: file, line: line)
        var on: Int32 = 1
        for fd in fds {
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        return (fds[0], fds[1])
    }

    private func pendingBytes(_ fd: Int32) -> Int {
        var buffer = [UInt8](repeating: 0, count: 64)
        let n = recv(fd, &buffer, buffer.count, MSG_PEEK | MSG_DONTWAIT)
        return max(n, 0)
    }

    /// Closes a RelaySocket and hands its fd number to a fresh socket, the
    /// way the kernel hands it to the next session's accepted relay socket.
    /// The test host's own threads also open fds, so a staging attempt that
    /// loses the number to one of them is retried rather than skipped.
    private func closedRelayWithRecycledFd() -> (relay: RelaySocket, recycled: Int32, newPeer: Int32)? {
        for _ in 0..<50 {
            let (oldFd, oldPeer) = makeSocketPair()
            let (newEnd, newPeer) = makeSocketPair()
            let relay = RelaySocket(fd: oldFd)
            relay.close()
            let recycled = fcntl(newEnd, F_DUPFD, oldFd)
            Darwin.close(newEnd)
            Darwin.close(oldPeer)
            if recycled == oldFd { return (relay, recycled, newPeer) }
            if recycled >= 0 { Darwin.close(recycled) }
            Darwin.close(newPeer)
        }
        return nil
    }

    func testClosedRelaySocketNeverTouchesItsRecycledFdNumber() throws {
        guard let (relay, recycled, newPeer) = closedRelayWithRecycledFd() else {
            return XCTFail("could not stage fd-number reuse in 50 attempts")
        }
        defer {
            Darwin.close(recycled)
            Darwin.close(newPeer)
        }

        let queuedFrame: [UInt8] = [0x01, 3, 0, 0, 0] + Array("abc".utf8)
        XCTAssertEqual(write(newPeer, queuedFrame, queuedFrame.count), queuedFrame.count)

        XCTAssertThrowsError(try relay.writeFrame(type: 0xFF, payload: Data("host-error".utf8)))
        XCTAssertEqual(pendingBytes(newPeer), 0, "a closed RelaySocket wrote into the fd that now belongs to someone else")

        XCTAssertThrowsError(try relay.readFrame())
        XCTAssertEqual(pendingBytes(recycled), queuedFrame.count, "a closed RelaySocket read from the fd that now belongs to someone else")
    }

    func testCloseWakesABlockedReaderWithoutHanging() throws {
        let (fd, peer) = makeSocketPair()
        defer { Darwin.close(peer) }
        let relay = RelaySocket(fd: fd)
        let readerFinished = expectation(description: "blocked readFrame returns after close")
        let readerThrew = OSAllocatedUnfairLock(initialState: false)
        Thread.detachNewThread {
            do {
                _ = try relay.readFrame()
            } catch {
                readerThrew.withLock { $0 = true }
            }
            readerFinished.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.2)
        let closed = expectation(description: "close returns")
        DispatchQueue.global().async {
            relay.close()
            closed.fulfill()
        }
        wait(for: [readerFinished, closed], timeout: 5)
        XCTAssertTrue(readerThrew.withLock { $0 })
    }
}

final class RemotePaneEndOnHostTests: XCTestCase {
    func testOnlyBroughtInTemporaryRemotePanesOfferEnding() {
        XCTAssertTrue(RemotePaneEndOnHost.isEligible(hasRemoteSession: true, inMirror: false, lifetime: .temporary))
        // Closing a mirror pane already ends it on the host.
        XCTAssertFalse(RemotePaneEndOnHost.isEligible(hasRemoteSession: true, inMirror: true, lifetime: .temporary))
        // A team, Project, or local daemon pane owns its own life.
        XCTAssertFalse(RemotePaneEndOnHost.isEligible(hasRemoteSession: true, inMirror: false, lifetime: .keepAlive))
        // A local pane has nothing on a host to end.
        XCTAssertFalse(RemotePaneEndOnHost.isEligible(hasRemoteSession: false, inMirror: false, lifetime: .temporary))
    }

    func testHostResultsMapToWhetherThePaneCloses() {
        XCTAssertEqual(RemotePaneEndOnHost.outcome(for: .terminated), .ended)
        XCTAssertEqual(RemotePaneEndOnHost.outcome(for: .notFound), .alreadyGone)
        XCTAssertTrue(RemotePaneEndOnHost.Outcome.ended.closesPane)
        XCTAssertTrue(RemotePaneEndOnHost.Outcome.alreadyGone.closesPane)

        for result: Termmesh_Peer_V1_TerminateSurfaceResult in [.failed, .unspecified] {
            let outcome = RemotePaneEndOnHost.outcome(for: result)
            guard case .failed = outcome else { return XCTFail("\(result) -> \(outcome)") }
            // A shell the host may still be running stays on screen.
            XCTAssertFalse(outcome.closesPane)
        }
        XCTAssertFalse(RemotePaneEndOnHost.Outcome.unsupported.closesPane)
    }
}

/// A remote worker's `tm-agent reply` reaches the owning Mac as `team.report`
/// over the grant minted for that worker. These pin who may author it.
final class RemoteAgentReportBindingTests: XCTestCase {
    private let author = TeamOrchestrator.RemoteAgentReportAuthor(
        teamName: "lane", agentName: "executor", agentInstanceID: "exec-1"
    )

    private func bind(
        _ params: [String: Any],
        requested: [String]? = nil,
        author: TeamOrchestrator.RemoteAgentReportAuthor?
    ) -> Result<[String: Any], PeerTeamCallFailure> {
        // scopedLeaderParameters has already overwritten the team scope.
        var scoped = params
        scoped["team_name"] = "lane"
        scoped["team"] = "lane"
        return GhosttyPaneSurfaceProvider.bindRemoteAgentReport(
            scoped,
            requestedTeamNames: requested
                ?? ["team_name", "team"].compactMap { params[$0] as? String },
            author: author
        )
    }

    private func failureCode(_ result: Result<[String: Any], PeerTeamCallFailure>) -> String? {
        if case .failure(let failure) = result { return failure.code }
        return nil
    }

    func testOwnReportIsAcceptedAndAuthoredByTheRouteAgent() throws {
        let result = bind([
            "team_name": "lane", "agent_name": "executor", "agent_instance_id": "exec-1",
            "content": "done", "task_id": "t1", "result_path": "/Users/worker/result.md",
        ], author: author)
        guard case .success(let bound) = result else {
            return XCTFail("own report refused: \(result)")
        }
        XCTAssertEqual(bound["agent_name"] as? String, "executor")
        XCTAssertEqual(bound["agent_instance_id"] as? String, "exec-1")
        XCTAssertEqual(bound["task_id"] as? String, "t1")
        XCTAssertNil(bound["result_path"], "a worker-side path must not reach this Mac")
    }

    func testMissingIdentityIsFilledFromTheRoute() {
        guard case .success(let bound) = bind(
            ["team_name": "lane", "content": "done", "agent_instance_id": NSNull(), "agent_name": ""],
            author: author
        ) else { return XCTFail("report without identity refused") }
        XCTAssertEqual(bound["agent_name"] as? String, "executor")
        XCTAssertEqual(bound["agent_instance_id"] as? String, "exec-1")
    }

    func testAnotherTeamIsRefusedNotRedirected() {
        XCTAssertEqual(failureCode(bind(
            ["team_name": "other", "agent_name": "executor", "content": "x"], author: author
        )), "forged_team")
        XCTAssertEqual(failureCode(bind(
            ["team_name": "lane", "team": "other", "agent_name": "executor", "content": "x"],
            author: author
        )), "forged_team")
    }

    func testAnotherAgentNameOrInstanceIsRefused() {
        XCTAssertEqual(failureCode(bind(
            ["team_name": "lane", "agent_name": "reviewer", "content": "x"], author: author
        )), "forged_agent")
        XCTAssertEqual(failureCode(bind(
            ["team_name": "lane", "agent_name": "executor", "agent_instance_id": "exec-2",
             "content": "x"], author: author
        )), "forged_agent")
    }

    func testAGrantThatBelongsToNoRemoteAgentCannotReport() {
        XCTAssertEqual(failureCode(bind(
            ["team_name": "lane", "agent_name": "executor", "content": "x"], author: nil
        )), "report_requires_agent_route")
    }

    private func bindPost(
        _ params: [String: Any],
        author: TeamOrchestrator.RemoteAgentReportAuthor?
    ) -> Result<[String: Any], PeerTeamCallFailure> {
        var scoped = params
        scoped["team_name"] = "lane"
        return GhosttyPaneSurfaceProvider.bindRemoteAgentRequest(
            method: "team.message.post",
            scoped,
            requestedTeamNames: ["team_name", "team"].compactMap { params[$0] as? String },
            author: author
        )
    }

    func testAMessagePostWithTheDefaultOrNoSenderIsAuthoredByTheRouteAgent() {
        for from in ["anonymous", "", nil] as [String?] {
            var params: [String: Any] = [
                "team_name": "lane", "content": "STATUS: DONE", "to": "leader",
                "type": "report", "result_path": "/Users/worker/reply.md",
            ]
            if let from { params["from"] = from }
            guard case .success(let bound) = bindPost(params, author: author) else {
                return XCTFail("message.post with from=\(from ?? "nil") refused")
            }
            XCTAssertEqual(bound["from"] as? String, "executor", "from=\(from ?? "nil")")
            XCTAssertEqual(bound["content"] as? String, "STATUS: DONE")
            XCTAssertNil(bound["result_path"], "a worker-side path must not reach this Mac")
        }
        guard case .success(let own) = bindPost(
            ["team_name": "lane", "from": "executor", "content": "x"], author: author
        ) else { return XCTFail("own message.post refused") }
        XCTAssertEqual(own["from"] as? String, "executor")
    }

    func testAMessagePostFromAnotherSenderOrTeamIsRefused() {
        XCTAssertEqual(failureCode(bindPost(
            ["team_name": "lane", "from": "reviewer", "content": "x"], author: author
        )), "forged_agent")
        XCTAssertEqual(failureCode(bindPost(
            ["team_name": "other", "from": "executor", "content": "x"], author: author
        )), "forged_team")
        XCTAssertEqual(failureCode(bindPost(
            ["team_name": "lane", "team": "other", "from": "executor", "content": "x"],
            author: author
        )), "forged_team")
    }

    func testALeaderGrantsMessagePostIsPassedOnAsItIs() {
        guard case .success(let bound) = bindPost(
            ["team_name": "lane", "from": "leader", "content": "x", "to": "executor"],
            author: nil
        ) else { return XCTFail("leader message.post refused") }
        XCTAssertEqual(bound["from"] as? String, "leader")
        XCTAssertEqual(bound["to"] as? String, "executor")
    }

    func testOnlyReportAndMessagePostAreBound() {
        XCTAssertEqual(
            GhosttyPaneSurfaceProvider.remoteAgentBoundMethods,
            ["team.report", "team.message.post"]
        )
        guard case .success(let status) = GhosttyPaneSurfaceProvider.bindRemoteAgentRequest(
            method: "team.status", ["team_name": "lane", "from": "reviewer"],
            requestedTeamNames: ["lane"], author: author
        ) else { return XCTFail("team.status refused") }
        XCTAssertEqual(status["from"] as? String, "reviewer")
        XCTAssertEqual(failureCode(GhosttyPaneSurfaceProvider.bindRemoteAgentRequest(
            method: "team.report", ["team_name": "lane", "content": "x"],
            requestedTeamNames: ["lane"], author: nil
        )), "report_requires_agent_route")
    }

    func testRequestedTeamNamesReadTheRequestsOwnJSON() {
        XCTAssertEqual(
            GhosttyPaneSurfaceProvider.requestedTeamNames(#"{"team_name":"a","team":"b"}"#),
            ["a", "b"]
        )
        XCTAssertEqual(GhosttyPaneSurfaceProvider.requestedTeamNames("not json"), [])
    }

    @MainActor
    func testAuthorIsTheAgentTheGrantWasMintedFor() {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "report-route-\(UUID().uuidString)"
        let grantID = Data(repeating: 7, count: PeerTeamLeader.grantIDBytes)
        let otherGrant = Data(repeating: 9, count: PeerTeamLeader.grantIDBytes)
        orchestrator.installTeamForTests(name: teamName, agents: [
            TeamOrchestrator.AgentMember(
                id: "executor@\(teamName)", agentInstanceId: "exec-1",
                name: "executor", teamName: teamName, cli: "claude",
                launchCommand: "claude", model: "sonnet", agentType: "executor",
                color: "green", instructions: "", workspaceId: UUID(),
                panelId: UUID(), createdAt: Date()
            ),
        ])
        orchestrator.remoteAgentRouteLeases["exec-1"] = TeamOrchestrator.RemoteAgentRouteLease(
            teamName: teamName, grantID: grantID
        )
        defer {
            orchestrator.remoteAgentRouteLeases.removeValue(forKey: "exec-1")
            orchestrator.forgetTeamForTests(teamName)
        }

        XCTAssertEqual(
            orchestrator.remoteAgentReportAuthor(grantID: grantID),
            TeamOrchestrator.RemoteAgentReportAuthor(
                teamName: teamName, agentName: "executor", agentInstanceID: "exec-1"
            )
        )
        XCTAssertNil(orchestrator.remoteAgentReportAuthor(grantID: otherGrant))
    }

    /// A lease can outlive what it pointed at: the keepalive revokes it
    /// asynchronously after the member or team goes. Until then the grant
    /// still validates, so the author lookup itself must refuse it.
    @MainActor
    func testALeaseWhoseAgentOrTeamIsGoneAuthorsNothing() {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "report-route-gone-\(UUID().uuidString)"
        let grantID = Data(repeating: 5, count: PeerTeamLeader.grantIDBytes)
        func member(_ name: String, id: String) -> TeamOrchestrator.AgentMember {
            TeamOrchestrator.AgentMember(
                id: "\(name)@\(teamName)", agentInstanceId: id,
                name: name, teamName: teamName, cli: "claude",
                launchCommand: "claude", model: "sonnet", agentType: name,
                color: "blue", instructions: "", workspaceId: UUID(),
                panelId: UUID(), createdAt: Date()
            )
        }
        let survivor = member("reviewer", id: "other-1")
        let departing = member("executor", id: "removed-1")
        orchestrator.installTeamForTests(name: teamName, agents: [survivor, departing])
        orchestrator.remoteAgentRouteLeases["removed-1"] = TeamOrchestrator.RemoteAgentRouteLease(
            teamName: teamName, grantID: grantID
        )
        defer {
            orchestrator.remoteAgentRouteLeases.removeValue(forKey: "removed-1")
            orchestrator.forgetTeamForTests(teamName)
        }

        XCTAssertEqual(orchestrator.remoteAgentReportAuthor(grantID: grantID)?.agentName, "executor")
        orchestrator.installTeamForTests(name: teamName, agents: [survivor])
        XCTAssertEqual(orchestrator.remoteAgentRouteLeases["removed-1"]?.grantID, grantID)
        // The agent left the roster; another member of the same team must
        // not inherit its grant.
        XCTAssertNil(orchestrator.remoteAgentReportAuthor(grantID: grantID))

        // The team itself is gone.
        orchestrator.forgetTeamForTests(teamName)
        XCTAssertEqual(orchestrator.remoteAgentRouteLeases["removed-1"]?.grantID, grantID)
        XCTAssertNil(orchestrator.remoteAgentReportAuthor(grantID: grantID))
        XCTAssertEqual(
            GhosttyPaneSurfaceProvider.bindRemoteAgentReport(
                ["team_name": teamName, "content": "x"],
                requestedTeamNames: [teamName],
                author: orchestrator.remoteAgentReportAuthor(grantID: grantID)
            ).failureCode,
            "report_requires_agent_route"
        )
    }
}

private extension Result where Failure == PeerTeamCallFailure {
    var failureCode: String? {
        if case .failure(let failure) = self { return failure.code }
        return nil
    }
}

private actor SeenKeys {
    private(set) var keys: [Data] = []
    func add(_ key: Data) { keys.append(key) }
}

/// A peer host that sends `publicKey` in its mesh host-proof challenge and
/// accepts any proof, so a handshake succeeds with or without a local daemon.
private actor MeshKeyHostProvider: PeerSurfaceProvider {
    let publicKey: Data
    init(publicKey: Data) { self.publicKey = publicKey }

    func meshHostPublicKey() async -> Data? { publicKey }

    func verifyMeshHostProof(
        _ proof: PeerMeshHostProof, recipient: Data, nonce: Data
    ) async -> PeerMeshHostPrincipal? {
        PeerMeshHostPrincipal(fingerprint: String(repeating: "1", count: 64))
    }

    func listSurfaces() async -> [Termmesh_Peer_V1_SurfaceInfo] { [] }

    func attach(
        surfaceID: Data,
        clientCols: UInt32,
        clientRows: UInt32,
        resumeFromSeq: UInt64
    ) async -> PeerSurfaceAttachment? { nil }
}

private actor SettleCalls {
    private(set) var items: [String] = []
    func add(_ item: String) { items.append(item) }
}

private actor SettleAnswers {
    private var answers: [String?]
    private(set) var used = 0
    init(_ answers: [String?]) { self.answers = answers }
    func next() -> String? {
        used += 1
        return answers.isEmpty ? nil : answers.removeFirst()
    }
}

/// The daemon's side of `team.mesh.app_route.set`: it holds one route until
/// it restarts.
final class FakeRouteDaemon: @unchecked Sendable {
    private let lock = NSLock()
    private var held: String?
    private var count = 0

    var route: String? { lock.withLock { held } }
    var calls: Int { lock.withLock { count } }

    func restart() { lock.withLock { held = nil } }

    func answer(method: String, params: [String: Any]) -> String? {
        lock.withLock {
            count += 1
            guard method == "team.mesh.app_route.set", let socket = params["socket_path"] as? String else {
                return nil
            }
            held = socket
            return #"{"registered":true}"#
        }
    }
}

final class MeshHostMachineKeyCacheTests: XCTestCase {
    private actor Daemon {
        private var answers: [Data?]
        private(set) var calls = 0

        init(answers: [Data?]) {
            self.answers = answers
        }

        func next() async -> Data? {
            calls += 1
            try? await Task.sleep(nanoseconds: 20_000_000)
            return answers.isEmpty ? nil : answers.removeFirst()
        }
    }

    private let key = Data(repeating: 9, count: 32)

    func testKeepsTheFirstKeyAndStopsAskingTheDaemon() async {
        let daemon = Daemon(answers: [key, Data(repeating: 1, count: 32)])
        let cache = MeshHostMachineKeyCache(fetch: { await daemon.next() })

        let first = await cache.value()
        let second = await cache.value()
        let calls = await daemon.calls

        XCTAssertEqual(first, key)
        XCTAssertEqual(second, key)
        XCTAssertEqual(calls, 1)
    }

    func testAsksAgainAfterADaemonThatHadNoAnswer() async {
        let daemon = Daemon(answers: [nil, key])
        let cache = MeshHostMachineKeyCache(fetch: { await daemon.next() })

        let first = await cache.value()
        let second = await cache.value()
        let calls = await daemon.calls

        XCTAssertNil(first)
        XCTAssertEqual(second, key)
        XCTAssertEqual(calls, 2)
    }

    func testAKeyOfTheWrongSizeIsNeitherReturnedNorKept() async {
        let daemon = Daemon(answers: [Data(repeating: 9, count: 31), key])
        let cache = MeshHostMachineKeyCache(fetch: { await daemon.next() })

        let first = await cache.value()
        let second = await cache.value()

        XCTAssertNil(first)
        XCTAssertEqual(second, key)
    }

    func testConcurrentFirstCallersShareOneDaemonCall() async {
        let daemon = Daemon(answers: [key, key, key])
        let cache = MeshHostMachineKeyCache(fetch: { await daemon.next() })

        async let a = cache.value()
        async let b = cache.value()
        async let c = cache.value()
        let results = await [a, b, c]
        let calls = await daemon.calls

        XCTAssertEqual(results, [key, key, key])
        XCTAssertEqual(calls, 1)
    }

    func testConcurrentCallersNeverGetAKeyOfTheWrongSize() async {
        let daemon = Daemon(answers: [Data(repeating: 9, count: 31)])
        let cache = MeshHostMachineKeyCache(fetch: { await daemon.next() })

        async let a = cache.value()
        async let b = cache.value()
        let results = await [a, b]

        XCTAssertEqual(results, [nil, nil])
    }

    func testAHandshakeNeverWaitsForTheDaemonButLaterOnesGetTheKey() async {
        let daemon = Daemon(answers: [key])
        let cache = MeshHostMachineKeyCache(fetch: { await daemon.next() })

        let first = await cache.cachedValue()
        let later = await cache.value()
        let afterwards = await cache.cachedValue()
        let calls = await daemon.calls

        XCTAssertNil(first)
        XCTAssertEqual(later, key)
        XCTAssertEqual(afterwards, key)
        XCTAssertEqual(calls, 1)
    }
}

final class PaneOriginExportTests: XCTestCase {
    private let key = Data(repeating: 5, count: 32)
    private let ownerSurface = Data([0xC1, 0xC2])

    private func facts(
        key: Data? = nil,
        surface: Data? = nil,
        spec: PeerPaneHostSpec = .ssh(
            target: "jinwoo@mac-sub", remoteSockPath: "/Users/jinwoo/.term-mesh/peer.sock",
            port: nil, identityFile: nil
        )
    ) -> PaneOriginFacts {
        PaneOriginFacts(machineKey: key ?? self.key, ownerSurfaceID: surface ?? ownerSurface, spec: spec)
    }

    func testAnSSHOwnerIsNamedByItsOwnSocketAndHostName() {
        let origin = PaneOriginFacts.wire(facts(), exportEnabled: true)

        XCTAssertEqual(origin.unavailable, .none)
        XCTAssertEqual(origin.machineKey, key)
        XCTAssertEqual(origin.surfaceID, ownerSurface)
        XCTAssertEqual(origin.ownerSocket, "/Users/jinwoo/.term-mesh/peer.sock")
        XCTAssertEqual(origin.displayNameHint, "mac-sub")
    }

    func testADirectSocketSendsNoNameSoTheViewerSaysAnotherMachine() {
        let facts = PaneOriginFacts(
            machineKey: Data(repeating: 7, count: 32),
            ownerSurfaceID: Data(repeating: 1, count: 16),
            spec: .direct(sockPath: "/tmp/fixture/gui-peer.sock")
        )
        let origin = PaneOriginFacts.wire(facts, exportEnabled: true)

        XCTAssertEqual(origin.unavailable, .ownerIdentityUnknown)
        XCTAssertTrue(origin.displayNameHint.isEmpty)
        XCTAssertEqual(PaneOriginNotice.owner(origin.displayNameHint), LanguageSettings.localized("another machine"))
    }

    func testTurningExportOffDisclosesNothingButStillMarksTheLeaf() {
        let origin = PaneOriginFacts.wire(facts(), exportEnabled: false)

        XCTAssertEqual(origin.unavailable, .exportDisabled)
        XCTAssertTrue(origin.machineKey.isEmpty)
        XCTAssertTrue(origin.surfaceID.isEmpty)
        XCTAssertTrue(origin.ownerSocket.isEmpty)
        XCTAssertTrue(origin.displayNameHint.isEmpty)
    }

    func testAnOwnerThatSentNoMachineKeyIsUnknownButKeepsItsName() {
        let origin = PaneOriginFacts.wire(facts(key: Data()), exportEnabled: true)

        XCTAssertEqual(origin.unavailable, .ownerIdentityUnknown)
        XCTAssertTrue(origin.machineKey.isEmpty)
        XCTAssertEqual(origin.displayNameHint, "mac-sub")
    }

    func testAMalformedMachineKeyIsNeverForwarded() {
        let origin = PaneOriginFacts.wire(facts(key: Data(repeating: 5, count: 31)), exportEnabled: true)

        XCTAssertEqual(origin.unavailable, .ownerIdentityUnknown)
        XCTAssertTrue(origin.machineKey.isEmpty)
    }

    func testADirectSocketNamesNothingOnTheOwner() {
        let origin = PaneOriginFacts.wire(
            facts(spec: .direct(sockPath: "/tmp/forwarded.sock")), exportEnabled: true
        )

        XCTAssertEqual(origin.unavailable, .ownerIdentityUnknown)
        XCTAssertTrue(origin.ownerSocket.isEmpty)
    }

    func testARelativeOwnerSocketIsNotForwarded() {
        let origin = PaneOriginFacts.wire(
            facts(spec: .ssh(target: "mac-sub", remoteSockPath: "~/.term-mesh/peer.sock", port: nil, identityFile: nil)),
            exportEnabled: true
        )

        XCTAssertEqual(origin.unavailable, .ownerIdentityUnknown)
    }

    func testAPaneThisMacNeverSawLiveIsUnknown() {
        let origin = PaneOriginFacts.wire(nil, exportEnabled: true)

        XCTAssertEqual(origin.unavailable, .ownerIdentityUnknown)
        XCTAssertTrue(origin.displayNameHint.isEmpty)
    }

    func testExportDefaultsOnAndFollowsTheSetting() throws {
        let suite = "pane-origin-export-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(PeerFederationSettings.exportsPaneOrigins(defaults: defaults))
        defaults.set(false, forKey: PeerFederationSettings.exportPaneOriginsKey)
        XCTAssertFalse(PeerFederationSettings.exportsPaneOrigins(defaults: defaults))
    }
}

final class RelayLeafPredicateTests: XCTestCase {
    /// The invariant the whole origin design rests on: a relay pane is never
    /// attachable here, so a viewer cannot be served relayed bytes.
    func testARelayPaneNeverServesBytes() {
        XCTAssertFalse(GhosttyPaneSurfaceProvider.servesBytes(isRemoteOrigin: true))
        XCTAssertTrue(GhosttyPaneSurfaceProvider.servesBytes(isRemoteOrigin: false))
    }

    private func lists(
        isRemoteOrigin: Bool = true,
        hasSessionOwnerSurface: Bool = false,
        inPeerMirror: Bool = false,
        ownerIsThisMac: Bool = false,
        everAttached: Bool = true
    ) -> Bool {
        GhosttyPaneSurfaceProvider.listsAsRelayLeaf(
            isRemoteOrigin: isRemoteOrigin,
            hasSessionOwnerSurface: hasSessionOwnerSurface,
            inPeerMirror: inPeerMirror,
            ownerIsThisMac: ownerIsThisMac,
            everAttached: everAttached
        )
    }

    func testOnlyAnotherMachinesPaneInAWorkspaceBuiltHereIsListedAsARelayLeaf() {
        XCTAssertTrue(lists())
        XCTAssertFalse(lists(isRemoteOrigin: false))
        XCTAssertFalse(
            lists(inPeerMirror: true),
            "a mirror of another Mac's workspace must not be republished as this Mac's"
        )
        XCTAssertFalse(
            lists(hasSessionOwnerSurface: true),
            "a pane this Mac's own daemon owns is listed through session_owner_surface_id"
        )
        XCTAssertFalse(
            lists(ownerIsThisMac: true),
            "a pane this Mac owns but could not advertise stays out, as before"
        )
        XCTAssertFalse(
            lists(everAttached: false),
            "a pane that never attached tells the viewer nothing about its owner"
        )
    }

    private func sessionOwnerSurface(
        advertised: Bool = true,
        daemonOwned: Bool = true,
        localSessionHost: Bool = true,
        daemonNoLongerOffersSurface: Bool = false,
        surfaceID: Data = Data([0x2A, 0x2B])
    ) -> Data? {
        GhosttyPaneSurfaceProvider.sessionOwnerSurfaceID(
            advertised: advertised,
            daemonOwned: daemonOwned,
            localSessionHost: localSessionHost,
            daemonNoLongerOffersSurface: daemonNoLongerOffersSurface,
            surfaceID: surfaceID
        )
    }

    @MainActor
    func testUnmountedDaemonPaneCanBeListedWithoutOpeningTheWorkspace() {
        let id = UUID()
        let panel = TerminalPanel(workspaceId: id, surface: TerminalSurface(
            tabId: id, context: GHOSTTY_SURFACE_CONTEXT_SPLIT, configTemplate: nil
        ))
        XCTAssertNil(panel.surface.surface)
        func grid(owner: Data?, relay: Bool = false) -> (cols: UInt32, rows: UInt32)? {
            GhosttyPaneSurfaceProvider.layoutGridSize(of: panel, isRelayLeaf: relay, sessionOwnerSurfaceID: owner)
        }
        XCTAssertNil(grid(owner: nil))
        XCTAssertEqual(grid(owner: sessionOwnerSurface())?.cols, 0)
        panel.lastLayoutGridSize = (120, 42)
        XCTAssertEqual(grid(owner: sessionOwnerSurface())?.rows, 42)
        XCTAssertEqual(grid(owner: nil, relay: true)?.cols, 120)
        XCTAssertNil(grid(owner: sessionOwnerSurface(daemonNoLongerOffersSurface: true)))
        XCTAssertNil(panel.surface.surface)
    }

    func testALiveDaemonPaneIsListedUnderItsDaemonSurface() {
        XCTAssertEqual(sessionOwnerSurface(), Data([0x2A, 0x2B]))
        XCTAssertNil(sessionOwnerSurface(advertised: false))
        XCTAssertNil(sessionOwnerSurface(daemonOwned: false))
        XCTAssertNil(sessionOwnerSurface(localSessionHost: false))
        XCTAssertNil(sessionOwnerSurface(surfaceID: Data()))
    }

    func testADaemonSurfaceGoneWithARestartedDaemonIsNotListed() {
        XCTAssertNil(
            sessionOwnerSurface(daemonNoLongerOffersSurface: true),
            "a viewer that tries to attach it fails and holds its mirror in a shape the host never had"
        )
    }

    func testAPaneWaitingForItsDaemonShellIsNotListedAsAnAppSurface() {
        XCTAssertTrue(GhosttyPaneSurfaceProvider.listsAsAppSurface(isRemoteOrigin: false, awaitsDaemonShell: false))
        XCTAssertFalse(
            GhosttyPaneSurfaceProvider.listsAsAppSurface(isRemoteOrigin: false, awaitsDaemonShell: true),
            "a viewer asks the app for it, is refused once the shell is here, and leaves the pane out"
        )
        XCTAssertFalse(GhosttyPaneSurfaceProvider.listsAsAppSurface(isRemoteOrigin: true, awaitsDaemonShell: false))
    }

    private func representative(selected: Int?, servable: Set<Int>, count: Int = 3) -> Int? {
        GhosttyPaneSurfaceProvider.representativeTabIndex(
            selectedIndex: selected, tabCount: count, isServable: { servable.contains($0) }
        )
    }

    func testAPaneIsServedUnderItsSelectedTabWhenThatTabCanBeServed() {
        XCTAssertEqual(representative(selected: 2, servable: [0, 1, 2]), 2)
        XCTAssertEqual(representative(selected: nil, servable: [0, 1, 2]), 0)
    }

    func testAPaneWhoseSelectedTabEndedIsServedUnderALiveTab() {
        XCTAssertEqual(
            representative(selected: 0, servable: [2]), 2,
            "dropping the pane with its dead selected tab took its live tabs out of the viewer's tree"
        )
        XCTAssertEqual(representative(selected: 5, servable: [1, 2]), 1)
    }

    func testAPaneWithNoServableTabIsNotServed() {
        XCTAssertNil(representative(selected: 1, servable: []))
        XCTAssertNil(representative(selected: nil, servable: [], count: 0))
    }

    func testOwnerIsThisMacIsCarriedFromTheSession() {
        let facts = PaneOriginFacts(
            machineKey: Data(repeating: 1, count: 32),
            ownerSurfaceID: Data([1]),
            spec: .direct(sockPath: "/tmp/own.sock"),
            ownerIsThisMac: true
        )
        XCTAssertTrue(facts.ownerIsThisMac)
    }
}

final class PaneOriginResolverTests: XCTestCase {
    private let subKey = Data(repeating: 0x5B, count: 32)
    private let otherKey = Data(repeating: 0x0F, count: 32)
    private let thisKey = Data(repeating: 0xAA, count: 32)
    private let surface = Data(repeating: 0x17, count: 16)
    private let appSocket = "/tmp/term-mesh-peer.sock"
    private let daemonSocket = "/Users/u/.term-mesh/daemon-peer.sock"

    private func origin(
        key: Data? = nil, socket: String? = nil, hint: String = "mac-sub",
        unavailable: Termmesh_Peer_V1_PaneOrigin.Unavailable = .none
    ) -> Termmesh_Peer_V1_PaneOrigin {
        var origin = Termmesh_Peer_V1_PaneOrigin()
        origin.machineKey = key ?? subKey
        origin.surfaceID = surface
        origin.ownerSocket = socket ?? appSocket
        origin.displayNameHint = hint
        origin.unavailable = unavailable
        return origin
    }

    private func host(
        _ id: String, label: String = "", key: Data?, target: String? = nil, sockets: [String]? = nil
    ) -> PaneOriginCandidate {
        PaneOriginCandidate(
            hostID: id, label: label.isEmpty ? id : label, machineKey: key,
            sshTarget: target ?? id, sshPort: 2222, identityFile: "/k",
            ownSockets: sockets ?? [appSocket]
        )
    }

    private func resolve(_ origin: Termmesh_Peer_V1_PaneOrigin, _ candidates: [PaneOriginCandidate]) -> PaneOriginResolution {
        PaneOriginResolver.resolve(origin, thisMachineKey: thisKey, candidates: candidates)
    }

    func testAttachesThroughTheViewersOwnRouteToTheMatchingMachine() {
        let result = resolve(origin(), [host("ssh:mac-sub2", key: otherKey), host("ssh:jw@mac-sub", key: subKey, target: "jw@mac-sub")])
        XCTAssertEqual(result, .attach(
            hostID: "ssh:jw@mac-sub",
            spec: .ssh(target: "jw@mac-sub", remoteSockPath: appSocket, port: 2222, identityFile: "/k"),
            surfaceID: surface
        ))
    }

    func testUsesASocketTheOwnerAdvertisedEvenWhenItIsNotTheProfileSocket() {
        let result = resolve(origin(socket: daemonSocket), [host("ssh:mac-sub", key: subKey, sockets: [appSocket, daemonSocket])])
        guard case .attach(_, .ssh(_, let socket, _, _), _) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(socket, daemonSocket)
    }

    func testRefusesASocketOnlyTheIntermediaryNamed() {
        XCTAssertEqual(
            resolve(origin(socket: "/tmp/elsewhere.sock"), [host("ssh:mac-sub", key: subKey)]),
            .blocked(.ownerSocketUnknown)
        )
    }

    func testAPaneOwnedByThisMacIsNeverAttachedRemotely() {
        XCTAssertEqual(resolve(origin(key: thisKey), [host("ssh:me", key: thisKey)]), .thisMac(surfaceID: surface))
    }

    func testUnavailableOriginsKeepTheirReason() {
        XCTAssertEqual(resolve(origin(unavailable: .exportDisabled), [host("ssh:mac-sub", key: subKey)]), .blocked(.exportDisabled))
        XCTAssertEqual(resolve(origin(unavailable: .ownerIdentityUnknown), [host("ssh:mac-sub", key: subKey)]), .blocked(.ownerIdentityUnknown))
    }

    func testMalformedOriginsReadAsUnknownOwner() {
        XCTAssertEqual(resolve(origin(key: Data(repeating: 1, count: 31)), [host("ssh:mac-sub", key: subKey)]), .blocked(.ownerIdentityUnknown))
        XCTAssertEqual(resolve(origin(socket: "relative.sock"), [host("ssh:mac-sub", key: subKey)]), .blocked(.ownerIdentityUnknown))
        var noSurface = origin()
        noSurface.surfaceID = Data()
        XCTAssertEqual(resolve(noSurface, [host("ssh:mac-sub", key: subKey)]), .blocked(.ownerIdentityUnknown))
    }

    func testANameMatchNeverStandsInForTheKey() {
        XCTAssertEqual(resolve(origin(), [host("ssh:jw@mac-sub", label: "mac-sub", key: otherKey)]), .blocked(.machineMismatch))
    }

    func testAHostWithoutARecordedKeyMayStillBeTheOwner() {
        XCTAssertEqual(resolve(origin(), [host("ssh:mac-sub2", key: otherKey), host("ssh:new", key: nil)]), .blocked(.unverifiedHost))
    }

    func testNoRegisteredHostMeansNotRegistered() {
        XCTAssertEqual(resolve(origin(), [host("ssh:mac-sub2", key: otherKey)]), .blocked(.noMatchingHost))
        XCTAssertEqual(resolve(origin(), []), .blocked(.noMatchingHost))
    }

    func testStoredKeysSurviveARoundTripAndDropGarbage() {
        var keys = PeerHostMachineKeys(stored: ["ssh:bad": "zz", "ssh:short": "abcd"])
        XCTAssertTrue(keys.byHost.isEmpty)
        XCTAssertTrue(keys.record(subKey, forHost: "ssh:mac-sub"))
        XCTAssertFalse(keys.record(subKey, forHost: "ssh:mac-sub"))
        XCTAssertFalse(keys.record(Data([1, 2]), forHost: "ssh:mac-sub2"))
        XCTAssertEqual(PeerHostMachineKeys(stored: keys.stored).byHost, ["ssh:mac-sub": subKey])
    }
}

final class PaneOriginCellTests: XCTestCase {
    private let spec = PeerPaneHostSpec.ssh(target: "mac-sub", remoteSockPath: "/tmp/p.sock", port: nil, identityFile: nil)
    private let surface = Data(repeating: 0x17, count: 16)
    private var attach: PaneOriginResolution { .attach(hostID: "ssh:mac-sub", spec: spec, surfaceID: surface) }

    private func origin(_ hint: String = "mac-sub", unavailable: Termmesh_Peer_V1_PaneOrigin.Unavailable = .none) -> Termmesh_Peer_V1_PaneOrigin {
        var origin = Termmesh_Peer_V1_PaneOrigin()
        origin.machineKey = Data(repeating: 0x5B, count: 32)
        origin.surfaceID = surface
        origin.ownerSocket = "/tmp/p.sock"
        origin.displayNameHint = hint
        origin.unavailable = unavailable
        return origin
    }

    func testAResolvedOriginStartsAnAttachAndWaitsForIt() {
        var cell = PaneOriginCell(origin: origin(), resolution: attach)
        XCTAssertEqual(cell.state, .connecting)
        XCTAssertEqual(cell.initialEffect, .attach(spec: spec, surfaceID: surface, attempt: 1))
        XCTAssertTrue(cell.attachFinished(attempt: 1, failure: nil))
        XCTAssertEqual(cell.state, .attached)
    }

    func testAnAttachThatFindsThisMacsKeyShowsThisMacAndDropsItsResult() {
        var cell = PaneOriginCell(origin: origin(), resolution: attach)
        XCTAssertNil(cell.ownerIsThisMac(attempt: 1, resolution: attach), "a remote owner keeps attaching")
        XCTAssertEqual(cell.ownerIsThisMac(attempt: 1, resolution: .thisMac(surfaceID: surface)), .show(.thisMac))
        XCTAssertEqual(cell.state, .thisMac)
        XCTAssertFalse(cell.attachFinished(attempt: 1, failure: nil), "the dropped attach must not mark the cell attached")
        XCTAssertEqual(cell.state, .thisMac)
    }

    func testOnlyTheAttemptStillConnectingCanTurnIntoThisMac() {
        var cell = PaneOriginCell(origin: origin(), resolution: attach)
        XCTAssertNil(cell.ownerIsThisMac(attempt: 0, resolution: .thisMac(surfaceID: surface)))
        XCTAssertTrue(cell.attachFinished(attempt: 1, failure: nil))
        XCTAssertNil(cell.ownerIsThisMac(attempt: 1, resolution: .thisMac(surfaceID: surface)))
        XCTAssertEqual(cell.state, .attached)
    }

    func testAFailedAttachBlocksWithItsReason() {
        var cell = PaneOriginCell(origin: origin(), resolution: attach)
        XCTAssertTrue(cell.attachFinished(attempt: 1, failure: .unreachable))
        XCTAssertEqual(cell.state, .blocked(.unreachable))
    }

    func testAReplacedAttemptsResultIsDropped() {
        var cell = PaneOriginCell(origin: origin(), resolution: attach)
        XCTAssertEqual(cell.layoutChanged(origin("renamed"), resolution: attach), .attach(spec: spec, surfaceID: surface, attempt: 2))
        XCTAssertFalse(cell.attachFinished(attempt: 1, failure: nil))
        XCTAssertEqual(cell.state, .connecting)
        XCTAssertTrue(cell.attachFinished(attempt: 2, failure: nil))
    }

    func testTheSameOriginOnTheNextPushChangesNothing() {
        var cell = PaneOriginCell(origin: origin(), resolution: attach)
        _ = cell.attachFinished(attempt: 1, failure: nil)
        XCTAssertNil(cell.layoutChanged(origin(), resolution: attach))
        XCTAssertEqual(cell.state, .attached)
    }

    func testAnOriginThatBecomesAvailableIsResolvedAgain() {
        var cell = PaneOriginCell(origin: origin(unavailable: .ownerIdentityUnknown), resolution: .blocked(.ownerIdentityUnknown))
        XCTAssertEqual(cell.initialEffect, .show(.blocked(.ownerIdentityUnknown)))
        XCTAssertEqual(cell.layoutChanged(origin(), resolution: attach), .attach(spec: spec, surfaceID: surface, attempt: 2))
    }

    func testHostChangesOnlyRetryWhenTheAnswerChanges() {
        var cell = PaneOriginCell(origin: origin(), resolution: .blocked(.unverifiedHost))
        XCTAssertNil(cell.hostsChanged(resolution: .blocked(.unverifiedHost)))
        XCTAssertEqual(cell.hostsChanged(resolution: attach), .attach(spec: spec, surfaceID: surface, attempt: 2))
    }

    func testAFailingHostIsNotRedialedOnUnrelatedHostUpdates() {
        var cell = PaneOriginCell(origin: origin(), resolution: attach)
        _ = cell.attachFinished(attempt: 1, failure: .unreachable)
        XCTAssertNil(cell.hostsChanged(resolution: attach))
        XCTAssertEqual(cell.retry(resolution: attach), .attach(spec: spec, surfaceID: surface, attempt: 2))
    }

    func testRetryAndHostChangesLeaveAWorkingCellAlone() {
        var cell = PaneOriginCell(origin: origin(), resolution: attach)
        XCTAssertNil(cell.retry(resolution: attach))
        _ = cell.attachFinished(attempt: 1, failure: nil)
        XCTAssertNil(cell.retry(resolution: .blocked(.noMatchingHost)))
        XCTAssertNil(cell.hostsChanged(resolution: .blocked(.noMatchingHost)))
        XCTAssertEqual(cell.state, .attached)
    }

    func testAttachFailuresAreClassified() {
        XCTAssertEqual(PaneOriginBlockReason.attachFailure(PeerSessionError.authRejected(reason: "x")), .authRejected)
        XCTAssertEqual(PaneOriginBlockReason.attachFailure(PeerSessionError.attachRejected(reason: "surface not found")), .surfaceGone)
        XCTAssertEqual(PaneOriginBlockReason.attachFailure(PeerSessionError.attachRejected(reason: "already attached")), .unreachable)
        XCTAssertEqual(
            PaneOriginBlockReason.attachFailure(PeerSSHTunnelError.socketNeverAppeared("ssh stderr: jw@mac-sub: Permission denied (publickey).")),
            .authRejected
        )
        XCTAssertEqual(PaneOriginBlockReason.attachFailure(PeerSSHTunnelError.socketNeverAppeared("Timeout")), .unreachable)
        XCTAssertEqual(
            PaneOriginBlockReason.attachFailure(PeerSSHTunnelError.spawnFailed(
                "ssh exited with code 255: nosuchuser@mac-sub-t: Permission denied (publickey,password,keyboard-interactive)."
            )),
            .authRejected
        )
        XCTAssertEqual(PaneOriginBlockReason.attachFailure(PeerSSHTunnelError.spawnFailed("ssh exited with code 255: Connection refused")), .unreachable)
    }

    func testEveryBlockedNoticeNamesTheOwnerAndOffersARetry() {
        for reason in PaneOriginBlockReason.allCases {
            let text = PaneOriginNotice.text(for: .blocked(reason), owner: "mac-sub")
            XCTAssertTrue(text.hasPrefix("\u{1B}[2J"), "\(reason)")
            XCTAssertFalse(text.contains("%@"), "\(reason)")
        }
        XCTAssertTrue(PaneOriginNotice.text(for: .blocked(.unreachable), owner: "mac-sub").contains("mac-sub"))
        XCTAssertEqual(PaneOriginNotice.text(for: .attached, owner: "mac-sub"), "")
    }

    func testABlockedNoticeStartsBelowItsBanner() {
        func blankRowsAbove(_ text: String) -> Int {
            var rest = Substring(text.dropFirst("\u{1B}[2J\u{1B}[H".count))
            var rows = 0
            while rest.hasPrefix("\r\n") { rest = rest.dropFirst(); rows += 1 }
            return rows
        }
        XCTAssertEqual(blankRowsAbove(PaneOriginNotice.text(for: .blocked(.noMatchingHost), owner: "mac-sub")), PaneOriginNotice.bannerRows)
        XCTAssertEqual(blankRowsAbove(PaneOriginNotice.text(for: .connecting, owner: "mac-sub")), 1)
    }
}

@MainActor
final class MirrorOriginLeafTests: XCTestCase {
    private func origin(_ hint: String) -> Termmesh_Peer_V1_PaneOrigin {
        var origin = Termmesh_Peer_V1_PaneOrigin()
        origin.machineKey = Data(repeating: 0x5B, count: 32)
        origin.surfaceID = Data(repeating: 0x17, count: 16)
        origin.ownerSocket = "/tmp/p.sock"
        origin.displayNameHint = hint
        return origin
    }

    func testOnlyMirrorsAskForOriginLeaves() {
        XCTAssertTrue(PeerWorkspaceMirrorController.mirrorHandshakeOptions.capabilities.contains(PeerCapability.paneOriginV1))
        XCTAssertFalse(PeerCapability.supported.contains(PeerCapability.paneOriginV1))
    }

    func testAnActiveTabWithoutItsOwnOriginTakesThePanes() {
        var pane = Termmesh_Peer_V1_WorkspacePane()
        pane.surfaceID = Data([1])
        pane.origin = origin("pane")
        var active = Termmesh_Peer_V1_PaneTab()
        active.surfaceID = Data([1])
        var local = Termmesh_Peer_V1_PaneTab()
        local.surfaceID = Data([2])
        var tagged = Termmesh_Peer_V1_PaneTab()
        tagged.surfaceID = Data([3])
        tagged.origin = origin("tab")
        pane.tabs = [active, local, tagged]

        let tabs = PeerWorkspaceMirrorController.mirroredTabs(of: pane)
        XCTAssertEqual(tabs.map(\.origin?.displayNameHint), ["pane", nil, "tab"])
    }

    func testAPaneWithoutTabsCarriesItsOrigin() {
        var pane = Termmesh_Peer_V1_WorkspacePane()
        pane.surfaceID = Data([1])
        pane.origin = origin("pane")
        XCTAssertEqual(PeerWorkspaceMirrorController.mirroredTabs(of: pane).map(\.origin?.displayNameHint), ["pane"])
    }
}

final class PaneOriginActionTests: XCTestCase {
    private let key = Data(repeating: 0x5B, count: 32)

    private func origin(hint: String = "mac-sub") -> Termmesh_Peer_V1_PaneOrigin {
        var origin = Termmesh_Peer_V1_PaneOrigin()
        origin.machineKey = key
        origin.surfaceID = Data(repeating: 0x17, count: 16)
        origin.ownerSocket = "/tmp/p.sock"
        origin.displayNameHint = hint
        return origin
    }

    private func host(_ id: String, key: Data?, label: String? = nil) -> PaneOriginCandidate {
        PaneOriginCandidate(hostID: id, label: label ?? id, machineKey: key, sshTarget: id, sshPort: nil, identityFile: nil, ownSockets: [])
    }

    func testAnUnregisteredOwnerOffersToAddAHost() {
        XCTAssertEqual(PaneOriginResolver.action(for: .noMatchingHost, origin: origin(), candidates: []), .addHost)
    }

    func testUncheckedHostsAreTheOnesToConnect() {
        let hosts = [host("ssh:b", key: nil), host("ssh:a", key: nil), host("ssh:c", key: Data(repeating: 1, count: 32))]
        XCTAssertEqual(PaneOriginResolver.action(for: .unverifiedHost, origin: origin(), candidates: hosts), .connectHosts(["ssh:a", "ssh:b"]))
    }

    func testAnUnknownSocketPointsAtTheSameMachine() {
        let hosts = [host("ssh:mac-sub", key: key), host("ssh:other", key: nil)]
        XCTAssertEqual(PaneOriginResolver.action(for: .ownerSocketUnknown, origin: origin(), candidates: hosts), .connectHosts(["ssh:mac-sub"]))
    }

    func testOnlyAnUnknownSocketConnectsTheSameMachineWithoutAsking() {
        let hosts = [host("ssh:mac-sub", key: key), host("ssh:other", key: nil)]
        XCTAssertEqual(
            PaneOriginResolver.hostsToConnectWithoutAsking(for: .ownerSocketUnknown, origin: origin(), candidates: hosts, alreadyTried: []),
            ["ssh:mac-sub"]
        )
        for reason in PaneOriginBlockReason.allCases where reason != .ownerSocketUnknown {
            let named = [host("ssh:mac-sub", key: nil), host("ssh:jw@mac-sub", key: Data(repeating: 9, count: 32), label: "mac-sub")]
            XCTAssertEqual(
                PaneOriginResolver.hostsToConnectWithoutAsking(for: reason, origin: origin(), candidates: named, alreadyTried: []),
                [], "\(reason) picks a host by name or not at all, so the user chooses"
            )
        }
    }

    func testAHostIsConnectedWithoutAskingOnlyOnce() {
        let hosts = [host("ssh:mac-sub", key: key), host("ssh:mac-sub-lan", key: key)]
        XCTAssertEqual(
            PaneOriginResolver.hostsToConnectWithoutAsking(
                for: .ownerSocketUnknown, origin: origin(), candidates: hosts, alreadyTried: ["ssh:mac-sub"]
            ),
            ["ssh:mac-sub-lan"]
        )
    }

    func testAHostThatFailedToConnectIsNotDialedAgain() {
        var ledger = PaneOriginAutoConnectLedger()
        let hosts = [host("ssh:mac-sub", key: key)]
        XCTAssertEqual(ledger.hostsToConnect(for: .ownerSocketUnknown, origin: origin(), candidates: hosts), ["ssh:mac-sub"])
        // The connect failed: the cell is still blocked and the hosts list changes again.
        XCTAssertEqual(ledger.hostsToConnect(for: .ownerSocketUnknown, origin: origin(), candidates: hosts), [])
        XCTAssertEqual(ledger.hostsToConnect(for: .ownerSocketUnknown, origin: origin(hint: "other"), candidates: hosts), [])
    }

    func testAnAttachFreesItsHostForTheNextBlockedCell() {
        var ledger = PaneOriginAutoConnectLedger()
        let hosts = [host("ssh:mac-sub", key: key), host("ssh:mac-sub-lan", key: key)]
        XCTAssertEqual(
            ledger.hostsToConnect(for: .ownerSocketUnknown, origin: origin(), candidates: hosts),
            ["ssh:mac-sub", "ssh:mac-sub-lan"]
        )
        ledger.attached(through: "ssh:mac-sub")
        // The host dropped its connection later and a new cell is blocked on its socket.
        XCTAssertEqual(ledger.hostsToConnect(for: .ownerSocketUnknown, origin: origin(), candidates: hosts), ["ssh:mac-sub"])
    }

    func testOtherReasonsLeaveTheLedgerAlone() {
        var ledger = PaneOriginAutoConnectLedger()
        let hosts = [host("ssh:mac-sub", key: nil)]
        XCTAssertEqual(ledger.hostsToConnect(for: .unverifiedHost, origin: origin(), candidates: hosts), [])
        XCTAssertEqual(
            ledger.hostsToConnect(for: .ownerSocketUnknown, origin: origin(), candidates: [host("ssh:mac-sub", key: key)]),
            ["ssh:mac-sub"]
        )
    }

    func testAMismatchRefreshesTheSameNamedHost() {
        let hosts = [host("ssh:jw@mac-sub", key: Data(repeating: 9, count: 32), label: "mac-sub")]
        XCTAssertEqual(PaneOriginResolver.action(for: .machineMismatch, origin: origin(), candidates: hosts), .connectHosts(["ssh:jw@mac-sub"]))
    }

    func testFailuresOnlyRetry() {
        for reason in [PaneOriginBlockReason.unreachable, .authRejected, .surfaceGone, .ownerIdentityUnknown, .exportDisabled] {
            XCTAssertNil(PaneOriginResolver.action(for: reason, origin: origin(), candidates: [host("ssh:x", key: nil)]), "\(reason)")
        }
    }

    func testTheCauseIsShownOnlyWhenGiven() {
        let withCause = PaneOriginNotice.text(for: .blocked(.authRejected), owner: "mac-sub", cause: "Permission denied (publickey)")
        XCTAssertTrue(withCause.contains("Permission denied (publickey)"))
        XCTAssertFalse(PaneOriginNotice.text(for: .blocked(.noMatchingHost), owner: "mac-sub").contains("Permission"))
        for reason in PaneOriginBlockReason.allCases { XCTAssertFalse(reason.shortText.isEmpty) }
    }
}

final class PaneOriginTextSafetyTests: XCTestCase {
    func testTextFromAnotherMachineCannotDriveTheTerminal() {
        let hostile = "mac-sub\u{1B}]52;c;ZXZpbA==\u{07}\r\nrm -rf ~"
        let text = PaneOriginNotice.text(for: .blocked(.unreachable), owner: hostile, cause: "line one\nline two\u{1B}[2J")
        XCTAssertFalse(text.dropFirst(7).contains("\u{1B}"), "only the notice's own clear-screen may use ESC")
        XCTAssertFalse(text.contains("\u{07}"))
        XCTAssertTrue(text.contains("line one line two"))
    }

    func testLongCausesAreCut() {
        let cause = PaneOriginNotice.oneLine(String(repeating: "x", count: 500))
        XCTAssertEqual(cause.count, 160)
        XCTAssertTrue(cause.hasSuffix("…"))
    }

    func testUncheckedHostsNamedLikeTheOwnerAreConnectedFirst() {
        var origin = Termmesh_Peer_V1_PaneOrigin()
        origin.machineKey = Data(repeating: 0x5B, count: 32)
        origin.displayNameHint = "mac-sub"
        let hosts = ["ssh:jw@mac-sub", "ssh:mac-sub2", "ssh:linux"].map {
            PaneOriginCandidate(hostID: $0, label: $0, machineKey: nil, sshTarget: String($0.dropFirst(4)), sshPort: nil, identityFile: nil, ownSockets: [])
        }
        XCTAssertEqual(PaneOriginResolver.action(for: .unverifiedHost, origin: origin, candidates: hosts), .connectHosts(["ssh:jw@mac-sub"]))
    }
}

@MainActor
final class PeerRelayInitialResumeSeqTests: XCTestCase {
    private let daemon = PeerCapabilities([PeerCapability.replayRingV1, PeerCapability.surfaceAgentV1])

    func testAgentSurfaceOnDaemonAsksForTheWholeRing() {
        XCTAssertEqual(
            PeerRelaySession.initialResumeSeq(surfaceType: "agent", hostCapabilities: daemon),
            .max
        )
    }

    func testASurfaceTheHostJustCreatedKeepsAFreshAttach() {
        XCTAssertEqual(
            PeerRelaySession.initialResumeSeq(surfaceType: "agent", hostCapabilities: daemon, freshSurface: true),
            0
        )
    }

    func testReplayHistoryBytesCoverTheAttachReplay() {
        func outcome(initial: UInt64, end: UInt64) -> PeerAttachOutcome {
            PeerAttachOutcome(
                surfaceID: Data([1]), initialByteSeq: initial, grantedMode: .coWrite,
                portsControlNonce: nil, replayEndSeq: end
            )
        }
        XCTAssertEqual(PeerRelaySession.replayHistoryBytes(outcome(initial: 100, end: 350)), 250)
        XCTAssertEqual(
            PeerRelaySession.replayHistoryBytes(outcome(initial: 100, end: 0)), 0,
            "a host that predates replay_end_seq reports no history"
        )
        XCTAssertEqual(PeerRelaySession.replayHistoryBytes(outcome(initial: 0, end: 0)), 0)
    }

    func testTerminalSurfaceKeepsAFreshAttach() {
        XCTAssertEqual(PeerRelaySession.initialResumeSeq(surfaceType: "", hostCapabilities: daemon), 0)
        XCTAssertEqual(PeerRelaySession.initialResumeSeq(surfaceType: "pty", hostCapabilities: daemon), 0)
    }

    func testHostWithoutReplayRingKeepsAFreshAttach() {
        XCTAssertEqual(
            PeerRelaySession.initialResumeSeq(
                surfaceType: "agent",
                hostCapabilities: PeerCapabilities([PeerCapability.surfaceAgentV1])
            ),
            0
        )
    }

    func testLivePresentationHostKeepsAFreshAttach() {
        XCTAssertEqual(
            PeerRelaySession.initialResumeSeq(
                surfaceType: "agent",
                hostCapabilities: PeerCapabilities([
                    PeerCapability.replayRingV1, PeerCapability.agentPresentationV1,
                ])
            ),
            0
        )
    }
}
