import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class BackgroundTasksBoardTests: XCTestCase {
    private typealias Input = BackgroundTasksBoard.AgentInput

    private func task(_ id: String, type: String = "local_bash",
                      status: AgentBackgroundTask.Status = .running,
                      outputPath: String? = nil) -> AgentBackgroundTask {
        AgentBackgroundTask(id: id, runID: nil, taskType: type, subagentType: nil,
                            description: "", status: status,
                            startedAt: Date(timeIntervalSince1970: 1_000), endedAt: nil,
                            outputPath: outputPath, summary: nil)
    }

    private func agent(_ name: String, id: String? = nil, remote: Bool = false,
                       tasks: [AgentBackgroundTask]?) -> Input {
        Input(agentName: name, agentInstanceId: id ?? "inst-\(name)", teamName: "team",
              isRemote: remote, tasks: tasks)
    }

    func testGroupsOrderTasksThenEmptyThenNotReported() {
        let board = BackgroundTasksBoard(agents: [
            agent("a", tasks: nil),
            agent("b", tasks: []),
            agent("c", tasks: [task("t1")]),
            agent("d", tasks: nil),
            agent("e", tasks: [task("t2")]),
        ])
        XCTAssertEqual(board.groups.map(\.agent.agentName), ["c", "e", "b", "a", "d"])
    }

    func testCountsAndTotals() {
        let board = BackgroundTasksBoard(agents: [
            agent("a", tasks: [task("1"), task("2", status: .failed), task("3", status: .completed)]),
            agent("b", tasks: [task("4"), task("5", status: .lost)]),
            agent("c", tasks: []),
        ])
        XCTAssertEqual(board.counts(forAgentInstanceId: "inst-a")?.running, 1)
        XCTAssertEqual(board.counts(forAgentInstanceId: "inst-a")?.failed, 1)
        XCTAssertEqual(board.counts(forAgentInstanceId: "inst-c")?.running, 0)
        XCTAssertEqual(board.totalRunning, 2)
        XCTAssertEqual(board.totalFailed, 1)
    }

    func testNotReportedAgentHasNoCountsAndNoTotals() {
        let board = BackgroundTasksBoard(agents: [agent("a", tasks: nil), agent("b", tasks: [task("1")])])
        XCTAssertNil(board.counts(forAgentInstanceId: "inst-a"))
        XCTAssertNil(board.counts(forAgentInstanceId: "missing"))
        XCTAssertEqual(board.totalRunning, 1)
        XCTAssertEqual(board.groups.last?.summaryLine, "not reported")
    }

    func testDuplicateAgentNamesStayApartByInstanceId() {
        let board = BackgroundTasksBoard(agents: [
            agent("worker", id: "one", tasks: [task("1")]),
            agent("worker", id: "two", tasks: [task("2", status: .failed)]),
        ])
        XCTAssertEqual(board.groups.count, 2)
        XCTAssertEqual(board.counts(forAgentInstanceId: "one")?.running, 1)
        XCTAssertEqual(board.counts(forAgentInstanceId: "one")?.failed, 0)
        XCTAssertEqual(board.counts(forAgentInstanceId: "two")?.failed, 1)
    }

    func testFilteredKeepsChosenRowsAndSummarizesOthers() {
        let board = BackgroundTasksBoard(agents: [
            agent("a", tasks: [task("1"), task("2", status: .failed)]),
            agent("b", tasks: [task("3")]),
            agent("c", tasks: []),
        ])
        let filtered = board.filtered(toAgentInstanceId: "inst-b")
        XCTAssertEqual(filtered.groups.map(\.agent.agentName), ["a", "b", "c"])
        XCTAssertEqual(filtered.groups.map(\.isSummarized), [true, false, true])
        XCTAssertEqual(filtered.groups[0].summaryLine, "1 running, 1 failed")
        XCTAssertEqual(filtered.groups[2].summaryLine, "no background tasks")
        XCTAssertEqual(board.filtered(toAgentInstanceId: nil), board)
        XCTAssertEqual(board.filtered(toAgentInstanceId: "missing"), board)
    }

    func testEmptyBoard() {
        let board = BackgroundTasksBoard(agents: [])
        XCTAssertTrue(board.isEmpty)
        XCTAssertEqual(board.totalRunning, 0)
        XCTAssertEqual(board.totalFailed, 0)
        XCTAssertNil(board.counts(forAgentInstanceId: "x"))
    }

    func testLogSourceSelection() {
        let bash = task("b", outputPath: "/tmp/b.output")
        XCTAssertEqual(BackgroundTaskLogTail.source(for: bash, isRemote: false), .file("/tmp/b.output"))
        XCTAssertEqual(BackgroundTaskLogTail.source(for: bash, isRemote: true),
                       .unavailable("runs on the remote host"))
        let subagent = task("a", type: "local_agent", outputPath: "/tmp/a.output")
        XCTAssertEqual(BackgroundTaskLogTail.source(for: subagent, isRemote: false), .summaryOnly)
        XCTAssertEqual(BackgroundTaskLogTail.source(for: task("n"), isRemote: false),
                       .unavailable("no output path reported yet"))
    }

    private func tempFile(_ data: Data) throws -> String {
        let path = NSTemporaryDirectory() + "bg-tail-\(UUID().uuidString).output"
        try data.write(to: URL(fileURLWithPath: path))
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return path
    }

    func testTailOfMissingFileIsUnavailable() {
        guard case .unavailable = BackgroundTaskLogTail.read(path: "/nonexistent/bg.output") else {
            return XCTFail("expected unavailable")
        }
    }

    func testTailOfSmallFileIsWholeAndNotTruncated() throws {
        let path = try tempFile(Data("one\ntwo\n".utf8))
        XCTAssertEqual(BackgroundTaskLogTail.read(path: path), .text("one\ntwo\n", truncated: false))
    }

    func testTailOfEmptyFile() throws {
        let path = try tempFile(Data())
        XCTAssertEqual(BackgroundTaskLogTail.read(path: path), .text("", truncated: false))
    }

    func testTruncationStartsAtNextLineBoundary() throws {
        let path = try tempFile(Data("aaaa\nbbbb\ncccc\n".utf8))
        XCTAssertEqual(BackgroundTaskLogTail.read(path: path, maxBytes: 8), .text("cccc\n", truncated: true))
        // The cut falls exactly on a line start, so that line is kept.
        XCTAssertEqual(BackgroundTaskLogTail.read(path: path, maxBytes: 10), .text("bbbb\ncccc\n", truncated: true))
    }

    func testInvalidUTF8IsDecodedLossily() throws {
        let path = try tempFile(Data([0x61, 0xFF, 0x62, 0x0A]))
        guard case let .text(text, truncated) = BackgroundTaskLogTail.read(path: path) else {
            return XCTFail("expected text")
        }
        XCTAssertFalse(truncated)
        XCTAssertEqual(text, "a\u{FFFD}b\n")
    }
}
