import XCTest
@testable import PeerProto

/// A surface whose stream yields `chunks` and then finishes, as a closed
/// panel's tap hub does.
private actor ExitingSurfaceProvider: PeerSurfaceProvider {
    let surfaceID = Data(repeating: 0xE7, count: 16)
    private let chunks: [Data]
    private let exit: PeerSurfaceExit?
    private var produced = 0
    private var seq: UInt64 = 0

    init(chunks: [Data], exit: PeerSurfaceExit?) {
        self.chunks = chunks
        self.exit = exit
    }

    func listSurfaces() async -> [Termmesh_Peer_V1_SurfaceInfo] {
        var surface = Termmesh_Peer_V1_SurfaceInfo()
        surface.surfaceID = surfaceID
        surface.cols = 80
        surface.rows = 24
        surface.attachable = true
        return [surface]
    }

    func attach(surfaceID: Data, clientCols: UInt32, clientRows: UInt32,
                resumeFromSeq: UInt64) async -> PeerSurfaceAttachment? {
        guard surfaceID == self.surfaceID else { return nil }
        let exit = self.exit
        return PeerSurfaceAttachment(
            byteStream: AsyncStream(unfolding: { await self.nextChunk() }),
            input: { _ in },
            exitStatus: { exit }
        )
    }

    private func nextChunk() -> PtyTapChunk? {
        guard produced < chunks.count else { return nil }
        let chunk = PtyTapChunk(bytes: chunks[produced], seq: seq)
        seq += UInt64(chunks[produced].count)
        produced += 1
        return chunk
    }
}

private actor WatchdogFlag {
    private(set) var fired = false
    func fire() { fired = true }
}

final class PeerServerSurfaceExitTests: XCTestCase {
    private struct Observed {
        var output = Data()
        var outputBeforeExit: Data?
        var exit: PeerSurfaceExit?
    }

    private static let finalOutput = Data("last-line-before-exit\r\n".utf8)
    private static let chunks = [Data("first\r\n".utf8), finalOutput]

    /// Attaches with `capabilities` and reads until the host closes the
    /// connection, recording the PtyData that arrived before any SurfaceExited.
    private func observe(
        provider: ExitingSurfaceProvider, capabilities: [String]
    ) async throws -> Observed {
        let sockPath = "/tmp/tm-peer-swift-exit-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockPath) }
        let server = PeerServer(socketPath: sockPath, provider: provider)
        try await server.start()
        defer { Task { await server.stop() } }
        let deadline = Date().addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: sockPath) {
            if Date() > deadline { throw XCTSkip("no socket") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let transport = try await UnixSocketTransport.connect(socketPath: sockPath)
        let session = PeerSession(
            read: { try await transport.read() },
            write: { try await transport.write($0) }
        )
        _ = try await session.handshake(options: PeerSessionOptions(capabilities: capabilities))
        _ = try await session.attachSurface(
            id: provider.surfaceID, mode: .coWrite, cols: 80, rows: 24
        )
        // Bounds a host that never closes. The host must close on its own: an
        // end forced here would let every test pass with nothing received.
        let flag = WatchdogFlag()
        let watchdog = Task {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            await flag.fire()
            await transport.close()
        }
        defer { watchdog.cancel() }

        var observed = Observed()
        while true {
            let message: PeerIncomingMessage
            do {
                message = try await session.receiveNextMessage()
            } catch {
                let forced = await flag.fired
                XCTAssertFalse(forced, "the host never closed the connection")
                return observed
            }
            switch message {
            case .ptyData(_, _, let payload, _, _):
                XCTAssertNil(observed.exit, "PtyData after SurfaceExited")
                observed.output.append(payload)
            case .surfaceExited(let id, let code, let signal, let reason):
                XCTAssertEqual(id, provider.surfaceID)
                observed.outputBeforeExit = observed.output
                observed.exit = PeerSurfaceExit(exitCode: code, signal: signal, reason: reason)
            default:
                continue
            }
        }
    }

    func testSurfaceExitedFollowsTheFinalOutput() async throws {
        let exit = PeerSurfaceExit(exitCode: 7, signal: 0, reason: "exited")
        let provider = ExitingSurfaceProvider(chunks: Self.chunks, exit: exit)

        let observed = try await observe(provider: provider, capabilities: PeerCapability.supported)

        XCTAssertEqual(observed.exit, exit)
        let before = try XCTUnwrap(observed.outputBeforeExit)
        XCTAssertTrue(before.ends(with: Self.finalOutput), "the final output must arrive before the exit")
        XCTAssertEqual(observed.output, before)
    }

    func testClientWithoutSurfaceExitCapabilityGetsOnlyTheOutput() async throws {
        let exit = PeerSurfaceExit(exitCode: 7, signal: 0, reason: "exited")
        let provider = ExitingSurfaceProvider(chunks: Self.chunks, exit: exit)
        let capabilities = PeerCapability.supported.filter { $0 != PeerCapability.surfaceExitV1 }

        let observed = try await observe(provider: provider, capabilities: capabilities)

        XCTAssertNil(observed.exit)
        XCTAssertTrue(observed.output.ends(with: Self.finalOutput))
    }

    func testStreamThatEndsWithoutAnExitStatusSendsNoSurfaceExited() async throws {
        let provider = ExitingSurfaceProvider(chunks: Self.chunks, exit: nil)

        let observed = try await observe(provider: provider, capabilities: PeerCapability.supported)

        XCTAssertNil(observed.exit)
        XCTAssertTrue(observed.output.ends(with: Self.finalOutput))
    }
}

private extension Data {
    func ends(with suffix: Data) -> Bool {
        count >= suffix.count && self.suffix(suffix.count) == suffix
    }
}
