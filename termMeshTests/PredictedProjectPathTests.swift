import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// Where a new project lands on another machine.
///
/// The folder is the host's project root plus the project's name, and the name
/// does not exist yet when the machine is chosen — nobody types a name before
/// saying where the project goes. What went wrong was letting the empty name
/// through: it arrived as "/", appending "/" to a path is a no-op, so the
/// predicted folder came out as the root itself. The name was then read back
/// off that folder, and every agent checkout became a sibling of the root
/// instead of living inside the project.
final class PredictedProjectPathTests: XCTestCase {
    func testNewProjectLeaderDefaultsToClaudeOpus() {
        XCTAssertEqual(NewProjectView.defaultLeaderModel(for: "claude"), "opus")
        XCTAssertEqual(
            NewProjectView.defaultLeaderModel(for: "codex"),
            AgentRolePreset.defaultModel(for: "codex")
        )
    }

    func testLaunchPreviewQuotesClaudeOneMillionContextAlias() {
        XCTAssertEqual(
            ProjectCreationFlow.launchCommandPreview(
                cli: "claude", model: "opus[1m]", directory: "/tmp/demo"
            ),
            "cd /tmp/demo && claude --model 'opus[1m]'"
        )
    }

    func testLaunchPreviewPreservesTildeExpansionWhileQuotingTheRemainder() {
        XCTAssertEqual(
            ProjectCreationFlow.launchCommandPreview(
                cli: "claude", model: "opus", directory: "~/projects/demo"
            ),
            "cd ~/projects/demo && claude --model opus"
        )
        XCTAssertEqual(
            ProjectCreationFlow.launchCommandPreview(
                cli: "claude", model: "opus", directory: "~/My Projects/demo"
            ),
            "cd ~/'My Projects/demo' && claude --model opus"
        )
    }

    private func profile(root: String?) -> PeerHostProfile {
        var p = PeerHostProfile(sshTarget: "root@example")
        p.projectRootPath = root
        return p
    }

    func testJoinsTheRootAndTheName() {
        XCTAssertEqual(
            profile(root: "/app/tm-projects").predictedProjectPath(forProjectNamed: "demo"),
            "/app/tm-projects/demo"
        )
    }

    /// The case that produced the bug: nothing rather than the bare root, so a
    /// caller cannot mistake "no answer" for "put it in the root".
    func testRefusesAnEmptyName() {
        XCTAssertNil(profile(root: "/app/tm-projects").predictedProjectPath(forProjectNamed: ""))
    }

    func testNeedsARoot() {
        XCTAssertNil(profile(root: nil).predictedProjectPath(forProjectNamed: "demo"))
        XCTAssertNil(profile(root: "   ").predictedProjectPath(forProjectNamed: "demo"))
    }

    /// The placeholder has to be a real path component, because it is what
    /// stands in until a name is typed.
    func testThePlaceholderProducesAFolderInsideTheRoot() {
        let predicted = profile(root: "/app/tm-projects")
            .predictedProjectPath(forProjectNamed: NewProjectView.placeholderProjectName)
        XCTAssertEqual(predicted, "/app/tm-projects/\(NewProjectView.placeholderProjectName)")
        XCTAssertNotEqual(predicted, "/app/tm-projects", "a placeholder that collapses is the bug")
    }

    /// Each member's checkout sits beside the project, not beside the root.
    func testAgentCheckoutsLiveNextToTheProject() {
        let plan = PeerProjectBootstrap.plan(
            projectRoot: "/app/tm-projects",
            projectName: "demo",
            agents: ["executor"],
            isolateAgents: true
        )
        XCTAssertEqual(plan.primaryPath, "/app/tm-projects/demo")
        XCTAssertEqual(plan.agentCheckouts.first?.path, "/app/tm-projects/demo-executor")
    }

    func testRepositoryURLsInferAProjectName() {
        XCTAssertEqual(
            NewProjectView.projectName(fromRepositoryURL: "git@github.com:org/term-mesh.git"),
            "term-mesh"
        )
        XCTAssertEqual(
            NewProjectView.projectName(fromRepositoryURL: "https://github.com/org/term-mesh.git/"),
            "term-mesh"
        )
        XCTAssertEqual(
            NewProjectView.projectName(fromRepositoryURL: "ssh://git@example.com/org/my%20app.git"),
            "my app"
        )
    }

    func testIncompleteRepositoryURLsDoNotInventAName() {
        XCTAssertNil(NewProjectView.projectName(fromRepositoryURL: ""))
        XCTAssertNil(NewProjectView.projectName(fromRepositoryURL: "repository"))
        XCTAssertNil(NewProjectView.projectName(fromRepositoryURL: "https://github.com/"))
    }

    func testRepositoryURLInputKeepsOnlyOneLine() {
        XCTAssertEqual(
            RepositoryURLAutocomplete.singleLine(
                "\n  git@github.com:org/term-mesh.git  \nextra clipboard text"
            ),
            "git@github.com:org/term-mesh.git"
        )
        XCTAssertEqual(
            RepositoryURLAutocomplete.singleLine(
                "Copied from chat https://github.com/org/term-mesh.git ignored second line"
            ),
            "https://github.com/org/term-mesh.git"
        )
        XCTAssertEqual(
            RepositoryURLAutocomplete.singleLine("git@github.com:org/term-mesh.git"),
            "git@github.com:org/term-mesh.git"
        )
    }

    func testRepositoryURLSuggestionsFilterAndHideExactValue() {
        let suggestions = [
            "git@github.com:org/term-mesh.git",
            "https://github.com/org/other.git",
            "https://gitlab.com/org/term-tools.git"
        ]
        XCTAssertEqual(
            RepositoryURLAutocomplete.matches(suggestions, query: "term", limit: 6),
            [
                "git@github.com:org/term-mesh.git",
                "https://gitlab.com/org/term-tools.git"
            ]
        )
        XCTAssertEqual(
            RepositoryURLAutocomplete.matches(
                suggestions,
                query: "git@github.com:org/term-mesh.git",
                limit: 6
            ),
            []
        )
    }

    /// The "no repositories match" caption counts differently from the list:
    /// the list hides the fully typed URL because suggesting it again is a
    /// no-op, but the count must still see it, or finishing a known URL
    /// would flip the caption to "no matches".
    func testRepositoryURLMatchCountStillSeesTheFullyTypedValue() {
        let suggestions = [
            "git@github.com:org/term-mesh.git",
            "https://github.com/org/other.git"
        ]
        XCTAssertEqual(
            RepositoryURLAutocomplete.matchingCount(
                suggestions,
                query: "git@github.com:org/term-mesh.git"
            ),
            1
        )
        XCTAssertEqual(
            RepositoryURLAutocomplete.matches(
                suggestions,
                query: "git@github.com:org/term-mesh.git",
                limit: 6
            ),
            [],
            "the list still hides it — only the count keeps it"
        )
        XCTAssertEqual(
            RepositoryURLAutocomplete.matchingCount(suggestions, query: ""),
            suggestions.count
        )
    }

    func testRemoteBranchesParseDefaultAndSortItFirst() {
        let result = RepositoryBranchLookup.parse(
            """
            ref: refs/heads/main\tHEAD
            aaaaaaaa\tHEAD
            bbbbbbbb\trefs/heads/release/v2
            aaaaaaaa\trefs/heads/main
            cccccccc\trefs/heads/develop
            """
        )

        XCTAssertEqual(result.defaultBranch, "main")
        XCTAssertEqual(result.branches, ["main", "develop", "release/v2"])
    }

    /// ls-remote output is a set, not a list: duplicates collapse, lines
    /// without a refs/heads path are ignored, and names sort the way Finder
    /// sorts them, so release/v10 follows release/v2.
    func testRemoteBranchesParseDedupesIgnoresNoiseAndSortsNaturally() {
        let result = RepositoryBranchLookup.parse(
            """
            aaaaaaaa\trefs/heads/release/v2
            aaaaaaaa\trefs/heads/release/v2
            bbbbbbbb\trefs/heads/release/v10
            cccccccc\trefs/tags/v1.0
            not a ref line
            dddddddd\trefs/heads/
            """
        )
        XCTAssertNil(result.defaultBranch)
        XCTAssertEqual(
            result.branches,
            ["release/v2", "release/v10"],
            "numeric-aware sort keeps v10 after v2"
        )
        XCTAssertEqual(RepositoryBranchLookup.parse("").branches, [])
    }

    /// A HEAD symref can name a branch the listing does not carry (unborn,
    /// or hidden by the ref filter); the default is still reported, but a
    /// branch entry is never invented for it.
    func testRemoteBranchesKeepADefaultTheListingDoesNotCarry() {
        let result = RepositoryBranchLookup.parse(
            """
            ref: refs/heads/trunk\tHEAD
            aaaaaaaa\tHEAD
            bbbbbbbb\trefs/heads/main
            """
        )
        XCTAssertEqual(result.defaultBranch, "trunk")
        XCTAssertEqual(result.branches, ["main"])
    }

    func testBranchSearchSupportsPartialNamesAndPinsExactMatchFirst() {
        XCTAssertEqual(
            RepositoryBranchLookup.matches(
                ["main", "feature/auth", "feature/search", "release/v2"],
                query: "feature",
                limit: 8
            ),
            ["feature/auth", "feature/search"]
        )
        XCTAssertEqual(
            RepositoryBranchLookup.matches(
                ["fix/develop-p1-cli", "develop", "pr/develop-review-wave1"],
                query: "develop",
                limit: 8
            ),
            ["develop", "fix/develop-p1-cli", "pr/develop-review-wave1"],
            "the fully typed branch is a match, not a thing to hide"
        )
        XCTAssertEqual(
            RepositoryBranchLookup.matches(
                ["fix/develop-p1-cli", "fix/develop-p1-pipe", "develop"],
                query: "DEVELOP",
                limit: 2
            ),
            ["develop", "fix/develop-p1-cli"],
            "exact match ignores case and survives the limit"
        )
        XCTAssertEqual(
            RepositoryBranchLookup.singleLine("release/v2\nmain"),
            "release/v2"
        )
    }

    /// Focusing the empty field is a browse, not a search: every branch is a
    /// match, in the repository's own order, bounded by the limit.
    func testBranchSearchShowsEverythingForAnEmptyQueryAndHonorsTheLimit() {
        let branches = ["main", "develop", "release/v2"]
        XCTAssertEqual(
            RepositoryBranchLookup.matches(branches, query: "", limit: 8),
            branches
        )
        XCTAssertEqual(
            RepositoryBranchLookup.matches(branches, query: "   ", limit: 8),
            branches,
            "whitespace is not a search term"
        )
        XCTAssertEqual(
            RepositoryBranchLookup.matches(branches, query: "", limit: 2),
            ["main", "develop"]
        )
        XCTAssertEqual(
            RepositoryBranchLookup.matches(branches, query: "", limit: 0),
            []
        )
    }

    /// The query is matched as typed except for surrounding whitespace, and a
    /// branch that already leads the list stays where it is.
    func testBranchSearchTrimsTheQueryAndLeavesALeadingExactMatchInPlace() {
        XCTAssertEqual(
            RepositoryBranchLookup.matches(
                ["main", "develop"], query: " develop ", limit: 8
            ),
            ["develop"],
            "a stray space is not a different branch name"
        )
        XCTAssertEqual(
            RepositoryBranchLookup.matches(
                ["develop", "fix/develop-p1-cli"], query: "develop", limit: 8
            ),
            ["develop", "fix/develop-p1-cli"],
            "no reordering needed when the exact match already leads"
        )
        XCTAssertEqual(
            RepositoryBranchLookup.matches(["main", "develop"], query: "nope", limit: 8),
            []
        )
    }

    /// Tab completes only as far as every candidate agrees. Completing to the
    /// first match would pick one of several valid branches for the person,
    /// and the wrong branch is not a visible typo — it is a clone of the
    /// wrong code.
    func testBranchTabCompletionStopsAtTheSharedPrefix() {
        let branches = ["main", "feature/auth", "feature/search", "release/v2"]
        XCTAssertEqual(
            RepositoryBranchLookup.completion(for: "fea", in: branches),
            "feature/",
            "two candidates agree up to the slash and no further"
        )
        XCTAssertEqual(
            RepositoryBranchLookup.completion(for: "feature/s", in: branches),
            "feature/search",
            "one candidate completes fully"
        )
        XCTAssertEqual(
            RepositoryBranchLookup.completion(for: "rel", in: branches),
            "release/v2"
        )
    }

    /// Nothing to add means Tab keeps its normal job of moving focus.
    func testBranchTabCompletionYieldsWhenItCannotAdd() {
        let branches = ["main", "feature/auth", "feature/search"]
        XCTAssertNil(RepositoryBranchLookup.completion(for: "main", in: branches),
                     "already complete")
        XCTAssertNil(RepositoryBranchLookup.completion(for: "nope", in: branches),
                     "no candidate")
        XCTAssertNil(RepositoryBranchLookup.completion(for: "feature/", in: branches),
                     "candidates diverge immediately")
        XCTAssertNil(RepositoryBranchLookup.completion(for: "", in: ["main", "dev"]),
                     "an empty field has no shared prefix to offer")
    }

    /// Matching ignores case; the result keeps the branch's own spelling, so a
    /// completed name is one git will accept.
    func testBranchTabCompletionCorrectsCase() {
        XCTAssertEqual(
            RepositoryBranchLookup.completion(for: "MAI", in: ["main", "release"]),
            "main"
        )
    }

    /// The caption that separates "this branch exists" from "this will fail
    /// inside git clone".
    func testBranchPresenceIsCaseInsensitive() {
        let branches = ["main", "develop"]
        XCTAssertTrue(RepositoryBranchLookup.contains("DEVELOP", in: branches))
        XCTAssertTrue(RepositoryBranchLookup.contains("develop", in: branches))
        XCTAssertFalse(RepositoryBranchLookup.contains("dev", in: branches),
                       "a prefix is not the branch")
        XCTAssertFalse(RepositoryBranchLookup.contains("", in: branches))
    }

    func testRepositoryDiscoveryFindsProjectsBelowConfiguredRoot() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepositoryDiscovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let direct = root.appendingPathComponent("direct")
        let grouped = root.appendingPathComponent("group/nested")
        let ignored = root.appendingPathComponent(".hidden/project")
        for repository in [direct, grouped, ignored] {
            try FileManager.default.createDirectory(
                at: repository.appendingPathComponent(".git"),
                withIntermediateDirectories: true
            )
        }

        XCTAssertEqual(
            Set(RepositoryURLAutocomplete.discoverRepositories(under: [root.path])),
            Set([direct.path, grouped.path])
        )
    }

    func testRepositoryOriginIsReadDirectlyFromGitConfig() throws {
        let repository = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepositoryOrigin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: repository) }
        let gitDirectory = repository.appendingPathComponent(".git")
        try FileManager.default.createDirectory(
            at: gitDirectory,
            withIntermediateDirectories: true
        )
        try """
        [core]
            bare = false
        [remote "origin"]
            url = https://token@example.com/org/project.git
            fetch = +refs/heads/*:refs/remotes/origin/*
        """.write(
            to: gitDirectory.appendingPathComponent("config"),
            atomically: true,
            encoding: .utf8
        )

        XCTAssertEqual(
            RepositoryURLAutocomplete.originURLFromConfig(in: repository.path),
            "https://example.com/org/project.git"
        )
    }

    func testEmptyNameStillInfersWhenSwiftUIMarkedItEdited() {
        XCTAssertTrue(
            NewProjectView.shouldInferProjectName(
                currentName: "",
                nameWasEdited: true
            )
        )
        XCTAssertTrue(
            NewProjectView.shouldInferProjectName(
                currentName: "   ",
                nameWasEdited: true
            )
        )
    }

    func testExplicitNonEmptyNameIsPreserved() {
        XCTAssertFalse(
            NewProjectView.shouldInferProjectName(
                currentName: "my-custom-name",
                nameWasEdited: true
            )
        )
    }

    func testExistingFolderConflictCopySeparatesProjectNameFromDirectory() {
        XCTAssertEqual(
            NewProjectView.separateProjectButtonTitle(),
            "Choose Another Project Name…"
        )
        let help = NewProjectView.existingFolderNameHelp()
        XCTAssertTrue(help.contains("name shown in term-mesh"))
        XCTAssertTrue(help.contains("not created or renamed"))
    }

    func testExistingFolderSelectionNeverAppendsTheProjectName() {
        XCTAssertEqual(
            RemoteDirectoryLookup.selectedPath(
                sourceKind: .existingFolder,
                folder: "/Users/jinwoo/work/project/term-mesh",
                projectName: "term-mesh 3"
            ),
            "/Users/jinwoo/work/project/term-mesh"
        )
    }

    func testAgentPlacementCanFollowTheLeader() {
        XCTAssertEqual(
            NewProjectView.resolvedAgentHostKey(
                mode: .sameAsLeader,
                leaderHostKey: "leader-host",
                allAgentsHostKey: "other-host",
                explicitHostKey: "explicit-host",
                inheritsDefault: false
            ),
            "leader-host"
        )
    }

    func testAgentPlacementCanPutEveryoneOnOneMachine() {
        XCTAssertEqual(
            NewProjectView.resolvedAgentHostKey(
                mode: .allOnOneMachine,
                leaderHostKey: "leader-host",
                allAgentsHostKey: "agent-host",
                explicitHostKey: "explicit-host",
                inheritsDefault: false
            ),
            "agent-host"
        )
    }

    func testPerAgentPlacementPreservesOverridesAndLeaderInheritance() {
        XCTAssertEqual(
            NewProjectView.resolvedAgentHostKey(
                mode: .perAgent,
                leaderHostKey: "leader-host",
                allAgentsHostKey: "agent-host",
                explicitHostKey: "explicit-host",
                inheritsDefault: false
            ),
            "explicit-host"
        )
        XCTAssertEqual(
            NewProjectView.resolvedAgentHostKey(
                mode: .perAgent,
                leaderHostKey: "leader-host",
                allAgentsHostKey: "agent-host",
                explicitHostKey: "explicit-host",
                inheritsDefault: true
            ),
            "leader-host"
        )
    }

    func testBootProgressMovesAPlannedStepThroughRunningAndCompleted() {
        let planned = ProjectBootStep(
            id: "leader",
            order: 1_000,
            title: "Start leader",
            detail: "Claude · This Mac",
            command: "claude --model sonnet",
            status: .pending
        )
        var steps = NewProjectView.applying(.planned(planned), to: [])
        XCTAssertEqual(steps.first?.status, .pending)

        steps = NewProjectView.applying(.started(planned), to: steps)
        XCTAssertEqual(steps.first?.status, .running)

        steps = NewProjectView.applying(
            .completed(id: "leader", detail: "Claude launched on This Mac"),
            to: steps
        )
        XCTAssertEqual(steps.first?.status, .completed)
        XCTAssertEqual(steps.first?.detail, "Claude launched on This Mac")
    }

    func testBootProgressKeepsCheckoutBeforeLeaderAndAgents() {
        let leader = ProjectBootStep(
            id: "leader",
            order: 1_000,
            title: "Start leader",
            detail: "",
            command: nil,
            status: .pending
        )
        let checkout = ProjectBootStep(
            id: "checkout:local:/tmp/demo",
            order: 0,
            title: "Clone repository",
            detail: "",
            command: nil,
            status: .running
        )
        let steps = NewProjectView.applying(
            .started(checkout),
            to: [leader]
        )
        XCTAssertEqual(steps.map(\.id), ["checkout:local:/tmp/demo", "leader"])
    }

    func testBootCommandRemovesRepositoryCredentials() {
        XCTAssertEqual(
            ProjectCreationFlow.sanitizedRepositoryURL(
                "https://token:secret@example.com/org/demo.git"
            ),
            "https://example.com/org/demo.git"
        )
    }

    /// Regression: a fully-remote placement has no local checkout, so
    /// `localProjectPath` is nil and the old fallback landed straight on the
    /// caller's raw `directory` — which `NewProjectView.startCreation`
    /// substitutes with this Mac's own home directory for any remote-host
    /// request, not the folder the user actually typed. The resolved leader
    /// path must win whenever the placement produced one and there is no
    /// local checkout. When a local checkout does exist (local or mixed
    /// placement), `localProjectPath` must keep winning — that is the
    /// pre-existing, still-required behavior.
    func testResolvedTeamWorkingDirectoryPrefersLocalOverLeaderWhenBothExist() {
        XCTAssertEqual(
            ProjectCreationFlow.resolvedTeamWorkingDirectory(
                leaderProjectPath: "/srv/remote/tm-projects/term-mesh",
                localProjectPath: "/Users/jinwoo/work/tm-projects/term-mesh",
                requestedDirectory: "/Users/jinwoo"
            ),
            "/Users/jinwoo/work/tm-projects/term-mesh"
        )
    }

    func testResolvedTeamWorkingDirectoryPrefersTheLeaderPathOnAFullyRemotePlacement() {
        XCTAssertEqual(
            ProjectCreationFlow.resolvedTeamWorkingDirectory(
                leaderProjectPath: "/srv/remote/tm-projects/term-mesh",
                localProjectPath: nil,
                requestedDirectory: "/Users/jinwoo"
            ),
            "/srv/remote/tm-projects/term-mesh"
        )
        // Local (or mixed, with a local checkout) placement is unaffected:
        // localProjectPath still wins over the raw requested directory.
        XCTAssertEqual(
            ProjectCreationFlow.resolvedTeamWorkingDirectory(
                leaderProjectPath: nil,
                localProjectPath: "/Users/jinwoo/work/tm-projects/term-mesh",
                requestedDirectory: "/Users/jinwoo"
            ),
            "/Users/jinwoo/work/tm-projects/term-mesh"
        )
        // Neither resolved: the raw requested directory is the last resort.
        XCTAssertEqual(
            ProjectCreationFlow.resolvedTeamWorkingDirectory(
                leaderProjectPath: nil,
                localProjectPath: nil,
                requestedDirectory: "/Users/jinwoo/work/tm-projects/term-mesh"
            ),
            "/Users/jinwoo/work/tm-projects/term-mesh"
        )
    }

    func testRemoteDirectoryCompletionUsesTheTypedParentAndLeafPrefix() {
        XCTAssertEqual(
            RemoteDirectoryLookup.completionQuery(for: "/app/tm-pro"),
            .init(parentPath: "/app", prefix: "tm-pro")
        )
        XCTAssertEqual(
            RemoteDirectoryLookup.completionQuery(for: "/app/projects/"),
            .init(parentPath: "/app/projects", prefix: "")
        )
        XCTAssertEqual(
            RemoteDirectoryLookup.completionQuery(for: "~/work"),
            .init(parentPath: "~", prefix: "work")
        )
        XCTAssertEqual(
            RemoteDirectoryLookup.completionQuery(for: ""),
            .init(parentPath: "~", prefix: "")
        )
    }

    func testRemoteDirectoryListingParsesNulSeparatedPathsAndSortsFolders() throws {
        let listing = try RemoteDirectoryLookup.parse(
            "/srv/projects\u{0}./Zulu\u{0}./alpha\u{0}./Beta\u{0}"
        )
        XCTAssertEqual(listing.path, "/srv/projects")
        XCTAssertEqual(listing.parentPath, "/srv")
        XCTAssertEqual(
            listing.directories,
            ["/srv/projects/alpha", "/srv/projects/Beta", "/srv/projects/Zulu"]
        )
    }

    func testRemoteDirectoryLookupQuotesThePathAndBoundsTheScanDepth() {
        let script = RemoteDirectoryLookup.script(for: "/srv/team's projects")
        XCTAssertTrue(script.contains("p='/srv/team'\\''s projects'"))
        XCTAssertTrue(script.contains("-mindepth 1 -maxdepth 1"))
        XCTAssertTrue(script.contains("-print0"))
    }

    func testRemoteDirectoryLookupScriptListsImmediateVisibleFoldersInSh() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh team's projects-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("alpha/nested"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Beta"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".hidden"),
            withIntermediateDirectories: true
        )

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", RemoteDirectoryLookup.script(for: root.path)]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let listing = try RemoteDirectoryLookup.parse(
            String(data: data, encoding: .utf8) ?? ""
        )
        XCTAssertEqual(
            listing.directories.map { ($0 as NSString).lastPathComponent },
            ["alpha", "Beta"]
        )
    }

    /// A host that reaches its checkout through a link (/srv/app ->
    /// /mnt/data/app) must still see the folder. A link to a file, and one to
    /// nothing at all, are not folders and stay out.
    func testRemoteDirectoryLookupListsSymlinkedFoldersButNotOtherLinks() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh links-\(UUID().uuidString)")
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh target-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: elsewhere)
        }
        try FileManager.default.createDirectory(
            at: elsewhere, withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("real"), withIntermediateDirectories: true
        )
        let plainFile = root.appendingPathComponent("note.txt")
        try Data("x".utf8).write(to: plainFile)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("shared"), withDestinationURL: elsewhere
        )
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("file-link"), withDestinationURL: plainFile
        )
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("dangling"),
            withDestinationURL: root.appendingPathComponent("gone")
        )

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", RemoteDirectoryLookup.script(for: root.path)]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let listing = try RemoteDirectoryLookup.parse(
            String(data: data, encoding: .utf8) ?? ""
        )
        XCTAssertEqual(
            listing.directories.map { ($0 as NSString).lastPathComponent },
            ["real", "shared"]
        )
    }

    func testRemoteDirectoryMatchesArePrefixFilteredAndBounded() {
        XCTAssertEqual(
            RemoteDirectoryLookup.matches(
                ["/srv/demo", "/srv/Delta", "/srv/other"],
                prefix: "de",
                limit: 1
            ),
            ["/srv/demo"]
        )
    }

    func testRemoteDirectorySelectionMeaningMatchesEveryProjectSource() {
        XCTAssertEqual(
            RemoteDirectoryLookup.selectedPath(
                sourceKind: .existingFolder,
                folder: "/srv/projects/existing",
                projectName: "ignored"
            ),
            "/srv/projects/existing"
        )
        for sourceKind in [ProjectSourceKind.clone, .empty] {
            XCTAssertEqual(
                RemoteDirectoryLookup.selectedPath(
                    sourceKind: sourceKind,
                    folder: "/srv/projects",
                    projectName: "demo"
                ),
                "/srv/projects/demo"
            )
        }
    }

    func testExistingFolderSharesAgentsUntilItIsKnownToBeAGitWorkTree() {
        XCTAssertTrue(NewProjectView.agentsMustShareFolder(
            sourceKind: .existingFolder, gitURL: "", folderIsGitWorkTree: false
        ))
        XCTAssertFalse(NewProjectView.agentsMustShareFolder(
            sourceKind: .existingFolder, gitURL: "", folderIsGitWorkTree: true
        ))
        XCTAssertFalse(NewProjectView.agentsMustShareFolder(
            sourceKind: .existingFolder,
            gitURL: "git@github.com:org/repo.git",
            folderIsGitWorkTree: false
        ))
        for sourceKind in [ProjectSourceKind.clone, .empty] {
            XCTAssertFalse(NewProjectView.agentsMustShareFolder(
                sourceKind: sourceKind, gitURL: "", folderIsGitWorkTree: false
            ))
        }
    }

    func testGitFolderLookupQuotesThePath() {
        let script = RemoteDirectoryLookup.gitFolderStateScript(for: "/srv/team's app")
        XCTAssertTrue(script.contains("p='/srv/team'\\''s app'"))
        XCTAssertTrue(script.contains("git rev-parse --show-toplevel"))
    }

    /// Only a repository's own top level with a commit can give agents
    /// worktrees; the sheet used to accept anything inside a work tree, and
    /// creation then stopped on a repository with no commit.
    func testGitFolderLookupTellsRepositoriesFromFoldersThatCannotHaveWorktreesInSh() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh git lookup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = root.appendingPathComponent("repo")
        let nested = repository.appendingPathComponent("Sources")
        let linkedWorktree = root.appendingPathComponent("repo-agent")
        let plain = root.appendingPathComponent("plain")
        for directory in [nested, plain] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
        }
        try runGit(["init", "-q"], in: repository)
        try runGit([
            "-c", "user.name=term-mesh", "-c", "user.email=term-mesh@local",
            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
            "commit", "-q", "--allow-empty", "-m", "init",
        ], in: repository)
        try runGit(["worktree", "add", "-q", "--detach", linkedWorktree.path], in: repository)

        let unborn = root.appendingPathComponent("unborn")
        try FileManager.default.createDirectory(at: unborn, withIntermediateDirectories: true)
        try runGit(["init", "-q"], in: unborn)
        XCTAssertEqual(try gitFolderLookup(repository.path), .repository)
        XCTAssertEqual(try gitFolderLookup(linkedWorktree.path), .repository)
        XCTAssertEqual(try gitFolderLookup(nested.path), .insideRepository(root: repository.path),
                       "the outer repository in the spelling the folder was entered with")
        XCTAssertEqual(try gitFolderLookup(unborn.path), .noCommits)
        XCTAssertEqual(try gitFolderLookup(plain.path), .notRepository)
        XCTAssertEqual(try gitFolderLookup(root.appendingPathComponent("missing").path), .notRepository)

        // `elsewhere/Sources` is a link to `repo/Sources`: the typed path ends
        // like the resolved one, but `elsewhere` is not the repository.
        let elsewhere = root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: elsewhere.appendingPathComponent("Sources"), withDestinationURL: nested
        )
        guard case .insideRepository(let shown)? = try gitFolderLookup(
            elsewhere.appendingPathComponent("Sources").path
        ) else { return XCTFail("a link into the repository is inside it") }
        XCTAssertNotEqual(shown, elsewhere.path, "a folder that is not the repository")
        XCTAssertEqual(shown.hasSuffix("/repo"), true, shown)
    }

    func testOnlyARepositoryTopLevelHasNoSharedFolderReason() {
        XCTAssertNil(RemoteDirectoryLookup.GitFolderState.repository.sharedFolderReason)
        for state: RemoteDirectoryLookup.GitFolderState in [
            .noCommits, .insideRepository(root: "/srv/app"), .notRepository,
        ] {
            XCTAssertNotNil(state.sharedFolderReason, "\(state)")
        }
    }

    func testGitFolderStateParsingNeedsEveryField() {
        XCTAssertEqual(RemoteDirectoryLookup.gitFolderState(""), .notRepository)
        XCTAssertEqual(RemoteDirectoryLookup.gitFolderState("top=/a\nhere=/a\nhead=yes\n"), .repository)
        XCTAssertEqual(RemoteDirectoryLookup.gitFolderState("top=/a\nhere=/a\nhead=no\n"), .noCommits)
        XCTAssertEqual(RemoteDirectoryLookup.gitFolderState("top=/a\nhere=/a/b\nhead=yes\n"),
                       .insideRepository(root: "/a"))
        XCTAssertEqual(RemoteDirectoryLookup.gitFolderState("top=/a\n"), .notRepository)
    }

    func testTheOuterRepositoryUsesTheLookupsSpellingWhenItHasOne() {
        let state = { RemoteDirectoryLookup.gitFolderState($0) }
        XCTAssertEqual(state("top=/private/tmp/a\nhere=/private/tmp/a/b\nhead=yes\nshown=/tmp/a\n"),
                       .insideRepository(root: "/tmp/a"))
        XCTAssertEqual(state("top=/private/tmp/a\nhere=/private/tmp/a/b\nhead=yes\nshown=\n"),
                       .insideRepository(root: "/private/tmp/a"))
        XCTAssertEqual(state("top=/a\nhere=/a/b\nhead=yes\n"), .insideRepository(root: "/a"))
    }

    private func runGit(_ arguments: [String], in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " "))")
    }

    private func gitFolderLookup(_ path: String) throws -> RemoteDirectoryLookup.GitFolderState? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", RemoteDirectoryLookup.gitFolderStateScript(for: path)]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return RemoteDirectoryLookup.gitFolderState(String(data: data, encoding: .utf8) ?? "")
    }
}

final class CreationBlockerTests: XCTestCase {
    func test_only_problems_mark_a_step_and_an_unfilled_field_does_not() {
        let blockers = [
            CreationBlocker(step: .project, message: "Enter a repository URL.", kind: .incomplete),
            CreationBlocker(step: .team, message: "mac-sub is not connected yet."),
        ]

        XCTAssertEqual(CreationBlocker.flaggedSteps(blockers), [.team])
    }

    func test_a_branch_warning_marks_its_step_but_leaves_create_on() {
        let warning = CreationBlocker(
            step: .project, message: "relase is not a branch of this repository.", kind: .warning
        )

        XCTAssertFalse(warning.blocksCreate)
        XCTAssertEqual(CreationBlocker.flaggedSteps([warning]), [.project])
        XCTAssertNil(CreationBlocker.footerMessage(error: nil, blockers: [warning]))
    }

    func test_footer_names_the_error_first_then_the_first_problem_never_an_unfilled_field() {
        let blockers = [
            CreationBlocker(step: .project, message: "Choose a folder.", kind: .incomplete),
            CreationBlocker(step: .project, message: "This folder holds another repository."),
            CreationBlocker(step: .team, message: "mac-sub is not connected yet."),
        ]

        XCTAssertEqual(
            CreationBlocker.footerMessage(error: "Clone failed.", blockers: blockers),
            "Clone failed."
        )
        XCTAssertEqual(
            CreationBlocker.footerMessage(error: nil, blockers: blockers),
            "This folder holds another repository."
        )
        XCTAssertNil(CreationBlocker.footerMessage(error: nil, blockers: [blockers[0]]))
    }
}

/// The blockers the sheet shows, computed from its inputs the way the sheet
/// does rather than built by hand.
final class CreationBlockerCollectionTests: XCTestCase {
    private func inputs(
        sourceKind: ProjectSourceKind = .clone,
        branch: String = "",
        presence: RepositoryBranchLookup.Presence = .unknown
    ) -> CreationBlocker.Inputs {
        CreationBlocker.Inputs(
            sourceKind: sourceKind, branch: branch, branchPresence: presence,
            gitURL: "https://example.com/o/r.git", directory: "/p/r", projectName: "r"
        )
    }

    func test_a_filled_form_has_no_blocker() {
        XCTAssertEqual(CreationBlocker.collect(inputs()), [])
    }

    func test_a_branch_the_repository_lacks_warns_on_the_project_step_and_leaves_create_on() {
        let presence = RepositoryBranchLookup.presence(of: "relase", in: ["main", "release"], loading: false)
        XCTAssertEqual(presence, .missing)

        let blockers = CreationBlocker.collect(inputs(branch: "relase", presence: presence))

        XCTAssertEqual(blockers, [CreationBlocker(
            step: .project, message: "relase is not a branch of this repository.", kind: .warning
        )])
        XCTAssertFalse(blockers.contains(where: \.blocksCreate))
        XCTAssertEqual(CreationBlocker.flaggedSteps(blockers), [.project])
    }

    func test_the_branch_check_only_speaks_when_it_can_answer() {
        XCTAssertEqual(RepositoryBranchLookup.presence(of: "MAIN", in: ["main"], loading: false), .exists)
        XCTAssertEqual(RepositoryBranchLookup.presence(of: "x", in: ["main"], loading: true), .unknown)
        XCTAssertEqual(RepositoryBranchLookup.presence(of: "x", in: [], loading: false), .unknown)
        XCTAssertEqual(RepositoryBranchLookup.presence(of: "  ", in: ["main"], loading: false), .unknown)
        // A missing branch matters only to a clone: other sources check none out.
        XCTAssertEqual(
            CreationBlocker.collect(inputs(sourceKind: .existingFolder, branch: "x", presence: .missing)), []
        )
    }

    func test_a_taken_name_blocks_on_the_project_step_and_brings_the_sheet_there() {
        var input = inputs()
        input.projectConflict = "A Project named r is already open."

        let blockers = CreationBlocker.collect(input)

        XCTAssertEqual(blockers.map(\.step), [.project])
        XCTAssertTrue(blockers[0].blocksCreate)
        XCTAssertEqual(NewProjectStep.review.afterNameConflictChange(blocks: true), .project)
        XCTAssertEqual(NewProjectStep.team.afterNameConflictChange(blocks: true), .project)
        XCTAssertEqual(NewProjectStep.review.afterNameConflictChange(blocks: false), .review)
    }

    func test_only_a_folder_that_looks_like_a_repository_warns_about_sharing() {
        var nested = inputs(sourceKind: .existingFolder)
        nested.sharedFolderReason = "Agents share this folder: it is inside the repository at /p."
        nested.folderState = .insideRepository(root: "/p")
        var plain = nested
        plain.folderState = .notRepository

        XCTAssertEqual(CreationBlocker.collect(nested).map(\.kind), [.warning])
        XCTAssertEqual(CreationBlocker.collect(plain), [])
    }

    func test_a_placement_problem_is_shown_on_the_step_that_fixes_it() {
        var input = inputs()
        input.placement = (.team, "mac-sub is not connected yet.")
        input.remoteMemberCannotStayRunning = true

        XCTAssertEqual(CreationBlocker.collect(input).map(\.step), [.team, .team])
    }

    private func row(_ role: String, cli: String, on hostKey: String?) -> TeamAgentRow {
        var row = TeamAgentRow(preset: AgentRolePreset(name: role, cli: cli, model: ""), customInstructions: "")
        row.hostKey = hostKey
        return row
    }

    private func remoteHost(_ id: String, binDirs: [String] = [], launchable: Bool) -> HostEntry {
        let endpoint = PeerHostEndpointProvenance(
            sshTarget: "root@\(id)", port: nil, identityFile: nil, remoteSocket: "/tmp/peer.sock"
        )
        var host = HostEntry(
            id: id, displayName: id, connectionState: .connected, workspaces: [],
            activeSockPath: "/tmp/active.sock", sshTarget: "root@\(id)",
            remoteSockPath: "/tmp/peer.sock", sshPort: nil, identityFile: nil,
            profileID: nil, configuredEndpoint: endpoint
        )
        if launchable {
            XCTAssertTrue(host.acceptAuthenticatedHostCLIBinDirs(binDirs, provenance: endpoint))
        }
        return host
    }

    func test_the_cli_check_asks_only_machines_in_use_once_they_are_launchable() {
        let ready = remoteHost("box", launchable: true)
        let preparing = remoteHost("slow", launchable: false)
        let unused = remoteHost("idle", launchable: true)
        XCTAssertTrue(preparing.isConnected, "connected before its bin dirs land")

        let asked = RemoteCLICheck.hostsToAsk(
            leaderHostKey: "slow",
            rows: [row("reviewer", cli: "codex", on: "box"), row("executor", cli: "claude", on: nil)],
            hosts: [ready, preparing, unused]
        )
        XCTAssertEqual(asked.map(\.id), ["box"])
    }

    func test_the_cli_answer_is_asked_again_when_the_machine_reports_other_bin_dirs() {
        let before = remoteHost("box", binDirs: ["/opt/a/bin"], launchable: true)
        let after = remoteHost("box", binDirs: ["/opt/b/bin"], launchable: true)
        let same = remoteHost("box", binDirs: ["/opt/a/bin"], launchable: true)
        let other = remoteHost("box2", binDirs: ["/opt/a/bin"], launchable: true)

        XCTAssertNotEqual(RemoteCLICheck.cacheKey(before), RemoteCLICheck.cacheKey(after))
        XCTAssertNotEqual(RemoteCLICheck.cacheKey(before), RemoteCLICheck.cacheKey(other))
        XCTAssertEqual(RemoteCLICheck.cacheKey(before), RemoteCLICheck.cacheKey(same))
    }

    func test_a_cli_a_remote_machine_lacks_warns_on_the_team_step_against_its_plan_row() {
        let reviewer = row("reviewer", cli: "codex", on: "box")
        let local = row("executor", cli: "gemini", on: nil)
        let missing = RemoteCLICheck.missing(
            leaderCLI: "claude", leaderHostKey: "box", rows: [reviewer, local],
            availability: ["box": .init(leader: ["codex"], member: ["claude"])],
            hostName: { $0 == "box" ? "linux-box" : $0 }
        )

        XCTAssertEqual(missing, [
            .init(stepID: ProjectBootStep.leaderID,
                  message: "claude is not installed on linux-box, where the leader runs."),
            .init(stepID: ProjectBootStep.agentID(rowID: reviewer.id),
                  message: "codex is not installed on linux-box, where reviewer runs."),
        ])
        var input = inputs()
        input.missingRemoteCLIs = missing
        let blockers = CreationBlocker.collect(input)
        XCTAssertEqual(blockers.map(\.step), [.team, .team])
        XCTAssertFalse(blockers.contains(where: \.blocksCreate), "the check can be wrong; Create stays on")
    }

    func test_the_remote_cli_check_says_nothing_it_was_not_told() {
        let agent = row("executor", cli: "", on: "box")
        func missing(_ availability: [String: TeamOrchestrator.RemoteCLIAvailability],
                     leader: String = "repl") -> [RemoteCLICheck.Missing] {
            RemoteCLICheck.missing(leaderCLI: leader, leaderHostKey: "box", rows: [agent],
                                   availability: availability, hostName: { $0 })
        }
        // Not asked yet, and a check that did not finish.
        XCTAssertEqual(missing([:], leader: "codex"), [])
        XCTAssertEqual(missing(["box": .init(leader: nil, member: nil)], leader: "codex"), [])
        // A manual console runs no CLI; an empty CLI is Claude.
        XCTAssertEqual(missing(["box": .init(leader: [], member: ["claude"])]), [])
        XCTAssertEqual(missing(["box": .init(leader: [], member: [])]).map(\.message),
                       ["claude is not installed on box, where executor runs."])
    }

    @MainActor
    func test_the_cli_answer_needs_each_check_to_finish() {
        let both = TeamOrchestrator.parseRemoteCLIAvailability("""
        Last login: today
        __TERMMESH_LEADER_CLI__=codex
        __TERMMESH_LEADER_CLI__=not-a-cli

        __TERMMESH_LEADER_CLI_DONE__
        __TERMMESH_MEMBER_CLI__=codex
        __TERMMESH_MEMBER_CLI__=claude

        __TERMMESH_MEMBER_CLI_DONE__
        """)
        XCTAssertEqual(both, .init(leader: ["codex"], member: ["codex", "claude"]))

        let loginShellFailed = TeamOrchestrator.parseRemoteCLIAvailability("""
        __TERMMESH_LEADER_CLI__=codex

        __TERMMESH_LEADER_CLI_DONE__
        """)
        XCTAssertEqual(loginShellFailed, .init(leader: ["codex"], member: nil))
    }

    /// The probe as a machine runs it: a fake `codex` on PATH, `/bin/sh` as
    /// the login shell, then a login shell that cannot start.
    @MainActor
    func test_the_cli_probe_finds_a_cli_on_path_in_both_shells() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh cli probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        // `$HOME/.local/bin` is one of the directories the prologue adds,
        // as an installer would have put it there.
        let bin = root.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let codex = bin.appendingPathComponent("codex")
        try "#!/bin/sh\n".write(to: codex, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex.path)

        func run(shell: String) throws -> TeamOrchestrator.RemoteCLIAvailability {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", TeamOrchestrator.remoteCLIAvailabilityProbe(hostBinDirs: [])]
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path, "SHELL": shell]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return TeamOrchestrator.parseRemoteCLIAvailability(String(data: data, encoding: .utf8) ?? "")
        }

        let answer = try run(shell: "/bin/sh")
        XCTAssertEqual(answer.leader?.contains("codex"), true)
        XCTAssertEqual(answer.member?.contains("codex"), true)

        let broken = try run(shell: root.appendingPathComponent("no-such-shell").path)
        XCTAssertEqual(broken.leader?.contains("codex"), true)
        XCTAssertNil(broken.member, "a login shell that never ran is not an answer")
    }
}

final class ProjectBootStepGroupingTests: XCTestCase {
    private func step(_ id: String, _ order: Int, _ status: ProjectBootStep.Status = .pending) -> ProjectBootStep {
        ProjectBootStep(id: id, order: order, title: id, detail: "", command: nil, status: status)
    }

    func test_steps_group_into_folders_team_and_cleanup_in_run_order() {
        let steps = [
            step("rollback:t1", 9_000),
            step("agent:b", 2_001),
            step("leader", 1_000),
            step("checkout:host-a:/srv/demo", 1),
            step("agent:a", 2_000),
            step("checkout:local:/tmp/demo", 0),
        ]

        let sections = ProjectBootStep.sections(steps)

        XCTAssertEqual(sections.map(\.phase), [.folders, .team, .cleanup])
        XCTAssertEqual(sections[0].steps.map(\.id), ["checkout:local:/tmp/demo", "checkout:host-a:/srv/demo"])
        XCTAssertEqual(sections[1].steps.map(\.id), ["leader", "agent:a", "agent:b"])
        XCTAssertEqual(sections[1].steps.map(\.isSubstep), [false, true, true])
    }

    func test_a_phase_with_no_steps_is_left_out() {
        XCTAssertEqual(ProjectBootStep.sections([step("leader", 1_000)]).map(\.phase), [.team])
        XCTAssertTrue(ProjectBootStep.sections([]).isEmpty)
    }

    func test_progress_counts_running_steps_as_half_and_failures_as_done() {
        XCTAssertEqual(ProjectBootStep.progressFraction([]), 0)
        XCTAssertEqual(ProjectBootStep.progressFraction([
            step("checkout:local:/x", 0, .completed),
            step("leader", 1_000, .running),
            step("agent:a", 2_000, .failed("no")),
            step("agent:b", 2_001),
        ]), 2.5 / 4)
    }

    func test_section_counts_only_completed_steps() {
        let section = ProjectBootStep.sections([
            step("leader", 1_000, .completed),
            step("agent:a", 2_000, .running),
        ])[0]
        XCTAssertEqual(section.completedCount, 1)
    }
}
