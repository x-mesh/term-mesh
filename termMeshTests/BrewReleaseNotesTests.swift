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

    func test_theAssetAnswersWithoutTouchingTheAPI() async {
        let asked = RequestLog()
        let notes = await BrewReleaseNotesService.fetch(
            tag: tag, repo: repo,
            load: respond(["/releases/download/": (200, "### Fixed\n\n- a fix\n")], asked: asked)
        )
        XCTAssertEqual(notes, "### Fixed\n\n- a fix\n")
        XCTAssertEqual(asked.urls, ["https://github.com/x-mesh/term-mesh/releases/download/v0.316.0-preview.15/release-notes.md"])
    }

    func test_aReleaseWithoutTheAssetStillAnswersThroughTheAPI() async {
        let asked = RequestLog()
        let notes = await BrewReleaseNotesService.fetch(
            tag: tag, repo: repo,
            load: respond(["api.github.com": (200, #"{"body": "from the API"}"#)], asked: asked)
        )
        XCTAssertEqual(notes, "from the API")
        XCTAssertEqual(asked.urls.count, 2)
        XCTAssertTrue(asked.urls[1].hasPrefix("https://api.github.com/repos/x-mesh/term-mesh/releases/tags/"))
    }

    func test_anEmptyAssetFallsBackToTheAPI() async {
        let asked = RequestLog()
        let notes = await BrewReleaseNotesService.fetch(
            tag: tag, repo: repo,
            load: respond([
                "/releases/download/": (200, ""),
                "api.github.com": (200, #"{"body": "from the API"}"#),
            ], asked: asked)
        )
        XCTAssertEqual(notes, "from the API")
    }

    func test_neitherSourceLeavesNoNotes() async {
        let asked = RequestLog()
        let notes = await BrewReleaseNotesService.fetch(
            tag: tag, repo: repo,
            load: respond(["api.github.com": (403, #"{"message": "API rate limit exceeded"}"#)], asked: asked)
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
