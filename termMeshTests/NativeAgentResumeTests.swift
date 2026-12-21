import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class NativeAgentResumeTests: XCTestCase {
    func testANativeClaudeResumesTheSessionItWasGiven() {
        XCTAssertEqual(
            TeamOrchestrator.nativeClaudeArguments(extraArgs: ["--x"], resumeSessionId: "sid-1"),
            ["--x", "--resume", "sid-1"]
        )
    }

    func testWithoutASessionIdNothingIsAdded() {
        XCTAssertEqual(TeamOrchestrator.nativeClaudeArguments(extraArgs: ["--x"], resumeSessionId: nil), ["--x"])
        XCTAssertEqual(TeamOrchestrator.nativeClaudeArguments(extraArgs: [], resumeSessionId: " "), [])
    }

    /// The app names a team with `UUID().uuidString`, which is upper case,
    /// and the daemon stores the lower-case form. A running team is not a
    /// restore candidate whichever form either side uses.
    func testARunningTeamIsNotARestoreCandidateInEitherCase() {
        let live = ["F84C8BEF-46A8-44D8-97C2-EB37406A36FA"]
        XCTAssertTrue(TeamOrchestrator.isLiveTeamUuid("f84c8bef-46a8-44d8-97c2-eb37406a36fa", among: live))
        XCTAssertTrue(TeamOrchestrator.isLiveTeamUuid("F84C8BEF-46A8-44D8-97C2-EB37406A36FA", among: live))
        XCTAssertFalse(TeamOrchestrator.isLiveTeamUuid("3623d64f-000f-4824-95b6-2e7e0a535997", among: live))
    }

    /// Claude replaces every character that is not an ASCII letter or digit.
    @MainActor
    func testTheTranscriptDirectoryMatchesWhatClaudeWrites() {
        let dir = ClaudeSessionWatcher.encodedProjectDir(
            workDir: "/private/var/folders/rd/lv9yrlr56tv_k51f8m34yg640000gn/T/Users/me/.gk/a_b"
        )
        XCTAssertTrue(dir.hasSuffix(
            "/.claude/projects/-private-var-folders-rd-lv9yrlr56tv-k51f8m34yg640000gn-T-Users-me--gk-a-b"
        ), dir)
    }

    /// The resume picker and the leader preview read the directory Claude
    /// writes, which turns `_` and `.` into `-` as well as `/`.
    func testTheResumePickerReadsTheDirectoryClaudeWrites() {
        let dir = ClaudeSession.projectDirectory(workingDirectory: "/w/.gk/fab_refactoring/loop-ctl")
        XCTAssertTrue(dir.hasSuffix("/.claude/projects/-w--gk-fab-refactoring-loop-ctl"), dir)
    }

    /// The leader's id is the newest transcript in the team's directory that
    /// no agent has claimed; an agent writing there must not lend it its id.
    func testTheLeaderSessionIsNotAnAgentsTranscript() {
        let old = Date(timeIntervalSince1970: 1), new = Date(timeIntervalSince1970: 2)
        let files = [(sid: "leader", mtime: old), (sid: "agent", mtime: new)]
        XCTAssertEqual(TeamOrchestrator.newestSessionId(files, excluding: []), "agent")
        XCTAssertEqual(TeamOrchestrator.newestSessionId(files, excluding: ["agent"]), "leader")
        XCTAssertNil(TeamOrchestrator.newestSessionId(files, excluding: ["agent", "leader"]))
    }
}
