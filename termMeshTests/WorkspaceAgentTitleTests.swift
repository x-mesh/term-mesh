import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// A workspace's name comes from three places: the name the user typed, the
/// name an agent gave it, and the focused pane's terminal title. Before the
/// agent's name existed, an agent could only rename a workspace by setting
/// the user's name, and a terminal title replaced any name nobody had typed.
@MainActor
final class WorkspaceAgentTitleTests: XCTestCase {
    private func workspace() -> Workspace {
        Workspace(title: "Terminal", workingDirectory: NSTemporaryDirectory())
    }

    func testClaudeAutomaticNamingRequiresOptInAndOnlyWritesOnce() {
        let ws = workspace()
        XCTAssertFalse(ws.applyClaudeAutoName("fix-login"))
        ws.claudeAutoNameEnabled = true
        XCTAssertFalse(ws.applyClaudeAutoName("not a slug"))
        XCTAssertTrue(ws.applyClaudeAutoName("fix-login"))
        XCTAssertEqual(ws.agentTitle, "fix-login")
        XCTAssertFalse(ws.applyClaudeAutoName("replace-login"))
        ws.setAgentTitle(nil)
        ws.claudeAutoNameEnabled = false
        ws.claudeAutoNameEnabled = true
        XCTAssertFalse(ws.applyClaudeAutoName("replace-login"))
        XCTAssertNil(ws.agentTitle)
    }

    func testClaudeAutomaticNamingPreservesBothKindsOfExistingName() {
        let ws = workspace()
        ws.claudeAutoNameEnabled = true
        ws.setCustomTitle("My Workspace")
        XCTAssertFalse(ws.applyClaudeAutoName("fix-login"))
        XCTAssertEqual(ws.title, "My Workspace")
        ws.setCustomTitle(nil)
        XCTAssertFalse(ws.applyClaudeAutoName("fix-login"))

        let agentNamed = workspace()
        agentNamed.claudeAutoNameEnabled = true
        agentNamed.setAgentTitle("existing-name")
        XCTAssertFalse(agentNamed.applyClaudeAutoName("fix-login"))
        XCTAssertEqual(agentNamed.title, "existing-name")
    }

    func testClaudeAutomaticNamingAttemptSurvivesSessionRestore() throws {
        let before = TabManager(persistsSessionState: false)
        let ws = try XCTUnwrap(before.tabs.first)
        ws.claudeAutoNameEnabled = true
        XCTAssertTrue(ws.applyClaudeAutoName("fix-login"))
        ws.setAgentTitle(nil)
        let saved = before.savedSessionState()
        let after = TabManager(persistsSessionState: false)
        after.restoreSessionForTests(saved)
        let restored = try XCTUnwrap(after.tabs.first(where: { $0.id == ws.id }))
        XCTAssertTrue(restored.claudeAutoNameEnabled)
        XCTAssertTrue(restored.claudeAutoNameAttempted)
        XCTAssertFalse(restored.applyClaudeAutoName("second-name"))
    }

    func testV2RenameAcceptsAutoNameSettingsAndRejectsConflictingFields() throws {
        let manager = TabManager(persistsSessionState: false)
        let ws = try XCTUnwrap(manager.tabs.first)
        let controller = TerminalController.shared
        let previous = controller.tabManager
        controller.setActiveTabManager(manager)
        defer { controller.setActiveTabManager(previous) }

        let base: [String: Any] = ["workspace_id": ws.id.uuidString, "claude_auto_name_enabled": true]
        let originalTitle = ws.title
        guard case .ok = controller.v2WorkspaceRename(params: base) else {
            return XCTFail("workspace.rename refused an explicit auto-name setting")
        }
        XCTAssertTrue(ws.claudeAutoNameEnabled)
        XCTAssertEqual(ws.title, originalTitle)

        let conflicts: [[String: Any]] = [
            ["title": "replace-title"],
            ["clear": true],
            ["source": "agent"],
            ["claude_auto_name_if_unnamed": true],
        ]
        for conflicting in conflicts {
            let params = base.merging(conflicting) { _, new in new }
            guard case .err(let code, _, _) = controller.v2WorkspaceRename(params: params) else {
                XCTFail("workspace.rename accepted conflicting fields: " + String(describing: conflicting))
                continue
            }
            XCTAssertEqual(code, "invalid_params")
            XCTAssertTrue(ws.claudeAutoNameEnabled)
            XCTAssertEqual(ws.title, originalTitle)
            XCTAssertFalse(ws.claudeAutoNameAttempted)
        }

        var disable = base
        disable["claude_auto_name_enabled"] = false
        guard case .ok = controller.v2WorkspaceRename(params: disable) else {
            return XCTFail("workspace.rename refused to disable auto-name")
        }
        XCTAssertFalse(ws.claudeAutoNameEnabled)
    }

    func testClaudeAutomaticNamingCanMakeItsFirstAttemptAfterRestore() throws {
        let before = TabManager(persistsSessionState: false)
        let ws = try XCTUnwrap(before.tabs.first)
        ws.claudeAutoNameEnabled = true
        XCTAssertFalse(ws.claudeAutoNameAttempted)

        let data = try JSONEncoder().encode(before.savedSessionState())
        let saved = try JSONDecoder().decode(SavedSessionState.self, from: data)
        let after = TabManager(persistsSessionState: false)
        after.restoreSessionForTests(saved)

        let restored = try XCTUnwrap(after.tabs.first(where: { $0.id == ws.id }))
        XCTAssertTrue(restored.claudeAutoNameEnabled)
        XCTAssertFalse(restored.claudeAutoNameAttempted)
        XCTAssertTrue(restored.applyClaudeAutoName("fix-login"))
        XCTAssertEqual(restored.agentTitle, "fix-login")
        XCTAssertFalse(restored.applyClaudeAutoName("second-name"))
    }

    // MARK: - Precedence

    func test_anAgentNameOutranksTheTerminalTitle() {
        let ws = workspace()
        ws.applyProcessTitle("zsh")
        ws.setAgentTitle("fix-login-redirect")
        XCTAssertEqual(ws.title, "fix-login-redirect")

        ws.applyProcessTitle("✳ Running tests")
        XCTAssertEqual(ws.title, "fix-login-redirect", "a new terminal title must not replace the agent's name")
    }

    func test_theUserNameOutranksTheAgentNameInEitherOrder() {
        let agentFirst = workspace()
        agentFirst.setAgentTitle("agent-name")
        agentFirst.setCustomTitle("user name")
        XCTAssertEqual(agentFirst.title, "user name")

        let userFirst = workspace()
        userFirst.setCustomTitle("user name")
        userFirst.setAgentTitle("agent-name")
        XCTAssertEqual(userFirst.title, "user name", "an agent must not override a name the user typed")
        XCTAssertEqual(userFirst.agentTitle, "agent-name")
    }

    func test_removingANameFallsBackOneRankAtATime() {
        let ws = workspace()
        ws.applyProcessTitle("zsh")
        ws.setAgentTitle("agent-name")
        ws.setCustomTitle("user name")

        ws.setCustomTitle(nil)
        XCTAssertEqual(ws.title, "agent-name")

        ws.setAgentTitle(nil)
        XCTAssertEqual(ws.title, "zsh")
    }

    func test_aBlankAgentNameClearsIt() {
        let ws = workspace()
        ws.applyProcessTitle("zsh")
        ws.setAgentTitle("agent-name")
        ws.setAgentTitle("   ")
        XCTAssertNil(ws.agentTitle)
        XCTAssertEqual(ws.title, "zsh")
    }

    /// The single-pane path writes the workspace title straight from the
    /// pane's title, separately from `applyProcessTitle`.
    func test_aSinglePaneTitleDoesNotReplaceTheAgentName() throws {
        let ws = workspace()
        let panelId = try XCTUnwrap(ws.panels.keys.first)
        ws.setAgentTitle("agent-name")

        ws.updatePanelTitle(panelId: panelId, title: "vim README.md")

        XCTAssertEqual(ws.title, "agent-name")
        XCTAssertEqual(ws.panelTitles[panelId], "vim README.md", "the pane keeps its own terminal title")
    }

    func test_aSinglePaneTitleStillNamesAnUnnamedWorkspace() throws {
        let ws = workspace()
        let panelId = try XCTUnwrap(ws.panels.keys.first)
        ws.updatePanelTitle(panelId: panelId, title: "vim README.md")
        XCTAssertEqual(ws.title, "vim README.md")
    }

    func test_anAgentNameCountsAsAnAssignedName() {
        let ws = workspace()
        XCTAssertFalse(ws.hasAssignedName)
        ws.setAgentTitle("agent-name")
        XCTAssertTrue(ws.hasAssignedName, "the user needs the remove-name action for an agent's name too")
    }

    // MARK: - The user's remove-name action

    func test_removingTheNameDropsTheAgentNameToo() throws {
        let tabs = TabManager(persistsSessionState: false)
        let ws = try XCTUnwrap(tabs.tabs.first)
        ws.applyProcessTitle("zsh")
        tabs.setAgentTitle(tabId: ws.id, title: "agent-name")
        tabs.setCustomTitle(tabId: ws.id, title: "user name")

        tabs.clearCustomTitle(tabId: ws.id)

        XCTAssertNil(ws.customTitle)
        XCTAssertNil(ws.agentTitle)
        XCTAssertEqual(ws.title, "zsh")
    }

    // MARK: - Session persistence

    func test_theAgentNameSurvivesARestart() throws {
        let before = TabManager(persistsSessionState: false)
        let ws = try XCTUnwrap(before.tabs.first)
        before.setAgentTitle(tabId: ws.id, title: "agent-name")

        let saved = before.savedSessionState()
        XCTAssertEqual(saved.workspaces.first?.agentTitle, "agent-name")

        let after = TabManager(persistsSessionState: false)
        after.restoreSessionForTests(saved)
        let restored = try XCTUnwrap(after.tabs.first(where: { $0.id == ws.id }))
        XCTAssertEqual(restored.agentTitle, "agent-name")
        XCTAssertEqual(restored.title, "agent-name")
    }

    func test_aSessionWithoutTheFieldStillDecodes() throws {
        let decoded = try decodeWorkspace(agentTitleValue: nil)
        XCTAssertNil(decoded.agentTitle)
        XCTAssertEqual(decoded.title, "Terminal 1")
    }

    /// A malformed value costs the agent's name, never the saved session.
    func test_aMalformedAgentNameDecodesAsNone() throws {
        let decoded = try decodeWorkspace(agentTitleValue: 42)
        XCTAssertNil(decoded.agentTitle)
    }

    private func decodeWorkspace(agentTitleValue: Any?) throws -> SavedWorkspaceState {
        var object: [String: Any] = [
            "title": "Terminal 1",
            "directory": NSTemporaryDirectory(),
            "isPinned": false,
        ]
        if let agentTitleValue { object["agentTitle"] = agentTitleValue }
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(SavedWorkspaceState.self, from: data)
    }

    // MARK: - Titlebar name

    private func stableName(
        custom: String? = nil,
        agent: String? = nil,
        worktree: String? = nil,
        directory: String = "/Users/me/src/repo"
    ) -> String {
        ContentView.titlebarStableName(
            customTitle: custom,
            agentTitle: agent,
            worktreeName: worktree,
            directory: directory
        )
    }

    func test_titlebarNameRanksUserThenAgentThenWorktreeThenDirectory() {
        XCTAssertEqual(stableName(custom: "user name", agent: "agent-name", worktree: "wt"), "user name")
        XCTAssertEqual(stableName(agent: "agent-name", worktree: "wt"), "agent-name")
        XCTAssertEqual(stableName(worktree: "wt"), "wt")
        XCTAssertEqual(stableName(), "repo")
    }

    func test_titlebarNameSkipsBlankNames() {
        XCTAssertEqual(stableName(custom: "  ", agent: "\n", worktree: ""), "repo")
    }

    func test_titlebarNameIgnoresTheTerminalTitle() {
        let ws = workspace()
        ws.applyProcessTitle("✳ Running tests")
        let name = ContentView.titlebarStableName(
            customTitle: ws.customTitle,
            agentTitle: ws.agentTitle,
            worktreeName: ws.worktreeName,
            directory: ws.currentDirectory
        )
        XCTAssertNotEqual(name, "✳ Running tests")
        XCTAssertEqual(name, (ws.currentDirectory as NSString).lastPathComponent)
    }

    func test_aGitWorkspaceWithoutANameShowsTheDirectoryOnceInTheChip() {
        let labels = ContentView.titlebarNameLabels(chipShown: true, name: "repo", directory: "repo", isWorktree: false)
        XCTAssertEqual(labels.chipName, "repo")
        XCTAssertEqual(labels.directoryLabel, "")
    }

    func test_aNamedGitWorkspaceShowsTheNameInTheChipAndTheDirectoryBesideIt() {
        let labels = ContentView.titlebarNameLabels(chipShown: true, name: "agent-name", directory: "repo", isWorktree: false)
        XCTAssertEqual(labels.chipName, "agent-name")
        XCTAssertEqual(labels.directoryLabel, "repo")
    }

    func test_aWorktreeKeepsItsDirectoryHiddenBesideTheChip() {
        let labels = ContentView.titlebarNameLabels(chipShown: true, name: "user name", directory: "feat-x", isWorktree: true)
        XCTAssertEqual(labels.chipName, "user name")
        XCTAssertEqual(labels.directoryLabel, "")
    }

    func test_withoutAGitChipTheNameTakesTheDirectorySlot() {
        let labels = ContentView.titlebarNameLabels(chipShown: false, name: "agent-name", directory: "notes", isWorktree: false)
        XCTAssertEqual(labels.chipName, "")
        XCTAssertEqual(labels.directoryLabel, "agent-name")
    }
}
