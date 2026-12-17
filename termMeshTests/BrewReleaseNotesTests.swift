import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// The update dialog's notes come from the `release-notes.md` asset first: the
/// unauthenticated REST API shares a 60-per-hour budget per IP and answered
/// 403 on most updates.
@MainActor
final class BrewReleaseNotesTests: XCTestCase {
    private let repo = "x-mesh/term-mesh"
    private let tag = "v0.316.0-preview.15"

    private func respond(_ answers: [String: (Int, String)], asked: RequestLog) -> BrewReleaseNotesService.Load {
        { request in
            let url = request.url!
            asked.append(url.absoluteString)
            let (status, body) = answers.first { url.absoluteString.contains($0.key) }?.value ?? (404, "")
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }

    private func fetch(_ load: @escaping BrewReleaseNotesService.Load) async -> String? {
        await BrewReleaseNotesService.fetch(tag: tag, repo: repo, assetLoad: load, load: load)
    }

    func test_anAssetThatFailsToLoadFallsBackToTheAPI() async {
        let asked = RequestLog()
        let api = respond(["api.github.com": (200, #"{"body": "from the API"}"#)], asked: asked)
        let notes = await BrewReleaseNotesService.fetch(
            tag: tag, repo: repo,
            assetLoad: { request in
                asked.append(request.url!.absoluteString)
                throw BrewReleaseNotesService.AssetTooLarge()
            },
            load: api
        )
        XCTAssertEqual(notes, "from the API")
        XCTAssertEqual(asked.urls.count, 2)
    }

    func test_anOversizedAssetIsNotShown() async {
        let asked = RequestLog()
        let huge = String(repeating: "x", count: BrewReleaseNotesService.assetByteLimit + 1)
        let notes = await fetch(respond([
            "/releases/download/": (200, huge),
            "api.github.com": (200, #"{"body": "from the API"}"#),
        ], asked: asked))
        XCTAssertEqual(notes, "from the API")
    }

    func test_theAssetReadStopsPastItsLimit() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let small = dir.appendingPathComponent("small.md")
        try Data("notes".utf8).write(to: small)
        let big = dir.appendingPathComponent("big.md")
        try Data(repeating: 0x78, count: 65).write(to: big)

        let (data, _) = try await BrewReleaseNotesService.boundedData(for: URLRequest(url: small), limit: 64)
        XCTAssertEqual(String(data: data, encoding: .utf8), "notes")
        do {
            _ = try await BrewReleaseNotesService.boundedData(for: URLRequest(url: big), limit: 64)
            XCTFail("a 65-byte asset passed a 64-byte limit")
        } catch is BrewReleaseNotesService.AssetTooLarge {}
    }

    func test_theAssetAnswersWithoutTouchingTheAPI() async {
        let asked = RequestLog()
        let notes = await fetch(
            respond(["/releases/download/": (200, "### Fixed\n\n- a fix\n")], asked: asked)
        )
        XCTAssertEqual(notes, "### Fixed\n\n- a fix\n")
        XCTAssertEqual(asked.urls, ["https://github.com/x-mesh/term-mesh/releases/download/v0.316.0-preview.15/release-notes.md"])
    }

    func test_aReleaseWithoutTheAssetStillAnswersThroughTheAPI() async {
        let asked = RequestLog()
        let notes = await fetch(
            respond(["api.github.com": (200, #"{"body": "from the API"}"#)], asked: asked)
        )
        XCTAssertEqual(notes, "from the API")
        XCTAssertEqual(asked.urls.count, 2)
        XCTAssertTrue(asked.urls[1].hasPrefix("https://api.github.com/repos/x-mesh/term-mesh/releases/tags/"))
    }

    func test_anEmptyAssetFallsBackToTheAPI() async {
        let asked = RequestLog()
        let notes = await fetch(
            respond([
                "/releases/download/": (200, ""),
                "api.github.com": (200, #"{"body": "from the API"}"#),
            ], asked: asked)
        )
        XCTAssertEqual(notes, "from the API")
    }

    func test_neitherSourceLeavesNoNotes() async {
        let asked = RequestLog()
        let notes = await fetch(
            respond(["api.github.com": (403, #"{"message": "API rate limit exceeded"}"#)], asked: asked)
        )
        XCTAssertNil(notes)
    }
}

/// The URLs a fake loader was asked for, in order.
private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [String] = []

    func append(_ url: String) { lock.withLock { asked.append(url) } }
    var urls: [String] { lock.withLock { asked } }
}
