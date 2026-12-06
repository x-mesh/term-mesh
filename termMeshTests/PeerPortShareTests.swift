import XCTest
import PeerProto
import PeerProto
#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class PeerPortShareTests: XCTestCase {
    func testDefaultProviderRejectsServeAndWithholdsHostSupport() async {
        let provider = EchoSurfaceProvider(surfaces: [])
        let supportsSharing = await provider.supportsPortSharing()
        XCTAssertFalse(supportsSharing)
        var request = makeRequest()
        request.requestID = Data(repeating: 9, count: 16)
        let response = await provider.servePort(
            request,
            context: PeerPortShareAuthorizationContext(
                authenticatedPeerID: Data(repeating: 1, count: 16),
                attachedSurfaceIDs: [Data(repeating: 2, count: 16)]
            )
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.requestID, request.requestID)
        XCTAssertEqual(response.errorCode, "unsupported")
    }

    func testShareRequiresHostOptInUsableBackendAndAuthenticatedAttachment() {
        var request = makeRequest()
        let context = PeerPortShareAuthorizationContext(
            authenticatedPeerID: Data(repeating: 1, count: 16),
            attachedSurfaceIDs: [Data(repeating: 2, count: 16)]
        )
        let runtime = makeRuntime()

        XCTAssertEqual(
            PeerPortShareTransactionPolicy.validate(
                request: request, context: context, hostOptedIn: false, runtime: runtime
            ),
            .hostOptInRequired
        )
        XCTAssertEqual(
            PeerPortShareTransactionPolicy.validate(
                request: request, context: context, hostOptedIn: true, runtime: nil
            ),
            .backendUnavailable
        )
        XCTAssertEqual(
            PeerPortShareTransactionPolicy.validate(
                request: request,
                context: PeerPortShareAuthorizationContext(
                    authenticatedPeerID: context.authenticatedPeerID,
                    attachedSurfaceIDs: []
                ),
                hostOptedIn: true,
                runtime: runtime
            ),
            .attachmentRequired
        )
        XCTAssertNil(PeerPortShareTransactionPolicy.validate(
            request: request, context: context, hostOptedIn: true, runtime: runtime
        ))

        request.confirm = false
        XCTAssertEqual(
            PeerPortShareTransactionPolicy.validate(
                request: request, context: context, hostOptedIn: true, runtime: runtime
            ),
            .invalidRequest
        )
    }

    func testMockCASPlanPreservesUnmanagedServeStateAndRejectsPortCollision() throws {
        let mapping = makeMapping(port: 4300)
        let current = PeerPortShareConfig(
            etag: "etag-1",
            unmanagedFingerprint: "external-config-a",
            unmanagedTCPPorts: [8080],
            managedMappings: []
        )

        let proposed = try XCTUnwrap(current.adding(mapping, expectedETag: "etag-1"))
        XCTAssertEqual(proposed.unmanagedFingerprint, current.unmanagedFingerprint)
        XCTAssertEqual(proposed.unmanagedTCPPorts, current.unmanagedTCPPorts)
        XCTAssertEqual(proposed.managedMappings, [mapping])
        XCTAssertNil(current.adding(mapping, expectedETag: "stale-etag"))
        XCTAssertNil(current.adding(makeMapping(port: 8080), expectedETag: "etag-1"))

        XCTAssertTrue(PeerPortShareTransactionPolicy.canRetryAfterETagConflict(
            retries: 2,
            current: current,
            expectedUnmanagedFingerprint: "external-config-a",
            mapping: mapping
        ))
        XCTAssertFalse(PeerPortShareTransactionPolicy.canRetryAfterETagConflict(
            retries: 3,
            current: current,
            expectedUnmanagedFingerprint: "external-config-a",
            mapping: mapping
        ))
        XCTAssertFalse(PeerPortShareTransactionPolicy.canRetryAfterETagConflict(
            retries: 0,
            current: PeerPortShareConfig(
                etag: "etag-2", unmanagedFingerprint: "external-config-b",
                unmanagedTCPPorts: [], managedMappings: []
            ),
            expectedUnmanagedFingerprint: "external-config-a",
            mapping: mapping
        ))
    }

    func testServeMutationAcceptsNullConfigAndRejectsMalformedExistingMappings() throws {
        XCTAssertNotNil(try PeerPortShareServeConfigMutation.adding(
            to: Data("null".utf8), sessionID: "session", listenerPort: 4300, proxyPort: 39001
        ))
        for config in [
            #"{"Foreground":{"other-session":{"TCP":[]}}}"#,
            #"{"Foreground":{"session":{"TCP":[]}}}"#,
            #"{"TCP":[]}"#,
            #"{"Foreground":[]}"#,
        ] {
            XCTAssertThrowsError(try PeerPortShareServeConfigMutation.adding(
                to: Data(config.utf8), sessionID: "session", listenerPort: 4300, proxyPort: 39001
            ))
        }
    }

    func testLocalAPIServeMutationPreservesExternalConfigAndRemovesOnlyExactEntry() throws {
        let original = try JSONSerialization.data(withJSONObject: [
            "TCP": ["443": ["HTTPS": true]],
            "Web": ["node.example.ts.net:443": ["Handlers": ["/": ["Proxy": "http://127.0.0.1:3000"]]]],
            "AllowFunnel": ["node.example.ts.net:443": true],
            "Services": ["svc:abc": ["Ports": ["443": "https"]]],
            "Foreground": [
                "other-session": ["TCP": ["8123": ["TCPForward": "127.0.0.1:8123"]]],
                "our-session": ["Web": ["kept": true]]
            ]
        ], options: [.sortedKeys])
        let mutation = try XCTUnwrap(PeerPortShareServeConfigMutation.adding(
            to: original, sessionID: "our-session", listenerPort: 4300, proxyPort: 39001
        ))
        let added = try XCTUnwrap(JSONSerialization.jsonObject(with: mutation.body) as? [String: Any])
        let before = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        for key in ["TCP", "Web", "AllowFunnel", "Services"] {
            XCTAssertTrue(NSDictionary(dictionary: added[key] as! [String: Any])
                .isEqual(to: before[key] as! [String: Any]), "external \(key) settings changed")
        }
        XCTAssertEqual(
            ((added["Foreground"] as? [String: Any])?["our-session"] as? [String: Any])?["Web"] as? [String: Bool],
            ["kept": true]
        )
        XCTAssertEqual(
            (((added["Foreground"] as? [String: Any])?["our-session"] as? [String: Any])?["TCP"] as? [String: Any])?["4300"] as? [String: String],
            ["TCPForward": "127.0.0.1:39001"]
        )
        XCTAssertNil(try PeerPortShareServeConfigMutation.adding(
            to: original, sessionID: "our-session", listenerPort: 443, proxyPort: 39001
        ))
        XCTAssertNil(try PeerPortShareServeConfigMutation.adding(
            to: original, sessionID: "our-session", listenerPort: 8123, proxyPort: 39001
        ))

        let removed = try XCTUnwrap(PeerPortShareServeConfigMutation.removing(
            from: mutation.body, sessionID: "our-session", listenerPort: 4300,
            proxyPort: 39001, expectedFingerprint: mutation.fingerprint
        ))
        let removedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: removed) as? [String: Any])
        XCTAssertNil(
            (((removedJSON["Foreground"] as? [String: Any])?["our-session"] as? [String: Any])?["TCP"] as? [String: Any])?["4300"]
        )
        XCTAssertEqual(
            (((removedJSON["Foreground"] as? [String: Any])?["other-session"] as? [String: Any])?["TCP"] as? [String: Any])?["8123"] as? [String: String],
            ["TCPForward": "127.0.0.1:8123"]
        )
        XCTAssertNil(try PeerPortShareServeConfigMutation.removing(
            from: mutation.body, sessionID: "our-session", listenerPort: 4300,
            proxyPort: 39002, expectedFingerprint: mutation.fingerprint
        ))
    }

    func testIndependentLocalAPIMockEnforcesETagAndForegroundLeaseLifetime() async throws {
        let mock = MockPeerPortShareLocalAPIClient()
        let lease = try await mock.acquireForegroundLease()
        XCTAssertEqual(lease.sessionID, "foreground-1")
        XCTAssertEqual(lease.nodeIdentity, "node-1")
        let mapping = PeerPortShareMapping(
            shareID: "share-mock",
            idempotencyKey: "idempotency-mock",
            requesterPeerID: "peer-mock",
            workspaceID: String(repeating: "1", count: 32),
            surfaceID: String(repeating: "2", count: 32),
            nodeIdentity: lease.nodeIdentity,
            foregroundSessionID: lease.sessionID,
            endpointID: "endpoint-mock",
            ownerGeneration: "generation-mock",
            revision: 4,
            hostPort: 4300,
            proxyPort: 39001,
            fingerprint: ""
        )
        let fingerprint = try await PeerPortShareLocalAPITransaction.add(
            client: mock, lease: lease, mapping: mapping,
            listenerPort: 4300, proxyPort: 39001
        )
        XCTAssertFalse(fingerprint.isEmpty)
        let managedMapping = PeerPortShareMapping(
            shareID: mapping.shareID,
            idempotencyKey: mapping.idempotencyKey,
            requesterPeerID: mapping.requesterPeerID,
            workspaceID: mapping.workspaceID,
            surfaceID: mapping.surfaceID,
            nodeIdentity: mapping.nodeIdentity,
            foregroundSessionID: mapping.foregroundSessionID,
            endpointID: mapping.endpointID,
            ownerGeneration: mapping.ownerGeneration,
            revision: mapping.revision,
            hostPort: mapping.hostPort,
            proxyPort: mapping.proxyPort,
            fingerprint: fingerprint
        )
        try await PeerPortShareLocalAPITransaction.remove(
            client: mock, lease: lease, mapping: managedMapping,
            listenerPort: 4300, proxyPort: 39001
        )
        try await PeerPortShareLocalAPITransaction.remove(
            client: mock, lease: lease, mapping: managedMapping,
            listenerPort: 4300, proxyPort: 39001
        )
        do {
            try await mock.compareAndSetServeConfig(Data(), etag: "stale-etag")
            XCTFail("stale ETag unexpectedly changed Serve config")
        } catch {
            XCTAssertEqual(error as? PeerPortShareLocalAPIError, .etagConflict)
        }
        await mock.closeForegroundLease()
        let counts = await mock.callCounts
        XCTAssertEqual(counts, [1, 4, 3, 1])
    }

    func testEndpointIdentityMustMatchTheExactAuthenticatedAttachment() {
        let request = makeRequest()
        let surfaceID = Data(repeating: 2, count: 16)
        let context = PeerPortShareAuthorizationContext(
            authenticatedPeerID: Data(repeating: 1, count: 16),
            attachedSurfaceIDs: [surfaceID]
        )
        let identity = PeerPortShareEndpointIdentity(
            endpointID: request.endpointID,
            ownerGeneration: request.ownerGeneration,
            revision: request.revision,
            surfaceID: surfaceID
        )
        XCTAssertNil(PeerPortShareTransactionPolicy.validateEndpoint(
            request: request, endpoint: identity, context: context
        ))
        XCTAssertEqual(PeerPortShareTransactionPolicy.validateEndpoint(
            request: request,
            endpoint: PeerPortShareEndpointIdentity(
                endpointID: identity.endpointID,
                ownerGeneration: Data(repeating: 7, count: 16),
                revision: identity.revision,
                surfaceID: surfaceID
            ),
            context: context
        ), .staleEndpoint)
        XCTAssertEqual(PeerPortShareTransactionPolicy.validateEndpoint(
            request: request,
            endpoint: PeerPortShareEndpointIdentity(
                endpointID: identity.endpointID,
                ownerGeneration: identity.ownerGeneration,
                revision: identity.revision,
                surfaceID: Data(repeating: 8, count: 16)
            ),
            context: context
        ), .attachmentRequired)
    }

    func testRevokeRequiresExactManagedIdentityAndOriginalForegroundSession() {
        let mapping = makeMapping(port: 4300)
        let config = PeerPortShareConfig(
            etag: "etag-1", unmanagedFingerprint: "external",
            unmanagedTCPPorts: [], managedMappings: [mapping]
        )
        XCTAssertTrue(PeerPortShareTransactionPolicy.canRemove(
            mapping: mapping, current: config, runtime: makeRuntime()
        ))
        XCTAssertNil(config.removing(
            shareID: mapping.shareID, fingerprint: "replacement", expectedETag: "etag-1"
        ))
        XCTAssertFalse(PeerPortShareTransactionPolicy.canRemove(
            mapping: mapping,
            current: config,
            runtime: PeerPortShareRuntime(
                nodeIdentity: mapping.nodeIdentity,
                foregroundSessionID: "new-session",
                tailnetAddress: "tcp://node.tailnet:4300",
                etag: "etag-1", runtimeDiscovered: true,
                backendCompatible: true, authorized: true
            )
        ))
    }

    func testJournalLifecycleRejectsUnsafeTransitionsAndPersistsExactMapping() throws {
        XCTAssertEqual(PeerPortShareTransactionPolicy.transition(.pending, to: .active), .active)
        XCTAssertEqual(PeerPortShareTransactionPolicy.transition(.active, to: .revoking), .revoking)
        XCTAssertEqual(PeerPortShareTransactionPolicy.transition(.revoking, to: .cleanupPending), .cleanupPending)
        XCTAssertNil(PeerPortShareTransactionPolicy.transition(.active, to: .pending))

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("peer-port-share-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FilePeerPortShareJournal(
            fileURL: directory.appendingPathComponent("journal.json")
        )
        let mapping = makeMapping(port: 4300)
        let entry = try PeerPortShareTransactionPolicy.journalPending(mapping, store: store)
        XCTAssertEqual(try store.load(), [entry])
        XCTAssertEqual(try PeerPortShareTransactionPolicy.journalPending(mapping, store: store), entry)
        try PeerPortShareTransactionPolicy.persistTransition(.active, for: mapping, store: store)
        XCTAssertEqual(try store.load().first?.state, .active)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testMockTransactionsOnSameHostPortAreSerialized() async throws {
        let serialiser = PeerPortSharePortSerialiser()
        let counter = ActiveTransactionCounter()
        async let first: Int = serialiser.withLock(port: 4300) {
            await counter.enter()
            try await Task.sleep(for: .milliseconds(20))
            await counter.leave()
            return 1
        }
        async let second: Int = serialiser.withLock(port: 4300) {
            await counter.enter()
            try await Task.sleep(for: .milliseconds(20))
            await counter.leave()
            return 2
        }
        let firstResult = try await first
        let secondResult = try await second
        let maximumActive = await counter.maximumActive
        XCTAssertEqual(firstResult + secondResult, 3)
        XCTAssertEqual(maximumActive, 1)
    }

    private func makeRequest() -> Termmesh_Peer_V1_PortsServeRequest {
        var request = Termmesh_Peer_V1_PortsServeRequest()
        request.requestID = Data(repeating: 3, count: 16)
        request.endpointID = Data(repeating: 4, count: 16)
        request.ownerGeneration = Data(repeating: 5, count: 16)
        request.revision = 9
        request.idempotencyKey = Data(repeating: 6, count: 16)
        request.confirm = true
        return request
    }

    private func makeRuntime() -> PeerPortShareRuntime {
        PeerPortShareRuntime(
            nodeIdentity: "node-identity",
            foregroundSessionID: "foreground-session",
            tailnetAddress: "tcp://node.tailnet:4300",
            etag: "etag-1",
            runtimeDiscovered: true,
            backendCompatible: true,
            authorized: true
        )
    }

    private func makeMapping(port: UInt16) -> PeerPortShareMapping {
        PeerPortShareMapping(
            shareID: "share-1",
            idempotencyKey: "key-1",
            requesterPeerID: "peer-1",
            workspaceID: String(repeating: "1", count: 32),
            surfaceID: String(repeating: "2", count: 32),
            nodeIdentity: "node-identity",
            foregroundSessionID: "foreground-session",
            endpointID: "endpoint-1",
            ownerGeneration: "generation-1",
            revision: 9,
            hostPort: port,
            proxyPort: 39001,
            fingerprint: "managed-entry-fingerprint"
        )
    }

    @MainActor
    func testCleanupRetryRunsAgainForARequestThatArrivesDuringAnAttempt() async {
        let probe = CleanupAttemptProbe(results: [true, true])
        let retrier = PeerPortShareCleanupRetrier(delays: [.zero, .zero]) { await probe.attempt() }
        retrier.schedule()
        await fulfillment(of: [probe.firstStarted], timeout: 2)
        retrier.schedule()
        probe.releaseFirst()
        await fulfillment(of: [probe.secondStarted], timeout: 2)
        XCTAssertEqual(probe.attempts, 2)
    }

    @MainActor
    func testCleanupRetryStartsAgainForARequestDuringItsLastAttempt() async {
        let probe = CleanupAttemptProbe(results: [false, true])
        let retrier = PeerPortShareCleanupRetrier(delays: [.zero]) { await probe.attempt() }
        retrier.schedule()
        await fulfillment(of: [probe.firstStarted], timeout: 2)
        retrier.schedule()
        probe.releaseFirst()
        await fulfillment(of: [probe.secondStarted], timeout: 2)
        XCTAssertEqual(probe.attempts, 2)
    }

    @MainActor
    func testCleanupRetryStopsAfterASuccessWithNoNewRequest() async throws {
        let probe = CleanupAttemptProbe(results: [true, true])
        let retrier = PeerPortShareCleanupRetrier(delays: [.zero, .zero]) { await probe.attempt() }
        retrier.schedule()
        await fulfillment(of: [probe.firstStarted], timeout: 2)
        probe.releaseFirst()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(probe.attempts, 1)
    }

    @MainActor
    func testCancelledCleanupRetryNeverAttemptsAfterItsBackoff() async throws {
        let probe = CleanupAttemptProbe(results: [false, true])
        let retrier = PeerPortShareCleanupRetrier(
            delays: [.zero, .milliseconds(150)]
        ) { await probe.attempt() }
        retrier.schedule()
        await fulfillment(of: [probe.firstStarted], timeout: 2)
        probe.releaseFirst()
        try await Task.sleep(for: .milliseconds(50))
        retrier.cancel()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(probe.attempts, 1)
    }

    func testShareIDRoundTripsThroughTheWireIntoTheMintedForm() {
        let minted = UUID().uuidString.lowercased()
        let wire = withUnsafeBytes(of: UUID(uuidString: minted)!.uuid) { Data($0) }
        XCTAssertEqual(PeerPortShareWireID.shareID(fromWire: wire), minted)
        XCTAssertNil(PeerPortShareWireID.shareID(fromWire: Data(count: 15)))
    }
}

private actor MockPeerPortShareLocalAPIClient: PeerPortShareLocalAPIClient {
    private var leaseOpen = false
    private var config = PeerPortShareServeSnapshot(
        body: Data("{\"Foreground\":{}}".utf8),
        etag: "etag-1"
    )
    private var counts = [0, 0, 0, 0]

    var callCounts: [Int] { counts }

    func acquireForegroundLease() async throws -> PeerPortShareForegroundLease {
        counts[0] += 1
        leaseOpen = true
        return PeerPortShareForegroundLease(
            sessionID: "foreground-1",
            nodeIdentity: "node-1",
            tailnetDNSName: "node.example.ts.net",
            tailnetAddresses: ["100.64.0.1"]
        )
    }

    func readServeConfig() async throws -> PeerPortShareServeSnapshot {
        counts[1] += 1
        guard leaseOpen else { throw PeerPortShareLocalAPIError.unavailable }
        return config
    }

    func compareAndSetServeConfig(_ body: Data, etag: String) async throws {
        counts[2] += 1
        guard leaseOpen else { throw PeerPortShareLocalAPIError.unavailable }
        guard etag == config.etag else { throw PeerPortShareLocalAPIError.etagConflict }
        config = PeerPortShareServeSnapshot(body: body, etag: "etag-2")
    }

    func closeForegroundLease() async {
        counts[3] += 1
        leaseOpen = false
    }
}

private actor ActiveTransactionCounter {
    private var active = 0
    private(set) var maximumActive = 0

    func enter() {
        active += 1
        maximumActive = max(maximumActive, active)
    }

    func leave() { active -= 1 }
}

@MainActor
private final class CleanupAttemptProbe {
    let firstStarted = XCTestExpectation(description: "first cleanup attempt started")
    let secondStarted = XCTestExpectation(description: "second cleanup attempt started")
    private(set) var attempts = 0
    private var results: [Bool]
    private var release: CheckedContinuation<Void, Never>?

    init(results: [Bool]) { self.results = results }

    func attempt() async -> Bool {
        attempts += 1
        let result = results.isEmpty ? true : results.removeFirst()
        if attempts == 1 {
            firstStarted.fulfill()
            await withCheckedContinuation { release = $0 }
        } else if attempts == 2 {
            secondStarted.fulfill()
        }
        return result
    }

    func releaseFirst() {
        release?.resume()
        release = nil
    }
}
