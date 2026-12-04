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

    func testEndedTasksPutFailuresFirstThenMostRecentlyEnded() {
        func ended(_ id: String, _ status: AgentBackgroundTask.Status, at end: TimeInterval) -> AgentBackgroundTask {
            var item = task(id, status: status)
            item.endedAt = Date(timeIntervalSince1970: end)
            return item
        }
        let board = BackgroundTasksBoard(agents: [agent("a", tasks: [
            task("run"),
            ended("old-done", .completed, at: 2_000),
            ended("new-done", .completed, at: 3_000),
            ended("old-fail", .failed, at: 1_500),
            ended("lost", .lost, at: 2_500),
        ])])
        let group = board.groups[0]
        XCTAssertEqual(group.runningTasks.map(\.id), ["run"])
        XCTAssertEqual(group.endedTasks.map(\.id), ["old-fail", "new-done", "lost", "old-done"])
        XCTAssertEqual(group.endedCount, 4)
        XCTAssertEqual(board.totalEnded, 4)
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
        let pane = UUID()
        XCTAssertEqual(BackgroundTaskLogTail.source(for: bash, isRemote: true, panelID: pane),
                       .remote(path: "/tmp/b.output", panelID: pane))
        XCTAssertEqual(BackgroundTaskLogTail.source(for: bash, isRemote: true),
                       .unavailable("no pane connects to the remote host"))
        let subagent = task("a", type: "local_agent", outputPath: "/tmp/a.output")
        XCTAssertEqual(BackgroundTaskLogTail.source(for: subagent, isRemote: false), .summaryOnly)
        XCTAssertEqual(BackgroundTaskLogTail.source(for: subagent, isRemote: true, panelID: pane), .summaryOnly)
        XCTAssertEqual(BackgroundTaskLogTail.source(for: task("n"), isRemote: true, panelID: pane),
                       .unavailable("no output path reported yet"))
        XCTAssertEqual(BackgroundTaskLogTail.source(for: task("n"), isRemote: false),
                       .unavailable("no output path reported yet"))
    }

    func testRemoteAnswerDecoding() {
        XCTAssertEqual(BackgroundTaskLogTail.decodeRemote(#"{"text":"tick 1\n","truncated":true}"#),
                       .text("tick 1\n", truncated: true))
        XCTAssertNil(BackgroundTaskLogTail.decodeRemote(#"{"text":"x"}"#))
        XCTAssertNil(BackgroundTaskLogTail.decodeRemote(#"{"lines":[]}"#))
        XCTAssertNil(BackgroundTaskLogTail.decodeRemote("not json"))
    }

    private let root = NSTemporaryDirectory()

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
        XCTAssertEqual(BackgroundTaskLogTail.read(path: path, allowedRoot: root), .text("one\ntwo\n", truncated: false))
    }

    func testTailOfEmptyFile() throws {
        let path = try tempFile(Data())
        XCTAssertEqual(BackgroundTaskLogTail.read(path: path, allowedRoot: root), .text("", truncated: false))
    }

    func testTruncationStartsAtNextLineBoundary() throws {
        let path = try tempFile(Data("aaaa\nbbbb\ncccc\n".utf8))
        XCTAssertEqual(BackgroundTaskLogTail.read(path: path, maxBytes: 8, allowedRoot: root), .text("cccc\n", truncated: true))
        // The cut falls exactly on a line start, so that line is kept.
        XCTAssertEqual(BackgroundTaskLogTail.read(path: path, maxBytes: 10, allowedRoot: root), .text("bbbb\ncccc\n", truncated: true))
    }

    func testInvalidUTF8IsDecodedLossily() throws {
        let path = try tempFile(Data([0x61, 0xFF, 0x62, 0x0A]))
        guard case let .text(text, truncated) = BackgroundTaskLogTail.read(path: path, allowedRoot: root) else {
            return XCTFail("expected text")
        }
        XCTAssertFalse(truncated)
        XCTAssertEqual(text, "a\u{FFFD}b\n")
    }
    func testDefaultRootReadsClaudeTaskOutput() throws {
        let dir = BackgroundTaskLogTail.claudeTaskOutputRoot + "/bg-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir + "/tasks", withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/tasks/b1.output"
        try Data("tick 1\n".utf8).write(to: URL(fileURLWithPath: path))
        XCTAssertEqual(BackgroundTaskLogTail.read(path: path), .text("tick 1\n", truncated: false))
    }

    func testPeerReadServesOnlyFilesDirectlyInATasksDirectory() throws {
        let rootDir = NSTemporaryDirectory() + "bg-root-\(UUID().uuidString)"
        for sub in ["/p/s/tasks", "/p/s/scratchpad"] {
            try FileManager.default.createDirectory(atPath: rootDir + sub, withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(atPath: rootDir) }
        let task = rootDir + "/p/s/tasks/b1.output"
        let notes = rootDir + "/p/s/scratchpad/notes.txt"
        try Data("tick\n".utf8).write(to: URL(fileURLWithPath: task))
        try Data("private\n".utf8).write(to: URL(fileURLWithPath: notes))
        XCTAssertEqual(BackgroundTaskLogTail.readForPeer(path: task, allowedRoot: rootDir),
                       .text("tick\n", truncated: false))
        XCTAssertEqual(BackgroundTaskLogTail.readForPeer(path: notes, allowedRoot: rootDir),
                       .unavailable(reason: "the output path is not a task output file"))
        XCTAssertEqual(BackgroundTaskLogTail.readForPeer(path: rootDir + "/p/s/tasks/../scratchpad/notes.txt",
                                                         allowedRoot: rootDir),
                       .unavailable(reason: "the output path is not a task output file"))
        XCTAssertEqual(BackgroundTaskLogTail.readForPeer(path: "p/s/tasks/b1.output", allowedRoot: rootDir),
                       .unavailable(reason: "the output path is not absolute"))
    }

    func testPathOutsideTheAllowedRootIsNotRead() throws {
        let path = try tempFile(Data("secret\n".utf8))
        let otherRoot = NSTemporaryDirectory() + "bg-root-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: otherRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: otherRoot) }
        XCTAssertEqual(BackgroundTaskLogTail.read(path: path, allowedRoot: otherRoot),
                       .unavailable(reason: "the output path is outside the agent's job log directory"))
    }

    func testSymlinkInsideTheRootPointingOutIsNotRead() throws {
        let target = try tempFile(Data("secret\n".utf8))
        let rootDir = NSTemporaryDirectory() + "bg-root-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: rootDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: rootDir) }
        let link = rootDir + "/task.output"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        XCTAssertEqual(BackgroundTaskLogTail.read(path: link, allowedRoot: rootDir),
                       .unavailable(reason: "the output path is outside the agent's job log directory"))
    }

    func testFifoIsRejectedWithoutBlocking() throws {
        let path = NSTemporaryDirectory() + "bg-fifo-\(UUID().uuidString).output"
        XCTAssertEqual(mkfifo(path, 0o600), 0)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertEqual(BackgroundTaskLogTail.read(path: path, allowedRoot: root),
                       .unavailable(reason: "the output path is not a regular file"))
    }

    func testFileThatGrowsPastTheCapAfterMeasurementIsTailedAndMarkedTruncated() throws {
        let path = try tempFile(Data("aa\n".utf8))
        let handle = try XCTUnwrap(FileHandle(forReadingAtPath: path))
        defer { try? handle.close() }
        let writer = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        try writer.seekToEnd()
        try writer.write(contentsOf: Data("bbbb\ncccc\n".utf8))
        try writer.close()
        XCTAssertEqual(BackgroundTaskLogTail.tail(of: handle, measuredSize: 3, maxBytes: 8),
                       .text("cccc\n", truncated: true))
    }

    func testFileThatGrowsWithinTheCapIsReadWhole() throws {
        let path = try tempFile(Data("aa\n".utf8))
        let handle = try XCTUnwrap(FileHandle(forReadingAtPath: path))
        defer { try? handle.close() }
        let writer = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        try writer.seekToEnd()
        try writer.write(contentsOf: Data("bb\n".utf8))
        try writer.close()
        XCTAssertEqual(BackgroundTaskLogTail.tail(of: handle, measuredSize: 3, maxBytes: 8),
                       .text("aa\nbb\n", truncated: false))
    }

    func testMissingAllowedRootIsUnavailable() throws {
        let path = try tempFile(Data("one\n".utf8))
        let missingRoot = NSTemporaryDirectory() + "bg-missing-\(UUID().uuidString)"
        XCTAssertEqual(BackgroundTaskLogTail.read(path: path, allowedRoot: missingRoot),
                       .unavailable(reason: "the agent's job log directory does not exist"))
    }

    func testMeasuredLargeFileThatGrowsStillReadsOnlyTheCap() throws {
        let path = try tempFile(Data("aaaa\nbbbb\ncccc\n".utf8))
        let handle = try XCTUnwrap(FileHandle(forReadingAtPath: path))
        defer { try? handle.close() }
        let writer = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        try writer.seekToEnd()
        try writer.write(contentsOf: Data(repeating: UInt8(ascii: "x"), count: 10_000))
        try writer.close()
        XCTAssertEqual(BackgroundTaskLogTail.tail(of: handle, measuredSize: 15, maxBytes: 8),
                       .text("cccc\n", truncated: true))
    }
}
