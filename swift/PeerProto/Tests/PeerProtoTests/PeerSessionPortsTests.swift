import XCTest
@testable import PeerProto

actor PortsMockHost {
    let transport: MockTransport
    let capabilities: [String]
    var pendingInbound = Data()
    var seq: UInt64 = 0
    private(set) var received: [Termmesh_Peer_V1_Envelope] = []

    init(transport: MockTransport, capabilities: [String]) {
        self.transport = transport
        self.capabilities = capabilities
    }

    func handshake() async throws {
        _ = try await readFrame()
        var hostHello = Termmesh_Peer_V1_Hello()
        hostHello.protocolVersion = "1.0.0"
        hostHello.displayName = "mock-host"
        hostHello.peerID = Data(count: 16)
        hostHello.appVersion = "test"
        hostHello.capabilities = capabilities
        try await send { $0.hello = hostHello }
        var challenge = Termmesh_Peer_V1_AuthChallenge()
        challenge.nonce = Data(count: 32)
        challenge.supportedMethods = ["ssh-passthrough"]
        try await send { $0.authChallenge = challenge }
        _ = try await readFrame()
        var result = Termmesh_Peer_V1_AuthResult()
        result.accepted = true
        result.sessionID = Data(count: 16)
        try await send { $0.authResult = result }
    }

    func recordNext() async throws -> Termmesh_Peer_V1_Envelope {
        let env = try await readFrame()
        received.append(env)
        return env
    }

    func send(configure: (inout Termmesh_Peer_V1_Envelope) -> Void) async throws {
        var env = Termmesh_Peer_V1_Envelope()
        seq += 1
        env.seq = seq
        configure(&env)
        await transport.serverWrite(try encodeFrame(env))
    }

    private func readFrame() async throws -> Termmesh_Peer_V1_Envelope {
        while true {
            if let env = try decodeFrame(from: &pendingInbound) { return env }
            let chunk = await transport.serverRead()
            if chunk.isEmpty { throw PeerSessionError.unexpectedEof }
            pendingInbound.append(chunk)
        }
    }
}

final class PeerSessionPortsTests: XCTestCase {
    private func connectedSession(
        capabilities: [String]
    ) async throws -> (PeerSession, PortsMockHost, MockTransport) {
        let transport = MockTransport()
        let host = PortsMockHost(transport: transport, capabilities: capabilities)
        let hostTask = Task { try await host.handshake() }
        let session = PeerSession(
            read: { await transport.clientRead() },
            write: { await transport.clientWrite($0) }
        )
        _ = try await session.handshake()
        try await hostTask.value
        return (session, host, transport)
    }

    func testAbandonedPortsObservationReleasesItsRequestID() async throws {
        let (session, host, _) = try await connectedSession(capabilities: [PeerCapability.portsObserveV1])
        let requestID = Data(repeating: 0x51, count: 16)
        let workspaceID = Data(repeating: 0x52, count: 16)
        let surfaceID = Data(repeating: 0x53, count: 16)

        let updates = try await session.observePorts(
            requestID: requestID, workspaceID: workspaceID, surfaceID: surfaceID
        )
        let request = try await host.recordNext()
        guard case .portsObserveRequest = request.payload else {
            return XCTFail("expected a PortsObserveRequest, got \(String(describing: request.payload))")
        }
        let consumer = Task {
            for await _ in updates {}
        }
        try await Task.sleep(for: .milliseconds(50))
        consumer.cancel()
        _ = await consumer.value

        var reobserved = false
        for _ in 0..<50 {
            do {
                _ = try await session.observePorts(
                    requestID: requestID, workspaceID: workspaceID, surfaceID: surfaceID
                )
                reobserved = true
                break
            } catch PeerSessionError.duplicateEnsureRequestID {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        XCTAssertTrue(reobserved, "a consumer that stopped iterating must release the observation's request id")
        await session.close()
    }

    func testServeRefusesToStartWhileADirectResponseRPCOwnsTheReader() async throws {
        let (session, host, transport) = try await connectedSession(capabilities: [PeerCapability.portsServeV1])
        let listing = Task { try await session.listWorkspaces(timeoutSeconds: 5) }
        let listRequest = try await host.recordNext()
        guard case .listWorkspaces = listRequest.payload else {
            return XCTFail("expected ListWorkspaces, got \(String(describing: listRequest.payload))")
        }
        let framesBeforeServe = await transport.writtenFrameCount()

        do {
            _ = try await session.servePort(
                endpointID: Data(repeating: 0x61, count: 16),
                ownerGeneration: Data([0x01]),
                revision: 1,
                idempotencyKey: Data(repeating: 0x62, count: 16),
                confirm: true,
                timeoutSeconds: 0.5
            )
            XCTFail("servePort must not start while a direct-response RPC is reading")
        } catch PeerSessionError.concurrentReceiveOperation {
        }
        let framesAfterServe = await transport.writtenFrameCount()
        XCTAssertEqual(framesAfterServe, framesBeforeServe, "a refused serve must not reach the wire")

        try await host.send { $0.workspaceList = Termmesh_Peer_V1_WorkspaceList() }
        _ = try await listing.value
        await session.close()
    }

    func testCancellingAnUnrelatedReceiveKeepsAnInFlightServeAlive() async throws {
        let (session, host, _) = try await connectedSession(capabilities: [PeerCapability.portsServeV1])
        let serving = Task {
            try await session.servePort(
                endpointID: Data(repeating: 0x71, count: 16),
                ownerGeneration: Data([0x01]),
                revision: 1,
                idempotencyKey: Data(repeating: 0x72, count: 16),
                confirm: true,
                timeoutSeconds: 5
            )
        }
        let serveRequest = try await host.recordNext()
        guard case .portsServeRequest(let request) = serveRequest.payload else {
            return XCTFail("expected PortsServeRequest, got \(String(describing: serveRequest.payload))")
        }

        let receiving = Task { try await session.receiveNextMessage() }
        try await Task.sleep(for: .milliseconds(50))
        receiving.cancel()
        _ = try? await receiving.value
        try await Task.sleep(for: .milliseconds(50))

        var response = Termmesh_Peer_V1_PortsServeResponse()
        response.requestID = request.requestID
        response.ok = true
        try await host.send { $0.portsServeResponse = response }
        let served = try await serving.value
        XCTAssertTrue(served.ok, "cancelling an unrelated receive must not tear down an in-flight serve")
        await session.close()
    }
    func testDirectResponseRPCSkipsALatePushForAnAbandonedObservation() async throws {
        let (session, host, _) = try await connectedSession(capabilities: [PeerCapability.portsObserveV1])
        let requestID = Data(repeating: 0x81, count: 16)
        let updates = try await session.observePorts(
            requestID: requestID,
            workspaceID: Data(repeating: 0x82, count: 16),
            surfaceID: Data(repeating: 0x83, count: 16)
        )
        _ = try await host.recordNext()
        let consumer = Task { for await _ in updates {} }
        try await Task.sleep(for: .milliseconds(50))
        consumer.cancel()
        _ = await consumer.value
        try await Task.sleep(for: .milliseconds(50))

        var push = Termmesh_Peer_V1_PortsObserveResponse()
        push.requestID = requestID
        push.revision = 1
        try await host.send { $0.portsObserveResponse = push }
        try await Task.sleep(for: .milliseconds(100))
        push.revision = 2
        try await host.send { $0.portsObserveResponse = push }

        let listing = Task { try await session.listWorkspaces(timeoutSeconds: 5) }
        let listRequest = try await host.recordNext()
        guard case .listWorkspaces = listRequest.payload else {
            return XCTFail("expected ListWorkspaces, got \(String(describing: listRequest.payload))")
        }
        try await host.send { $0.workspaceList = Termmesh_Peer_V1_WorkspaceList() }
        _ = try await listing.value
        await session.close()
    }
}
