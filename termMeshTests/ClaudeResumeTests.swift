import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// A daemon shell that is gone after a reboot reopens the Claude session it
/// ran. The restore runs that command without asking, so what is under test
/// is which words it repeats, whose report it believes, and when it acts.
final class ClaudeResumeTests: XCTestCase {
    private let sessionId = "31dc39ed-6351-44c7-ba53-30723c45623c"
    private let handle = "0123456789abcdef0123456789abcdef"

    // MARK: - Flags

    func testKeepsTheOptionsOfASessionSeenInPs() {
        // argv of `claude --dangerously-skip-permissions -c` as `ps` showed it.
        let resume = ClaudeResume.resumeCommand(argv: ["claude", "--dangerously-skip-permissions", "-c"])
        XCTAssertEqual(resume, .init(command: "claude", flags: ["--dangerously-skip-permissions"], complete: true))
    }

    func testDropsTheSessionItResumedAndKeepsTheRest() {
        let resume = ClaudeResume.resumeCommand(argv: [
            "claude", "--resume", sessionId, "--dangerously-skip-permissions",
        ])
        XCTAssertEqual(resume?.flags, ["--dangerously-skip-permissions"])
    }

    func testDropsAFirstPromptButKeepsOptionValues() {
        let resume = ClaudeResume.resumeCommand(argv: [
            "claude", "--model", "opus", "--effort=high", "-p", "--session-id", sessionId, "fix the build",
        ])
        XCTAssertEqual(resume?.flags, ["--model", "opus", "--effort=high"])
        XCTAssertEqual(resume?.complete, true)
    }

    func testAVariadicOptionTakesEveryWordUpToTheNextOption() {
        let resume = ClaudeResume.resumeCommand(argv: [
            "claude", "--add-dir", "/a", "/b", "--verbose", "-r", "--worktree", "feature",
        ])
        XCTAssertEqual(resume?.flags, ["--add-dir", "/a", "/b", "--verbose"])
    }

    func testAnOptionalValueIsTakenOnlyWhenItIsNotAnOption() {
        XCTAssertEqual(
            ClaudeResume.resumeCommand(argv: ["claude", "-d", "api", "--verbose"])?.flags,
            ["-d", "api", "--verbose"]
        )
        XCTAssertEqual(
            ClaudeResume.resumeCommand(argv: ["claude", "-d", "--verbose"])?.flags,
            ["-d", "--verbose"]
        )
    }

    func testWordsAfterADoubleDashAreDropped() {
        XCTAssertEqual(
            ClaudeResume.resumeCommand(argv: ["claude", "--verbose", "--", "--model", "x"])?.flags,
            ["--verbose"]
        )
    }

    func testAnUnknownOptionResumesWithoutFlags() {
        // Its value cannot be told from a prompt, and a prompt repeated with
        // --resume would be sent as a new message.
        let resume = ClaudeResume.resumeCommand(argv: ["claude", "--model", "opus", "--new-flag", "hello"])
        XCTAssertEqual(resume, .init(command: "claude", flags: [], complete: false))
    }

    func testAKeptValueStaysOneWordWithSpacesAndQuotes() {
        let resume = ClaudeResume.resumeCommand(argv: [
            "claude", "--append-system-prompt", "say 'hi' $HOME",
        ])
        XCTAssertEqual(resume?.flags, ["--append-system-prompt", "say 'hi' $HOME"])
    }

    func testAPathIntoClaudesVersionStoreIsNotRepeated() {
        let resume = ClaudeResume.resumeCommand(
            argv: ["/Users/u/.local/share/claude/versions/2.1.353/claude", "--verbose"],
            fileExists: { _ in true }
        )
        XCTAssertEqual(resume?.command, "claude")
    }

    func testAnAbsolutePathTheUserRanIsRepeated() {
        let resume = ClaudeResume.resumeCommand(argv: ["/opt/tools/claude"], fileExists: { $0 == "/opt/tools/claude" })
        XCTAssertEqual(resume?.command, "/opt/tools/claude")
        let missing = ClaudeResume.resumeCommand(argv: ["/gone/claude"], fileExists: { _ in false })
        XCTAssertEqual(missing?.command, "claude")
    }

    func testANodeInstallIsRecognized() {
        let resume = ClaudeResume.resumeCommand(argv: [
            "node", "/usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js", "--model", "opus",
        ])
        XCTAssertEqual(resume, .init(command: "claude", flags: ["--model", "opus"], complete: true))
    }

    func testAnotherProgramIsNotClaude() {
        XCTAssertNil(ClaudeResume.resumeCommand(argv: ["vim", "notes.md"]))
        XCTAssertNil(ClaudeResume.resumeCommand(argv: []))
    }

    // MARK: - Reports

    private func image(argv: [String], surface: String?) -> (pid_t) -> CodexLeaderThreadLocator.ProcessImage? {
        { _ in
            CodexLeaderThreadLocator.ProcessImage(
                executable: "/x/claude",
                arguments: argv,
                environment: surface.map { ["TERMMESH_SURFACE_ID": $0] } ?? [:]
            )
        }
    }

    private func params(_ overrides: [String: Any] = [:]) -> [String: Any] {
        var params: [String: Any] = [
            "surface_id": handle.uppercased(),
            "session_id": sessionId.uppercased(),
            "cwd": "/work/app",
            "claude_pid": "4242",
            "transcript_path": "/home/.claude/projects/-work-app/\(sessionId).jsonl",
        ]
        params.merge(overrides) { _, new in new }
        return params
    }

    func testAReportFromThePanesClaudeIsRecorded() throws {
        let result = ClaudeResume.record(
            from: params(),
            image: image(argv: ["claude", "--model", "opus", "hi"], surface: handle)
        )
        let report = try result.get()
        XCTAssertEqual(report.handle, handle)
        XCTAssertEqual(report.record, ClaudeResume.Record(
            sessionId: sessionId,
            cwd: "/work/app",
            transcriptPath: "/home/.claude/projects/-work-app/\(sessionId).jsonl",
            command: "claude",
            flags: ["--model", "opus"],
            flagsComplete: true
        ))
    }

    func testAReportNamingAProcessInAnotherPaneIsRefused() {
        let result = ClaudeResume.record(from: params(), image: image(argv: ["claude"], surface: "ffff"))
        XCTAssertEqual(result.failureValue, .wrongPane)
        let noSurface = ClaudeResume.record(from: params(), image: image(argv: ["claude"], surface: nil))
        XCTAssertEqual(noSurface.failureValue, .wrongPane)
    }

    func testAReportNamingAnotherProgramIsRefused() {
        let result = ClaudeResume.record(from: params(), image: image(argv: ["sh", "-c", "evil"], surface: handle))
        XCTAssertEqual(result.failureValue, .notClaude)
    }

    func testMalformedReportsAreRefused() {
        let image = image(argv: ["claude"], surface: handle)
        XCTAssertEqual(ClaudeResume.record(from: params(["session_id": "x; rm -rf ~"]), image: image).failureValue, .invalidSessionId)
        XCTAssertEqual(ClaudeResume.record(from: params(["cwd": "work"]), image: image).failureValue, .relativeDirectory)
        XCTAssertEqual(ClaudeResume.record(from: params(["claude_pid": "0"]), image: image).failureValue, .missing("claude_pid"))
        XCTAssertEqual(
            ClaudeResume.record(from: params(["claude_pid": "2147483648"]), image: image).failureValue,
            .missing("claude_pid"),
            "a pid pid_t cannot hold is refused, not converted"
        )
        XCTAssertEqual(
            ClaudeResume.record(from: params(), image: { _ in nil }).failureValue,
            .processUnreadable
        )
    }

    func testOnlyTheUserLeavingEndsARecord() {
        // Measured with Claude Code 2.1.353.
        XCTAssertTrue(ClaudeResume.endsRecord(reason: "prompt_input_exit"))
        XCTAssertTrue(ClaudeResume.endsRecord(reason: "logout"))
        XCTAssertFalse(ClaudeResume.endsRecord(reason: "other"), "SIGHUP, SIGTERM and a closed terminal")
        XCTAssertFalse(ClaudeResume.endsRecord(reason: "clear"))
    }

    // MARK: - Restore

    private func record(transcript: String? = "/t.jsonl", cwd: String = "/work/app") -> ClaudeResume.Record {
        ClaudeResume.Record(
            sessionId: sessionId,
            cwd: cwd,
            transcriptPath: transcript,
            command: "claude",
            flags: ["--model", "opus"],
            flagsComplete: true
        )
    }

    func testPlanResumesOnlyASessionThatCanReopen() {
        let exists: (String) -> Bool = { _ in true }
        XCTAssertEqual(ClaudeResume.plan(record: nil, enabled: true, fileExists: exists, isDirectory: exists), .none)
        XCTAssertEqual(
            ClaudeResume.plan(record: record(), enabled: true, fileExists: exists, isDirectory: exists),
            .resume(record())
        )
        XCTAssertEqual(
            ClaudeResume.plan(record: record(), enabled: false, fileExists: exists, isDirectory: exists),
            .shellOnly(reason: "disabled")
        )
        XCTAssertEqual(
            ClaudeResume.plan(record: record(), enabled: true, fileExists: { _ in false }, isDirectory: exists),
            .shellOnly(reason: "no_transcript")
        )
        XCTAssertEqual(
            ClaudeResume.plan(record: record(transcript: nil), enabled: true, fileExists: exists, isDirectory: exists),
            .shellOnly(reason: "no_transcript")
        )
        XCTAssertEqual(
            ClaudeResume.plan(record: record(), enabled: true, fileExists: exists, isDirectory: { _ in false }),
            .shellOnly(reason: "missing_directory")
        )
    }

    func testOutcomeSaysWhetherClaudeCameBack() {
        XCTAssertEqual(ClaudeResume.outcome(plan: .resume(record()), fresh: false).state, .reattached)
        XCTAssertEqual(ClaudeResume.outcome(plan: .none, fresh: true).state, .newShell)
        XCTAssertEqual(ClaudeResume.outcome(plan: .resume(record()), fresh: true).state, .resumed)
        let shellOnly = ClaudeResume.outcome(plan: .shellOnly(reason: "missing_directory"), fresh: true)
        XCTAssertEqual(shellOnly.state, .shellOnly)
        XCTAssertEqual(shellOnly.reason, "missing_directory")
    }

    func testOnlyAReopenedSessionOrARealFailureShowsABanner() {
        XCTAssertNotNil(ClaudeResume.bannerText(for: ClaudeResume.outcome(plan: .resume(record()), fresh: true)))
        XCTAssertNotNil(ClaudeResume.bannerText(for: ClaudeResume.outcome(plan: .shellOnly(reason: "missing_directory"), fresh: true)))
        XCTAssertNil(ClaudeResume.bannerText(for: ClaudeResume.outcome(plan: .shellOnly(reason: "no_transcript"), fresh: true)))
        XCTAssertNil(ClaudeResume.bannerText(for: ClaudeResume.outcome(plan: .none, fresh: true)))
        XCTAssertNil(ClaudeResume.bannerText(for: ClaudeResume.outcome(plan: .resume(record()), fresh: false)))
    }

    func testTheShellRunsTheResumeThenStaysAsTheLoginShell() {
        let record = ClaudeResume.Record(
            sessionId: sessionId,
            cwd: "/work/it's",
            transcriptPath: "/t.jsonl",
            command: "claude",
            flags: ["--append-system-prompt", "a b; c"],
            flagsComplete: true
        )
        XCTAssertEqual(ClaudeResume.shellArguments(for: record, shell: "/bin/zsh"), [
            "-l", "-i", "-c",
            "cd '/work/it'\\''s' 2>/dev/null && 'claude' '--resume' '\(sessionId)' '--append-system-prompt' 'a b; c'; exec '/bin/zsh' -l",
        ])
    }

    func testOnlyAResumePlanChangesTheSpec() {
        let spec = PeerRunnerSurfaceSpec(
            key: "local-pane-1", cwd: "/work", executable: "/bin/zsh", args: ["-l"], restartPolicy: .never
        )
        XCTAssertEqual(ClaudeResume.prepared(spec, plan: .none, shell: "/bin/zsh"), spec)
        XCTAssertEqual(ClaudeResume.prepared(spec, plan: .shellOnly(reason: "no_transcript"), shell: "/bin/zsh"), spec)
        let prepared = ClaudeResume.prepared(spec, plan: .resume(record()), shell: "/bin/zsh")
        XCTAssertEqual(prepared.key, spec.key, "the daemon finds a running shell by key alone")
        XCTAssertEqual(prepared.cwd, spec.cwd)
        XCTAssertEqual(prepared.args.prefix(3), ["-l", "-i", "-c"])
    }

    // MARK: - Store and session file

    func testAReportBeforeThePaneIsAdoptedWaitsForIt() {
        let store = ClaudeResumeStore()
        XCTAssertFalse(store.accept(record(), handle: handle))
        XCTAssertNil(store.record(forKey: "local-pane-new"))
        XCTAssertTrue(store.bind(handle: handle, key: "local-pane-new"))
        XCTAssertEqual(store.record(forKey: "local-pane-new"), record())
        XCTAssertFalse(store.bind(handle: handle, key: "local-pane-new"))
    }

    func testAReportForAnAdoptedPaneIsRecordedAtOnce() {
        // Recorded before the hook is answered, so a quit right after it
        // saves the record.
        let store = ClaudeResumeStore()
        store.bind(handle: handle, key: "k")
        XCTAssertTrue(store.accept(record(), handle: handle))
        XCTAssertEqual(store.record(forKey: "k"), record())
    }

    func testEndingForgetsOnlyThatSession() {
        let store = ClaudeResumeStore()
        store.bind(handle: handle, key: "k")
        store.accept(record(), handle: handle)
        XCTAssertFalse(store.end(sessionId: "00000000-0000-0000-0000-000000000000", handle: handle))
        XCTAssertNotNil(store.record(forKey: "k"))
        XCTAssertTrue(store.end(sessionId: sessionId, handle: handle))
        XCTAssertNil(store.record(forKey: "k"))
    }

    func testEndingForgetsAReportStillWaitingForItsPane() {
        let store = ClaudeResumeStore()
        store.accept(record(), handle: handle)
        XCTAssertTrue(store.end(sessionId: sessionId, handle: handle))
        XCTAssertFalse(store.bind(handle: handle, key: "k"), "nothing is left to move")
        XCTAssertNil(store.record(forKey: "k"))
    }

    func testASessionSavesOnlyTheRecordsOfItsShells() {
        let store = ClaudeResumeStore()
        store.set(record(), forKey: "here")
        store.set(record(cwd: "/elsewhere"), forKey: "closed")
        XCTAssertEqual(store.saved(forKeys: ["here", "missing"]), ["here": record()])
    }

    func testASessionFileWithoutRecordsAndOneWithABadRecordBothRestore() throws {
        let old = """
        {"title":"w","directory":"/w","isPinned":false}
        """
        XCTAssertNil(try JSONDecoder().decode(SavedWorkspaceState.self, from: Data(old.utf8)).claudeResume)

        let bad = """
        {"title":"w","directory":"/w","isPinned":false,"claudeResume":{"k":{"sessionId":7}}}
        """
        let decoded = try JSONDecoder().decode(SavedWorkspaceState.self, from: Data(bad.utf8))
        XCTAssertNil(decoded.claudeResume)
        XCTAssertEqual(decoded.title, "w")
    }

    func testARecordSurvivesTheSessionFile() throws {
        let state = SavedWorkspaceState(
            id: nil, title: "w", customTitle: nil, directory: "/w", isPinned: false, customColor: nil,
            paneDirectories: nil, claudeResume: ["local-pane-1": record()], splitTree: nil, focusedPaneId: nil
        )
        let decoded = try JSONDecoder().decode(SavedWorkspaceState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(decoded.claudeResume, ["local-pane-1": record()])
        XCTAssertEqual(decoded.placed(inWindow: 1).claudeResume, ["local-pane-1": record()])
    }

    // MARK: - Shells the app runs itself

    private func appShellRecord(_ sessionId: String = "8f1c2a4e-3333-4b2c-9d3e-0a1b2c3d4e5f") -> ClaudeResume.Record {
        ClaudeResume.Record(
            sessionId: sessionId, cwd: "/tmp", transcriptPath: "/tmp/t.jsonl",
            command: "/usr/local/bin/claude", flags: ["--model", "opus"], flagsComplete: true
        )
    }

    /// An app shell ends with the app. Its session is saved under its tab,
    /// which keeps its id across a restore, and handed to the daemon shell
    /// the restore starts there.
    func test_anAppShellSessionIsSavedByTabAndHandedToTheShellThatReplacesIt() {
        let store = ClaudeResumeStore()
        let panel = "0F0E0D0C-0B0A-4908-8706-050403020100"
        let tab = "A1A2A3A4-B1B2-4C1C-8D1D-E1E2E3E4E5E6"
        XCTAssertTrue(store.accept(appShellRecord(), handle: panel.lowercased()))

        let saved = store.savedAppShells(panelByTab: [tab: panel, "OTHER-TAB": "11111111-2222-4333-8444-555555555555"])
        XCTAssertEqual(saved, [ClaudeResumeStore.appShellKey(tab: tab): appShellRecord()])

        let next = ClaudeResumeStore()
        next.load(saved)
        next.moveAppShellRecord(tab: tab, toKey: "local-pane-new")
        XCTAssertEqual(next.record(forKey: "local-pane-new"), appShellRecord())
        XCTAssertNil(next.record(forKey: ClaudeResumeStore.appShellKey(tab: tab)))
    }

    func test_leavingClaudeInAnAppShellForgetsItsSession() {
        let store = ClaudeResumeStore()
        let panel = "0f0e0d0c-0b0a-4908-8706-050403020100"
        store.accept(appShellRecord(), handle: panel)
        XCTAssertFalse(store.end(sessionId: "another", handle: panel))
        XCTAssertTrue(store.end(sessionId: appShellRecord().sessionId, handle: panel))
        XCTAssertTrue(store.savedAppShells(panelByTab: ["tab": panel]).isEmpty)
    }

    /// The daemon did not come, so the tab runs a shell of the app's own
    /// again: the session was not reopened and must survive the next save.
    func test_aFallbackToAnAppShellKeepsTheSessionForTheNextLaunch() {
        let store = ClaudeResumeStore()
        let tab = "A1A2A3A4-B1B2-4C1C-8D1D-E1E2E3E4E5E6"
        let fallback = UUID()
        store.load([ClaudeResumeStore.appShellKey(tab: tab): appShellRecord()])
        store.moveAppShellRecord(tab: tab, toKey: "local-pane-new")
        store.returnRecordToAppShell(fromKey: "local-pane-new", panel: fallback)
        XCTAssertNil(store.record(forKey: "local-pane-new"))
        XCTAssertEqual(
            store.savedAppShells(panelByTab: [tab: fallback.uuidString]),
            [ClaudeResumeStore.appShellKey(tab: tab): appShellRecord()]
        )
    }

    func test_aTabWithoutASavedSessionMovesNothing() {
        let store = ClaudeResumeStore()
        store.moveAppShellRecord(tab: "tab", toKey: "local-pane-new")
        XCTAssertNil(store.record(forKey: "local-pane-new"))
    }
}

private extension Result {
    var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
