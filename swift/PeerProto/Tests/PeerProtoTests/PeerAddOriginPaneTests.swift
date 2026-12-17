import Foundation
import XCTest
@testable import PeerProto

/// `AddOriginPaneRequest` end to end through a real `PeerServer`: the host
/// advertises `pane.origin.add.v1` only when its provider can add panes, the
/// answer is matched by seq on a session another loop reads, and a slow add
/// does not hold up the connection.
final class PeerAddOriginPaneTests: XCTestCase {
    func testAnswerReachesTheCallerBesideAMirrorLoop() async throws {
        let provider = AddOriginPaneProvider(supports: true)
        let (server, session, sockPath, info) = try await connect(provider: provider)
        defer {
            try? FileManager.default.removeItem(atPath: sockPath)
            Task { await server.stop() }
        }
        XCTAssertTrue(info.hostCapabilities.has(PeerCapability.paneOriginAddV1))
        let mirrorLoop = Task { try await session.receiveNextMessage() }
        defer { mirrorLoop.cancel() }

        let response = try await session.addOriginPane(request(id: 1), timeoutSeconds: 5)
        XCTAssertEqual(response.requestID, Data(repeating: 1, count: 16))
        XCTAssertEqual(response.result, .added)
        XCTAssertEqual(response.surfaceID, Data(repeating: 0xAB, count: 16))
        let seen = await provider.requests
        XCTAssertEqual(seen.map(\.workspaceID), [Data(repeating: 0x11, count: 16)])
        XCTAssertEqual(seen.first?.origin.ownerSocket, "/tmp/owner.sock")
    }

    /// The first add waits until the second is answered. A server that ran
    /// adds on its read loop would never read the second and both would time
    /// out.
    func testSlowAddDoesNotHoldUpTheConnection() async throws {
        let provider = AddOriginPaneProvider(supports: true, holdFirst: true)
        let (server, session, sockPath, _) = try await connect(provider: provider)
        defer {
            try? FileManager.default.removeItem(atPath: sockPath)
            Task { await server.stop() }
        }
        async let first = session.addOriginPane(request(id: 1), timeoutSeconds: 5)
        try await Task.sleep(nanoseconds: 100_000_000)
        let second = try await session.addOriginPane(request(id: 2), timeoutSeconds: 3)
        XCTAssertEqual(second.requestID, Data(repeating: 2, count: 16))
        await provider.releaseFirst()
        let firstAnswer = try await first
        XCTAssertEqual(firstAnswer.requestID, Data(repeating: 1, count: 16))
    }

    /// A peer cannot keep more adds running than the limit: the next one is
    /// answered at once, and a finished add frees its place.
    func testAddsBeyondTheLimitAreAnsweredAtOnce() async throws {
        let provider = AddOriginPaneProvider(supports: true, holdAll: true)
        let (server, session, sockPath, _) = try await connect(provider: provider)
        defer {
            try? FileManager.default.removeItem(atPath: sockPath)
            Task { await server.stop() }
        }
        let limit = PeerServerSession.addOriginPaneLimit
        let held = (0..<limit).map { index in
            Task { try await session.addOriginPane(request(id: UInt8(index + 1)), timeoutSeconds: 10) }
        }
        let deadline = Date().addingTimeInterval(5)
        while await provider.requests.count < limit {
            if Date() > deadline { return XCTFail("the held adds never reached the provider") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let extra = try await session.addOriginPane(request(id: 0x50), timeoutSeconds: 3)
        XCTAssertEqual(extra.result, .unreachable)
        XCTAssertFalse(extra.cause.isEmpty)
        let reached = await provider.requests.count
        XCTAssertEqual(reached, limit, "the add over the limit must not reach the provider")

        await provider.releaseAll()
        for task in held {
            let answer = try await task.value
            XCTAssertEqual(answer.result, .added)
        }
        let after = try await session.addOriginPane(request(id: 0x51), timeoutSeconds: 3)
        XCTAssertEqual(after.result, .added)
    }

    /// A wait that cannot be converted to nanoseconds times out at once
    /// instead of trapping.
    func testUnboundedTimeoutFailsInsteadOfTrapping() async throws {
        let provider = AddOriginPaneProvider(supports: true, holdAll: true)
        let (server, session, sockPath, _) = try await connect(provider: provider)
        defer {
            try? FileManager.default.removeItem(atPath: sockPath)
            Task { await server.stop() }
        }
        for timeout in [TimeInterval.infinity, .nan] {
            do {
                _ = try await session.addOriginPane(request(id: 1), timeoutSeconds: timeout)
                XCTFail("a held add must time out")
            } catch PeerSessionError.rpcTimedOut {}
        }
        await provider.releaseAll()
    }

    func testHostWithoutTheCapabilityIsNeverAsked() async throws {
        let provider = AddOriginPaneProvider(supports: false)
        let (server, session, sockPath, info) = try await connect(provider: provider)
        defer {
            try? FileManager.default.removeItem(atPath: sockPath)
            Task { await server.stop() }
        }
        XCTAssertFalse(info.hostCapabilities.has(PeerCapability.paneOriginAddV1))
        do {
            _ = try await session.addOriginPane(request(id: 1), timeoutSeconds: 1)
            XCTFail("a host without pane.origin.add.v1 must not be asked")
        } catch PeerSessionError.capabilityNotNegotiated(let capability) {
            XCTAssertEqual(capability, PeerCapability.paneOriginAddV1)
        }
        let seen = await provider.requests
        XCTAssertTrue(seen.isEmpty)
    }

    func testCapabilityIsHostOnly() {
        XCTAssertFalse(PeerCapability.supported.contains(PeerCapability.paneOriginAddV1))
    }

    private func request(id: UInt8) -> Termmesh_Peer_V1_AddOriginPaneRequest {
        var origin = Termmesh_Peer_V1_PaneOrigin()
        origin.machineKey = Data(repeating: 0x22, count: 32)
        origin.surfaceID = Data(repeating: 0x33, count: 16)
        origin.ownerSocket = "/tmp/owner.sock"
        var request = Termmesh_Peer_V1_AddOriginPaneRequest()
        request.workspaceID = Data(repeating: 0x11, count: 16)
        request.orientation = "horizontal"
        request.origin = origin
        request.requestID = Data(repeating: id, count: 16)
        return request
    }

    private func connect(
        provider: AddOriginPaneProvider
    ) async throws -> (PeerServer, PeerSession, String, PeerSessionInfo) {
        let sockPath = "/tmp/tm-peer-add-origin-\(UUID().uuidString.prefix(8)).sock"
        let server = PeerServer(socketPath: sockPath, provider: provider)
        try await server.start()
        let deadline = Date().addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: sockPath) {
            if Date() > deadline { throw XCTSkip("no socket") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let transport = try await UnixSocketTransport.connect(socketPath: sockPath)
        let session = PeerSession(
            read: { try await transport.read() },
            write: { try await transport.write($0) },
            close: { await transport.close() }
        )
        let info = try await session.handshake()
        return (server, session, sockPath, info)
    }
}

private actor AddOriginPaneProvider: PeerSurfaceProvider {
    private let supports: Bool
    private var holdFirst: Bool
    private var holdAll: Bool
    private var gates: [CheckedContinuation<Void, Never>] = []
    private var firstGate: CheckedContinuation<Void, Never>?
    private var firstReleased = false
    private(set) var requests: [Termmesh_Peer_V1_AddOriginPaneRequest] = []

    init(supports: Bool, holdFirst: Bool = false, holdAll: Bool = false) {
        self.supports = supports
        self.holdFirst = holdFirst
        self.holdAll = holdAll
    }

    func listSurfaces() async -> [Termmesh_Peer_V1_SurfaceInfo] { [] }

    func attach(
        surfaceID: Data,
        clientCols: UInt32,
        clientRows: UInt32,
        resumeFromSeq: UInt64
    ) async -> PeerSurfaceAttachment? { nil }

    func supportsAddOriginPane() async -> Bool { supports }

    func addOriginPane(
        _ request: Termmesh_Peer_V1_AddOriginPaneRequest
    ) async -> Termmesh_Peer_V1_AddOriginPaneResponse {
        requests.append(request)
        if holdAll {
            await withCheckedContinuation { gates.append($0) }
        }
        if holdFirst {
            holdFirst = false
            if !firstReleased {
                await withCheckedContinuation { firstGate = $0 }
            }
        }
        var response = Termmesh_Peer_V1_AddOriginPaneResponse()
        response.requestID = request.requestID
        response.result = .added
        response.surfaceID = Data(repeating: 0xAB, count: 16)
        return response
    }

    func releaseAll() {
        holdAll = false
        gates.forEach { $0.resume() }
        gates.removeAll()
    }

    func releaseFirst() {
        firstReleased = true
        firstGate?.resume()
        firstGate = nil
    }
}
