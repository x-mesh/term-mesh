import XCTest
@testable import PeerProto

private actor EnsureMockHost {
    private let transport: MockTransport
    private var pendingInbound = Data()
    private var seq: UInt64 = 0

    init(transport: MockTransport) {
        self.transport = transport
    }

    func readRequest() async throws -> Termmesh_Peer_V1_EnsureSurfaceRequest {
        while true {
            if let envelope = try decodeFrame(from: &pendingInbound) {
                guard case .ensureSurfaceRequest(let request) = envelope.payload else {
                    throw PeerSessionError.unexpectedMessage("expected EnsureSurfaceRequest")
                }
                return request
            }
            pendingInbound.append(await transport.serverRead())
        }
    }

    func sendResponse(
        requestID: Data,
        result: Termmesh_Peer_V1_EnsureSurfaceResult = .created,
        surfaceByte: UInt8 = 0xA1
    ) async throws {
        var response = Termmesh_Peer_V1_EnsureSurfaceResponse()
        response.requestID = requestID
        response.result = result
        response.surfaceID = Data(repeating: surfaceByte, count: 16)
        response.instanceID = Data(repeating: surfaceByte &+ 1, count: 16)
        response.generation = 1
        response.pid = 123
        response.specHash = Data(repeating: surfaceByte &+ 2, count: 32)
        var envelope = Termmesh_Peer_V1_Envelope()
        seq &+= 1
        envelope.seq = seq
        envelope.ensureSurfaceResponse = response
        await transport.serverWrite(try encodeFrame(envelope))
    }
}

private actor TestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private actor SilentTerminateHost {
    private let transport: MockTransport
    let entered: TestGate
    let release: TestGate
    private var pendingInbound = Data()
    private var seq: UInt64 = 0

    init(transport: MockTransport, entered: TestGate, release: TestGate) {
        self.transport = transport
        self.entered = entered
        self.release = release
    }

    func run() async throws {
        _ = try await readFrame() // client Hello
        var hello = Termmesh_Peer_V1_Hello()
        hello.protocolVersion = "1.0.0"
        hello.peerID = Data(repeating: 0x41, count: 16)
        hello.capabilities = [PeerCapability.surfaceTerminateV1]
        try await send { $0.hello = hello }
        var challenge = Termmesh_Peer_V1_AuthChallenge()
        challenge.nonce = Data(repeating: 0x42, count: 32)
        challenge.supportedMethods = ["ssh-passthrough"]
        try await send { $0.authChallenge = challenge }
        _ = try await readFrame() // client Auth
        var auth = Termmesh_Peer_V1_AuthResult()
        auth.accepted = true
        auth.sessionID = Data(repeating: 0x43, count: 16)
        try await send { $0.authResult = auth }
        _ = try await readFrame() // TerminateSurfaceRequest; intentionally no reply
        await entered.open()
        await release.wait()
    }

    private func readFrame() async throws -> Termmesh_Peer_V1_Envelope {
        while true {
            if let envelope = try decodeFrame(from: &pendingInbound) { return envelope }
            pendingInbound.append(await transport.serverRead())
        }
    }

    private func send(
        _ configure: (inout Termmesh_Peer_V1_Envelope) -> Void
    ) async throws {
        seq &+= 1
        var envelope = Termmesh_Peer_V1_Envelope()
        envelope.seq = seq
        configure(&envelope)
        await transport.serverWrite(try encodeFrame(envelope))
    }
}

/// Answers `surface.*` calls the way the daemon does: `correlation_id` is
/// the request's seq. Sends a PtyData first and answers in reverse order.
private actor SurfaceCallMockHost {
    private let transport: MockTransport
    private let answers: Bool
    private var pendingInbound = Data()
    private var seq: UInt64 = 0

    init(transport: MockTransport, answers: Bool = true) {
        self.transport = transport
        self.answers = answers
    }

    func run(calls: Int) async throws {
        _ = try await readFrame()
        var hello = Termmesh_Peer_V1_Hello()
        hello.protocolVersion = "1.0.0"
        hello.peerID = Data(repeating: 0x51, count: 16)
        hello.capabilities = [PeerCapability.surfaceBackgroundV1]
        try await send { $0.hello = hello }
        var challenge = Termmesh_Peer_V1_AuthChallenge()
        challenge.nonce = Data(repeating: 0x52, count: 32)
        challenge.supportedMethods = ["ssh-passthrough"]
        try await send { $0.authChallenge = challenge }
        _ = try await readFrame()
        var auth = Termmesh_Peer_V1_AuthResult()
        auth.accepted = true
        auth.sessionID = Data(repeating: 0x53, count: 16)
        try await send { $0.authResult = auth }

        var requests: [Termmesh_Peer_V1_Envelope] = []
        while requests.count < calls {
            let envelope = try await readFrame()
            if case .teamCallRequest = envelope.payload { requests.append(envelope) }
        }
        var pty = Termmesh_Peer_V1_PtyData()
        pty.surfaceID = Data(repeating: 0x54, count: 16)
        pty.byteSeq = 1
        pty.payload = Data("x".utf8)
        try await send { $0.ptyData = pty }
        guard answers else { return }
        for request in requests.reversed() {
            var response = Termmesh_Peer_V1_TeamCallResponse()
            response.ok = true
            response.resultJson = request.teamCallRequest.paramsJson
            try await send {
                $0.correlationID = request.seq
                $0.teamCallResponse = response
            }
        }
    }

    private func readFrame() async throws -> Termmesh_Peer_V1_Envelope {
        while true {
            if let envelope = try decodeFrame(from: &pendingInbound) { return envelope }
            pendingInbound.append(await transport.serverRead())
        }
    }

    private func send(_ configure: (inout Termmesh_Peer_V1_Envelope) -> Void) async throws {
        seq &+= 1
        var envelope = Termmesh_Peer_V1_Envelope()
        envelope.seq = seq
        configure(&envelope)
        await transport.serverWrite(try encodeFrame(envelope))
    }
}

private struct EagerSurfaceHostWriteFailed: Error {}

/// A host that answers inside the client's write, before the write returns:
/// every answer reaches the session while its caller is still sending.
private actor EagerSurfaceHost {
    private var inbound = Data()
    private var outbound: [Data] = []
    private var reader: CheckedContinuation<Data, Never>?
    private var seq: UInt64 = 0
    private(set) var answered = 0
    private var holdNanos: UInt64 = 2_000_000

    func clientWrite(_ data: Data) async throws {
        inbound.append(data)
        holdNanos = 2_000_000
        var failAfterAnswer = false
        while let envelope = try decodeFrame(from: &inbound) {
            switch envelope.payload {
            case .hello:
                var hello = Termmesh_Peer_V1_Hello()
                hello.protocolVersion = "1.0.0"
                hello.peerID = Data(repeating: 0x61, count: 16)
                hello.capabilities = [PeerCapability.surfaceBackgroundV1]
                try push { $0.hello = hello }
                var challenge = Termmesh_Peer_V1_AuthChallenge()
                challenge.nonce = Data(repeating: 0x62, count: 32)
                challenge.supportedMethods = ["ssh-passthrough"]
                try push { $0.authChallenge = challenge }
            case .auth:
                var auth = Termmesh_Peer_V1_AuthResult()
                auth.accepted = true
                auth.sessionID = Data(repeating: 0x63, count: 16)
                try push { $0.authResult = auth }
            case .teamCallRequest(let request) where request.method == "surface.hold":
                break
            case .teamCallRequest(let request):
                if request.method == "surface.flood" {
                    // Answers to calls never made, while this send is held open.
                    for bogus in 0..<500 {
                        try push {
                            $0.correlationID = 1_000_000 + UInt64(bogus)
                            $0.teamCallResponse = Termmesh_Peer_V1_TeamCallResponse()
                        }
                    }
                    holdNanos = 300_000_000
                }
                failAfterAnswer = request.method == "surface.fail_after_answer"
                var response = Termmesh_Peer_V1_TeamCallResponse()
                response.ok = true
                response.resultJson = request.paramsJson
                try push {
                    $0.correlationID = envelope.seq
                    $0.teamCallResponse = response
                }
                answered += 1
            default:
                break
            }
        }
        // Hold the write open so the pump reads the answer first.
        try? await Task.sleep(nanoseconds: holdNanos)
        if failAfterAnswer { throw EagerSurfaceHostWriteFailed() }
    }

    func clientRead() async -> Data {
        if !outbound.isEmpty { return outbound.removeFirst() }
        return await withCheckedContinuation { reader = $0 }
    }

    private func push(_ configure: (inout Termmesh_Peer_V1_Envelope) -> Void) throws {
        seq &+= 1
        var envelope = Termmesh_Peer_V1_Envelope()
        envelope.seq = seq
        configure(&envelope)
        let frame = try encodeFrame(envelope)
        if let waiting = reader {
            reader = nil
            waiting.resume(returning: frame)
        } else {
            outbound.append(frame)
        }
    }
}

private actor CloseCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

private actor BlockingTestTransport {
    enum TransportError: Error { case closed }

    private var writeWaiters: [CheckedContinuation<Void, Error>] = []
    private var readWaiter: CheckedContinuation<Data, Error>?
    private(set) var writeStarted = false
    private(set) var closeCount = 0
    private(set) var writeCount = 0

    func read() async throws -> Data {
        try await withCheckedThrowingContinuation { readWaiter = $0 }
    }

    func write(_: Data) async throws {
        writeStarted = true
        writeCount += 1
        try await withCheckedThrowingContinuation { writeWaiters.append($0) }
    }

    func close() {
        closeCount += 1
        let writes = writeWaiters
        writeWaiters.removeAll()
        for waiter in writes { waiter.resume(throwing: TransportError.closed) }
        readWaiter?.resume(throwing: TransportError.closed)
        readWaiter = nil
    }

    func waitForWriteStart() async {
        while !writeStarted { await Task.yield() }
    }

    func waitForWriteCount(_ count: Int) async {
        while writeCount < count { await Task.yield() }
    }
}

final class PeerSessionEnsureTests: XCTestCase {
    private enum TestWriteError: Error, Equatable {
        case rejected
    }

    func testEnsureCarriesExplicitEnvironmentMap() async throws {
        let transport = MockTransport()
        let host = EnsureMockHost(transport: transport)
        let session = PeerSession(
            read: { await transport.clientRead() },
            write: { await transport.clientWrite($0) }
        )
        let requestID = Data(repeating: 0x31, count: 16)
        let pending = Task {
            try await session.ensureSurface(
                requestID: requestID,
                key: "agent-env",
                cwd: "/tmp",
                executable: "/bin/sh",
                kind: "agent",
                environment: [
                    "HTTPS_PROXY": "http://proxy.example:8080",
                    "TERMMESH_AGENT_NAME": "reviewer",
                ]
            )
        }

        let request = try await host.readRequest()
        XCTAssertEqual(request.env["HTTPS_PROXY"], "http://proxy.example:8080")
        XCTAssertEqual(request.env["TERMMESH_AGENT_NAME"], "reviewer")
        try await host.sendResponse(requestID: requestID)
        _ = try await pending.value
    }

    func testEnsureEnvironmentUsesPortableBoundedValidationBeforeWriting() async throws {
        let invalid: [[String: String]] = [
            ["한글": "value"],
            ["9STARTS_WITH_DIGIT": "value"],
            ["OK": String(repeating: "x", count: PeerEnsureEnvironment.maximumValueUTF8Bytes + 1)],
            ["OK": "bad\0value"],
            Dictionary(uniqueKeysWithValues: (0...PeerEnsureEnvironment.maximumCount).map {
                ("K\($0)", "v")
            }),
        ]
        for environment in invalid {
            let writes = CloseCounter()
            let session = PeerSession(
                read: { Data() },
                write: { _ in await writes.increment() }
            )
            do {
                _ = try await session.ensureSurface(
                    key: "invalid-env",
                    cwd: "/tmp",
                    executable: "/bin/sh",
                    environment: environment
                )
                XCTFail("invalid environment must fail before writing")
            } catch {
                XCTAssertTrue(String(describing: error).contains("Environment"))
            }
            let writeCount = await writes.value
            XCTAssertEqual(writeCount, 0)
        }
    }

    func testSurfaceExitedIsClassifiedWithExactStatus() async throws {
        let transport = MockTransport()
        let session = PeerSession(
            read: { await transport.clientRead() },
            write: { await transport.clientWrite($0) }
        )
        let surfaceID = Data(repeating: 0x52, count: 16)
        var exited = Termmesh_Peer_V1_SurfaceExited()
        exited.surfaceID = surfaceID
        exited.exitCode = 17
        exited.signal = 0
        exited.reason = "exited"
        var envelope = Termmesh_Peer_V1_Envelope()
        envelope.seq = 1
        envelope.surfaceExited = exited

        let waiting = Task { try await session.receiveNextMessage() }
        await transport.serverWrite(try encodeFrame(envelope))

        guard case .surfaceExited(let actualID, let code, let signal, let reason) =
            try await waiting.value else {
            return XCTFail("expected SurfaceExited")
        }
        XCTAssertEqual(actualID, surfaceID)
        XCTAssertEqual(code, 17)
        XCTAssertEqual(signal, 0)
        XCTAssertEqual(reason, "exited")
    }

    func testConcurrentEnsureCorrelatesOutOfOrderResponses() async throws {
        let transport = MockTransport()
        let host = EnsureMockHost(transport: transport)
        let session = PeerSession(
            read: { await transport.clientRead() },
            write: { await transport.clientWrite($0) }
        )
        let firstID = Data(repeating: 0x01, count: 16)
        let secondID = Data(repeating: 0x02, count: 16)

        async let first = session.ensureSurface(
            requestID: firstID, key: "first", cwd: "/tmp", executable: "/bin/sh"
        )
        async let second = session.ensureSurface(
            requestID: secondID, key: "second", cwd: "/tmp", executable: "/bin/sh"
        )

        let requestA = try await host.readRequest()
        let requestB = try await host.readRequest()
        let byteForRequest: (Data) -> UInt8 = { requestID in
            requestID == firstID ? 0xA1 : 0xB1
        }
        try await host.sendResponse(
            requestID: requestB.requestID,
            surfaceByte: byteForRequest(requestB.requestID)
        )
        try await host.sendResponse(
            requestID: requestA.requestID,
            surfaceByte: byteForRequest(requestA.requestID)
        )

        let outcomes = try await [first, second]
        XCTAssertEqual(outcomes[0].requestID, firstID)
        XCTAssertEqual(outcomes[0].surfaceID, Data(repeating: 0xA1, count: 16))
        XCTAssertEqual(outcomes[1].requestID, secondID)
        XCTAssertEqual(outcomes[1].surfaceID, Data(repeating: 0xB1, count: 16))
    }

    func testLastWaiterCancellationClosesTransportAndReleasesSession() async throws {
        let transport = MockTransport()
        let host = EnsureMockHost(transport: transport)
        let closeCounter = CloseCounter()
        var session: PeerSession? = PeerSession(
            read: { await transport.clientRead() },
            write: { await transport.clientWrite($0) },
            close: {
                await closeCounter.increment()
                await transport.serverWrite(Data())
            }
        )
        weak let weakSession = session
        let cancelledID = Data(repeating: 0x11, count: 16)

        let cancelled = Task { [weak session] in
            guard let session else { throw CancellationError() }
            return try await session.ensureSurface(
                requestID: cancelledID, key: "cancel", cwd: "/tmp", executable: "/bin/sh"
            )
        }
        _ = try await host.readRequest()
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("cancelled ensure must throw")
        } catch is CancellationError {
            // Expected.
        }
        let closeCount = await closeCounter.value
        XCTAssertEqual(closeCount, 1)
        do {
            _ = try await session?.ensureSurface(
                requestID: Data(repeating: 0x12, count: 16),
                key: "after-cancel",
                cwd: "/tmp",
                executable: "/bin/sh"
            )
            XCTFail("cancelled session must reject future ensure")
        } catch PeerSessionError.sessionClosed(reason: "request cancelled") {
            // Expected.
        }
        session = nil
        for _ in 0..<100 where weakSession != nil { await Task.yield() }
        XCTAssertNil(weakSession, "closed read pump must not retain PeerSession")
    }

    func testCancellationBeforeRegistrationDoesNotWriteOrLeak() async throws {
        let gate = TestGate()
        let transport = BlockingTestTransport()
        let session = PeerSession(
            read: { try await transport.read() },
            write: { try await transport.write($0) },
            close: { await transport.close() }
        )
        let request = Task {
            await gate.wait()
            return try await session.ensureSurface(
                requestID: Data(repeating: 0x13, count: 16),
                key: "cancel-before",
                cwd: "/tmp",
                executable: "/bin/sh"
            )
        }
        request.cancel()
        await gate.open()
        do {
            _ = try await request.value
            XCTFail("pre-cancelled ensure must throw")
        } catch is CancellationError {
            // Expected.
        }
        for _ in 0..<100 where await transport.closeCount == 0 { await Task.yield() }
        let writeStarted = await transport.writeStarted
        let closeCount = await transport.closeCount
        XCTAssertFalse(writeStarted)
        XCTAssertEqual(closeCount, 1)
    }

    func testCancellationDuringSuspendedWriteClosesTransport() async throws {
        let transport = BlockingTestTransport()
        let session = PeerSession(
            read: { try await transport.read() },
            write: { try await transport.write($0) },
            close: { await transport.close() }
        )
        let request = Task {
            try await session.ensureSurface(
                requestID: Data(repeating: 0x14, count: 16),
                key: "cancel-write",
                cwd: "/tmp",
                executable: "/bin/sh"
            )
        }
        await transport.waitForWriteStart()
        request.cancel()
        do {
            _ = try await request.value
            XCTFail("cancelled blocked write must throw")
        } catch is CancellationError {
            // Expected.
        }
        let closeCount = await transport.closeCount
        XCTAssertEqual(closeCount, 1)
    }

    func testCancelledSuspendedWriteClosesSiblingEnsure() async throws {
        let transport = BlockingTestTransport()
        let session = PeerSession(
            read: { try await transport.read() },
            write: { try await transport.write($0) },
            close: { await transport.close() }
        )
        let first = Task {
            try await session.ensureSurface(
                requestID: Data(repeating: 0x15, count: 16),
                key: "first-write",
                cwd: "/tmp",
                executable: "/bin/sh"
            )
        }
        await transport.waitForWriteCount(1)
        let second = Task {
            try await session.ensureSurface(
                requestID: Data(repeating: 0x16, count: 16),
                key: "second-write",
                cwd: "/tmp",
                executable: "/bin/sh"
            )
        }
        await transport.waitForWriteCount(2)
        first.cancel()

        do {
            _ = try await first.value
            XCTFail("cancelled write must throw")
        } catch is CancellationError {
            // Expected.
        }
        do {
            _ = try await second.value
            XCTFail("sibling must terminate when shared transport closes")
        } catch BlockingTestTransport.TransportError.closed {
            // Expected: close unblocked the suspended write directly.
        } catch PeerSessionError.sessionClosed {
            // Also valid if terminal teardown reaches its waiter first.
        }
        let closeCount = await transport.closeCount
        XCTAssertEqual(closeCount, 1)
    }

    func testDirectRPCOverlapWithEnsureIsRejectedBeforeSend() async throws {
        let transport = MockTransport()
        let host = EnsureMockHost(transport: transport)
        let session = PeerSession(
            read: { await transport.clientRead() },
            write: { await transport.clientWrite($0) }
        )
        let requestID = Data(repeating: 0x17, count: 16)
        let ensure = Task {
            try await session.ensureSurface(
                requestID: requestID,
                key: "overlap",
                cwd: "/tmp",
                executable: "/bin/sh"
            )
        }
        _ = try await host.readRequest()

        do {
            _ = try await session.listSurfaces()
            XCTFail("direct response RPC must reject overlap with inbound pump")
        } catch PeerSessionError.concurrentReceiveOperation {
            // Rejected before ListSurfaces is written.
        }
        try await host.sendResponse(requestID: requestID, surfaceByte: 0x17)
        let outcome = try await ensure.value
        XCTAssertEqual(outcome.requestID, requestID)
    }

    func testNonEnsureFrameRemainsAvailableDuringEnsure() async throws {
        let transport = MockTransport()
        let host = EnsureMockHost(transport: transport)
        let session = PeerSession(
            read: { await transport.clientRead() },
            write: { await transport.clientWrite($0) }
        )
        let requestID = Data(repeating: 0x18, count: 16)
        let request = Task {
            try await session.ensureSurface(
                requestID: requestID, key: "buffer", cwd: "/tmp", executable: "/bin/sh"
            )
        }
        _ = try await host.readRequest()

        var pty = Termmesh_Peer_V1_PtyData()
        pty.surfaceID = Data(repeating: 0x19, count: 16)
        pty.byteSeq = 7
        pty.payload = Data("kept".utf8)
        var envelope = Termmesh_Peer_V1_Envelope()
        envelope.seq = 1
        envelope.ptyData = pty
        await transport.serverWrite(try encodeFrame(envelope))
        try await host.sendResponse(requestID: requestID, surfaceByte: 0x1A)

        _ = try await request.value
        let incoming = try await session.receiveNextMessage()
        guard case .ptyData(let surfaceID, let byteSeq, let payload, _, _) = incoming else {
            XCTFail("PTY frame must remain available; ensure response must not surface as .other")
            return
        }
        XCTAssertEqual(surfaceID, pty.surfaceID)
        XCTAssertEqual(byteSeq, 7)
        XCTAssertEqual(payload, Data("kept".utf8))
    }

    /// The PTY grid a host tags on its output reaches the caller as sent. An
    /// older host never sets the fields, and they arrive as 0: "not reported".
    func testPtyAndSnapshotGridsReachTheCaller() async throws {
        let transport = MockTransport()
        let session = PeerSession(
            read: { await transport.clientRead() },
            write: { await transport.clientWrite($0) }
        )
        let surface = Data(repeating: 0x41, count: 16)

        var tagged = Termmesh_Peer_V1_PtyData()
        tagged.surfaceID = surface
        tagged.byteSeq = 1
        tagged.payload = Data("a".utf8)
        tagged.ptyCols = 181
        tagged.ptyRows = 60
        var untagged = Termmesh_Peer_V1_PtyData()
        untagged.surfaceID = surface
        untagged.byteSeq = 2
        untagged.payload = Data("b".utf8)
        var snapshot = Termmesh_Peer_V1_GridSnapshot()
        snapshot.surfaceID = surface
        snapshot.byteSeq = 3
        snapshot.cols = 120
        snapshot.rows = 40

        var envelopes = [Termmesh_Peer_V1_Envelope](repeating: .init(), count: 3)
        envelopes[0].ptyData = tagged
        envelopes[1].ptyData = untagged
        envelopes[2].gridSnapshot = snapshot
        for (index, var envelope) in envelopes.enumerated() {
            envelope.seq = UInt64(index + 1)
            await transport.serverWrite(try encodeFrame(envelope))
        }

        guard case .ptyData(_, 1, _, let cols, let rows) = try await session.receiveNextMessage() else {
            return XCTFail("expected the tagged PtyData")
        }
        XCTAssertEqual([cols, rows], [181, 60])
        guard case .ptyData(_, 2, _, let oldCols, let oldRows) = try await session.receiveNextMessage() else {
            return XCTFail("expected the untagged PtyData")
        }
        XCTAssertEqual([oldCols, oldRows], [0, 0])
        guard case .gridSnapshot(_, 3, _, _, let snapCols, let snapRows) = try await session.receiveNextMessage() else {
            return XCTFail("expected the GridSnapshot")
        }
        XCTAssertEqual([snapCols, snapRows], [120, 40])
    }

    /// A mirror's loop reads the shared session; a pane's surface call on it
    /// still gets its own answer, matched by seq, and the loop sees no answer.
    func testSurfaceCallsAreAnsweredBesideAnotherReader() async throws {
        let transport = MockTransport()
        let host = SurfaceCallMockHost(transport: transport)
        let hostTask = Task { try await host.run(calls: 2) }
        let session = PeerSession(
            read: { await transport.clientRead() },
            write: { await transport.clientWrite($0) },
            close: { await transport.closeClientRead() }
        )
        _ = try await session.handshake()
        let mirrorLoop = Task { try await session.receiveNextMessage() }

        async let first = session.surfaceCall(
            method: "surface.claude_background", paramsJSON: #"{"n":1}"#,
            requiring: PeerCapability.surfaceBackgroundV1
        )
        async let second = session.surfaceCall(
            method: "surface.claude_background", paramsJSON: #"{"n":2}"#,
            requiring: PeerCapability.surfaceBackgroundV1
        )
        let answers = try await [first.resultJson, second.resultJson]
        XCTAssertEqual(answers, [#"{"n":1}"#, #"{"n":2}"#])
        guard case .ptyData = try await mirrorLoop.value else {
            return XCTFail("the other reader gets the PtyData, not an answer")
        }
        try await hostTask.value
    }

    /// Many calls at once, each answered before its send returns: every
    /// caller gets its own answer, none waits for the timeout.
    func testManyConcurrentSurfaceCallsAnsweredDuringTheirSendAllComplete() async throws {
        let host = EagerSurfaceHost()
        let session = PeerSession(
            read: { await host.clientRead() },
            write: { try await host.clientWrite($0) }
        )
        _ = try await session.handshake()
        // An unanswered call keeps the inbound pump reading, so the answers
        // below land while their sends are still in flight.
        let hold = Task {
            try await session.surfaceCall(
                method: "surface.hold", paramsJSON: "{}",
                requiring: PeerCapability.surfaceBackgroundV1, timeoutSeconds: 3
            )
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let calls = 200
        let started = Date()
        let answers = try await withThrowingTaskGroup(of: (Int, String).self) { group in
            for index in 0..<calls {
                group.addTask {
                    let response = try await session.surfaceCall(
                        method: "surface.claude_background", paramsJSON: "{\"n\":\(index)}",
                        requiring: PeerCapability.surfaceBackgroundV1, timeoutSeconds: 5
                    )
                    return (index, response.resultJson)
                }
            }
            var collected: [Int: String] = [:]
            for try await (index, json) in group { collected[index] = json }
            return collected
        }
        XCTAssertEqual(answers.count, calls)
        for index in 0..<calls {
            XCTAssertEqual(answers[index], "{\"n\":\(index)}")
        }
        let answered = await host.answered
        XCTAssertEqual(answered, calls)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5, "a call waited for its timeout")
        do {
            _ = try await hold.value
            XCTFail("the held call has no answer")
        } catch PeerSessionError.rpcTimedOut {}
    }

    /// A host answering calls never made, while a send is stalled, must not
    /// grow the early-answer buffer past the sends in flight.
    func testAnswersToCallsNeverMadeDoNotPileUpDuringAStalledSend() async throws {
        let host = EagerSurfaceHost()
        let session = PeerSession(
            read: { await host.clientRead() },
            write: { try await host.clientWrite($0) }
        )
        _ = try await session.handshake()
        // An unanswered call keeps the inbound pump reading during the send.
        let hold = Task {
            try await session.surfaceCall(
                method: "surface.hold", paramsJSON: "{}",
                requiring: PeerCapability.surfaceBackgroundV1, timeoutSeconds: 2
            )
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let call = Task {
            try await session.surfaceCall(
                method: "surface.flood", paramsJSON: "{\"n\":1}",
                requiring: PeerCapability.surfaceBackgroundV1, timeoutSeconds: 5
            )
        }
        var peak = 0
        let deadline = Date().addingTimeInterval(0.25)
        while Date() < deadline {
            peak = max(peak, await session.unclaimedSurfaceAnswerCount)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let response = try await call.value
        XCTAssertEqual(response.resultJson, "{\"n\":1}")
        XCTAssertLessThanOrEqual(peak, 1)
        let left = await session.unclaimedSurfaceAnswerCount
        XCTAssertEqual(left, 0)
        hold.cancel()
        _ = try? await hold.value
    }

    /// A write that fails after the host already answered leaves no answer
    /// behind for a caller that is gone.
    func testAnswerToASendThatFailedIsNotKept() async throws {
        let host = EagerSurfaceHost()
        let session = PeerSession(
            read: { await host.clientRead() },
            write: { try await host.clientWrite($0) }
        )
        _ = try await session.handshake()
        let hold = Task {
            try await session.surfaceCall(
                method: "surface.hold", paramsJSON: "{}",
                requiring: PeerCapability.surfaceBackgroundV1, timeoutSeconds: 2
            )
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        do {
            _ = try await session.surfaceCall(
                method: "surface.fail_after_answer", paramsJSON: "{}",
                requiring: PeerCapability.surfaceBackgroundV1, timeoutSeconds: 2
            )
            XCTFail("the write failed")
        } catch is EagerSurfaceHostWriteFailed {}
        let left = await session.unclaimedSurfaceAnswerCount
        XCTAssertEqual(left, 0)
        hold.cancel()
        _ = try? await hold.value
    }

    func testSurfaceCallTimesOutWhenTheHostDoesNotAnswer() async throws {
        let transport = MockTransport()
        let host = SurfaceCallMockHost(transport: transport, answers: false)
        let hostTask = Task { try await host.run(calls: 1) }
        let session = PeerSession(
            read: { await transport.clientRead() },
            write: { await transport.clientWrite($0) },
            close: { await transport.closeClientRead() }
        )
        _ = try await session.handshake()
        do {
            _ = try await session.surfaceCall(
                method: "surface.claude_background", paramsJSON: "{}",
                requiring: PeerCapability.surfaceBackgroundV1, timeoutSeconds: 0.2
            )
            XCTFail("an unanswered call must time out")
        } catch PeerSessionError.rpcTimedOut(let operation) {
            XCTAssertEqual(operation, "surface.claude_background")
        }
        try await hostTask.value
    }

    func testDemuxDeliversThePtyGridWithTheChunk() async {
        let demux = PeerSessionDemux()
        let surface = Data(repeating: 0x42, count: 16)
        let stream = await demux.register(surfaceID: surface)
        await demux.route(surfaceID: surface, byteSeq: 9, payload: Data("x".utf8), ptyCols: 181, ptyRows: 60)
        await demux.deregister(surfaceID: surface)

        var iterator = stream.makeAsyncIterator()
        let chunk = await iterator.next()
        XCTAssertEqual(chunk?.byteSeq, 9)
        XCTAssertEqual(chunk.map { [$0.ptyCols, $0.ptyRows] }, [181, 60])
    }

    func testTerminateResponseIsDemuxedWhileInboundPumpOwnsReads() async throws {
        let sockPath = "/tmp/tm-peer-terminate-demux-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockPath) }
        let server = PeerServer(
            socketPath: sockPath,
            provider: StaticSurfaceProvider(surfaces: [])
        )
        try await server.start()
        defer { Task { await server.stop() } }
        let transport = try await UnixSocketTransport.connect(socketPath: sockPath)
        let session = PeerSession(transport: transport)
        _ = try await session.handshake()
        await session.startHeartbeat(intervalSeconds: 10, deadAfterSeconds: 30) {}

        let result = try await session.requestTerminateSurface(
            requestID: Data(repeating: 0x23, count: 16),
            surfaceID: Data(repeating: 0x24, count: 16)
        )
        XCTAssertEqual(result, .notFound)
        do {
            _ = try await session.ensureSurface(
                requestID: Data(repeating: 0x23, count: 16),
                key: "cross-type", cwd: "/tmp", executable: "/usr/bin/true"
            )
            XCTFail("terminate request id must not be reusable by ensure")
        } catch PeerSessionError.duplicateEnsureRequestID {}

        let ensureID = Data(repeating: 0x2A, count: 16)
        let rejectedEnsure = try await session.ensureSurface(
            requestID: ensureID,
            key: "unsupported", cwd: "/tmp", executable: "/usr/bin/true"
        )
        XCTAssertEqual(rejectedEnsure.result, .failed)
        do {
            _ = try await session.requestTerminateSurface(
                requestID: ensureID,
                surfaceID: Data(repeating: 0x2B, count: 16)
            )
            XCTFail("ensure request id must not be reusable by terminate")
        } catch PeerSessionError.duplicateEnsureRequestID {}
        let second = try await session.requestTerminateSurface(
            requestID: Data(repeating: 0x25, count: 16),
            surfaceID: Data(repeating: 0x26, count: 16)
        )
        XCTAssertEqual(second, .notFound, "borrowed demux must work for every sweep target")
        await session.stopHeartbeat()
        await session.close(reason: "terminate demux test done")
    }

    func testTerminateValidationRejectsMismatchedSurfaceForDirectAndPumpedPaths() {
        var response = Termmesh_Peer_V1_TerminateSurfaceResponse()
        response.requestID = Data(repeating: 0x27, count: 16)
        response.surfaceID = Data(repeating: 0x28, count: 16)
        response.result = .notFound
        XCTAssertEqual(
            PeerSessionDemux.terminateResponseValidationError(
                response, expectedSurfaceID: Data(repeating: 0x29, count: 16)
            ),
            "surface_id does not echo the terminate request"
        )
    }

    func testMalformedResponseClassDoesNotEraseOppositeDemuxWaiter() async throws {
        let demux = PeerSessionDemux()
        let ensureID = Data(repeating: 0x31, count: 16)
        let terminateID = Data(repeating: 0x32, count: 16)
        _ = try await demux.registerEnsure(requestID: ensureID)
        _ = try await demux.registerTerminate(
            requestID: terminateID,
            expectedSurfaceID: Data(repeating: 0x33, count: 16)
        )

        var wrongType = Termmesh_Peer_V1_EnsureSurfaceResponse()
        wrongType.requestID = terminateID
        wrongType.result = .failed
        var error = Termmesh_Peer_V1_EnsureSurfaceError()
        error.code = .invalidRequest
        wrongType.error = error
        await demux.routeEnsureResponse(wrongType)

        let ensureCount = await demux.pendingEnsureCount
        let terminateCount = await demux.pendingTerminateCount
        XCTAssertEqual(ensureCount, 1)
        XCTAssertEqual(terminateCount, 1)
        await demux.failAllEnsures(error: CancellationError())
        await demux.failAllTerminates(error: CancellationError())
    }

    func testCancellingPumpedTerminateClosesBlockedReader() async throws {
        let transport = MockTransport()
        let entered = TestGate()
        let release = TestGate()
        let host = SilentTerminateHost(
            transport: transport, entered: entered, release: release
        )
        let hostTask = Task { try await host.run() }
        let session = PeerSession(
            read: { await transport.clientRead() },
            write: { await transport.clientWrite($0) },
            close: { await transport.closeClientRead() }
        )
        _ = try await session.handshake()
        await session.startHeartbeat(intervalSeconds: 10, deadAfterSeconds: 30) {}
        let request = Task {
            try await session.requestTerminateSurface(
                requestID: Data(repeating: 0x34, count: 16),
                surfaceID: Data(repeating: 0x35, count: 16)
            )
        }
        await entered.wait()
        request.cancel()
        do {
            _ = try await request.value
            XCTFail("cancelled terminate must not return success")
        } catch is CancellationError {}

        do {
            _ = try await session.listWorkspaces()
            XCTFail("cancelled pumped RPC must close the blocked single reader")
        } catch {
            XCTAssertTrue(
                String(describing: error).contains("cancelled")
                    || String(describing: error).contains("closed")
            )
        }
        await release.open()
        try await hostTask.value
    }

    func testSendFailureRemovesPendingWaiter() async throws {
        let requestID = Data(repeating: 0x1B, count: 16)
        let session = PeerSession(
            read: { Data() },
            write: { _ in throw TestWriteError.rejected }
        )

        for _ in 0..<2 {
            do {
                _ = try await session.ensureSurface(
                    requestID: requestID, key: "send-fail", cwd: "/tmp", executable: "/bin/sh"
                )
                XCTFail("send failure must be returned")
            } catch TestWriteError.rejected {
                // A second use of the same id reaches write again instead of
                // seeing a leaked local waiter/duplicate-id error.
            }
        }
    }

    func testSessionEofFailsPendingEnsureAndFutureCalls() async throws {
        let transport = MockTransport()
        let host = EnsureMockHost(transport: transport)
        let session = PeerSession(
            read: { await transport.clientRead() },
            write: { await transport.clientWrite($0) }
        )
        let request = Task {
            try await session.ensureSurface(
                requestID: Data(repeating: 0x1C, count: 16),
                key: "eof",
                cwd: "/tmp",
                executable: "/bin/sh"
            )
        }
        _ = try await host.readRequest()
        await transport.serverWrite(Data())

        do {
            _ = try await request.value
            XCTFail("EOF must fail pending ensure")
        } catch PeerSessionError.unexpectedEof {
            // Expected.
        }
        do {
            _ = try await session.ensureSurface(
                requestID: Data(repeating: 0x1D, count: 16),
                key: "after-eof",
                cwd: "/tmp",
                executable: "/bin/sh"
            )
            XCTFail("closed session must reject future ensure")
        } catch PeerSessionError.unexpectedEof {
            // Expected.
        }
    }

    func testInboundGoodbyeIsDeliveredThenSessionBecomesTerminal() async throws {
        let transport = MockTransport()
        let host = EnsureMockHost(transport: transport)
        let closeCounter = CloseCounter()
        let session = PeerSession(
            read: { await transport.clientRead() },
            write: { await transport.clientWrite($0) },
            close: {
                await closeCounter.increment()
                await transport.serverWrite(Data())
            }
        )
        let ensure = Task {
            try await session.ensureSurface(
                requestID: Data(repeating: 0x1E, count: 16),
                key: "goodbye",
                cwd: "/tmp",
                executable: "/bin/sh"
            )
        }
        _ = try await host.readRequest()
        let receive = Task { try await session.receiveNextMessage() }

        var goodbye = Termmesh_Peer_V1_Goodbye()
        goodbye.reason = "maintenance"
        var envelope = Termmesh_Peer_V1_Envelope()
        envelope.seq = 9
        envelope.goodbye = goodbye
        await transport.serverWrite(try encodeFrame(envelope))

        guard case .goodbye(let reason) = try await receive.value else {
            XCTFail("Goodbye must be delivered before terminal error")
            return
        }
        XCTAssertEqual(reason, "maintenance")
        do {
            _ = try await ensure.value
            XCTFail("Goodbye must fail pending ensure")
        } catch PeerSessionError.sessionClosed(reason: "maintenance") {
            // Expected.
        }
        do {
            _ = try await session.receiveNextMessage()
            XCTFail("future receive must fail after Goodbye")
        } catch PeerSessionError.sessionClosed(reason: "maintenance") {
            // Expected.
        }
        do {
            _ = try await session.ensureSurface(
                requestID: Data(repeating: 0x1F, count: 16),
                key: "after-goodbye",
                cwd: "/tmp",
                executable: "/bin/sh"
            )
            XCTFail("future ensure must fail after Goodbye")
        } catch PeerSessionError.sessionClosed(reason: "maintenance") {
            // Expected.
        }
        let closeCount = await closeCounter.value
        XCTAssertEqual(closeCount, 1)
    }

    func testDuplicateResponseResumesContinuationOnlyOnce() async throws {
        let demux = PeerSessionDemux()
        let requestID = Data(repeating: 0x21, count: 16)
        let stream = try await demux.registerEnsure(requestID: requestID)
        let waiter = Task {
            var iterator = stream.makeAsyncIterator()
            return try await iterator.next()
        }

        var response = validResponse(requestID: requestID)
        await demux.routeEnsureResponse(response)
        response.pid = 999
        await demux.routeEnsureResponse(response)

        let waiterValue = try await waiter.value
        let received = try XCTUnwrap(waiterValue)
        XCTAssertEqual(received.pid, 123)
        let pendingCount = await demux.pendingEnsureCount
        XCTAssertEqual(pendingCount, 0)
    }

    func testMalformedResponseFailsAllPendingWithoutLeak() async throws {
        let demux = PeerSessionDemux()
        let firstID = Data(repeating: 0x31, count: 16)
        let secondID = Data(repeating: 0x32, count: 16)
        let firstStream = try await demux.registerEnsure(requestID: firstID)
        let secondStream = try await demux.registerEnsure(requestID: secondID)
        let first = Task {
            var iterator = firstStream.makeAsyncIterator()
            return try await iterator.next()
        }
        let second = Task {
            var iterator = secondStream.makeAsyncIterator()
            return try await iterator.next()
        }

        var malformed = validResponse(requestID: Data())
        malformed.requestID = Data()
        await demux.routeEnsureResponse(malformed)

        for task in [first, second] {
            do {
                _ = try await task.value
                XCTFail("malformed response must fail pending ensure")
            } catch PeerSessionError.malformedEnsureResponse {
                // Expected.
            }
        }
        let pendingCount = await demux.pendingEnsureCount
        XCTAssertEqual(pendingCount, 0)
    }

    func testOversizedResponseFailsPendingRequest() async throws {
        let transport = MockTransport()
        let host = EnsureMockHost(transport: transport)
        let session = PeerSession(
            read: { await transport.clientRead() },
            write: { await transport.clientWrite($0) }
        )
        let requestID = Data(repeating: 0x41, count: 16)
        let request = Task {
            try await session.ensureSurface(
                requestID: requestID, key: "oversized", cwd: "/tmp", executable: "/bin/sh"
            )
        }
        _ = try await host.readRequest()

        var oversizedLength = (maxFrameBytes + 1).littleEndian
        let prefix = withUnsafeBytes(of: &oversizedLength) { Data($0) }
        await transport.serverWrite(prefix)

        do {
            _ = try await request.value
            XCTFail("oversized response must fail")
        } catch PeerSessionError.framing(.frameTooLarge(let size)) {
            XCTAssertEqual(size, maxFrameBytes + 1)
        }
    }

    func testMalformedKnownResponseFailsOnlyItsWaiter() async throws {
        let demux = PeerSessionDemux()
        let requestID = Data(repeating: 0x51, count: 16)
        let stream = try await demux.registerEnsure(requestID: requestID)
        let waiter = Task {
            var iterator = stream.makeAsyncIterator()
            return try await iterator.next()
        }

        var response = validResponse(requestID: requestID)
        response.surfaceID = Data()
        await demux.routeEnsureResponse(response)
        do {
            _ = try await waiter.value
            XCTFail("invalid successful response must fail")
        } catch PeerSessionError.malformedEnsureResponse(let reason) {
            XCTAssertEqual(reason, "surface_id must be 16 bytes")
        }
        let pendingCount = await demux.pendingEnsureCount
        XCTAssertEqual(pendingCount, 0)
    }

    private func validResponse(requestID: Data) -> Termmesh_Peer_V1_EnsureSurfaceResponse {
        var response = Termmesh_Peer_V1_EnsureSurfaceResponse()
        response.requestID = requestID
        response.result = .created
        response.surfaceID = Data(repeating: 0x61, count: 16)
        response.instanceID = Data(repeating: 0x62, count: 16)
        response.generation = 1
        response.pid = 123
        response.specHash = Data(repeating: 0x63, count: 32)
        return response
    }
}
