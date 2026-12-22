import XCTest
import PeerProto

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class PeerProjectBootstrapTests: XCTestCase {
    func testGUIAndDaemonRostersKeepIndependentIdentityAndFreshness() throws {
        var gui = RemoteTeamSummary(name: "same", teamUUID: "uuid", workingDirectory: "/tmp",
                                    projectRootPath: nil, agentNames: [], projectID: "team:uuid")
        gui.isGUILive = true
        let durable = RemoteTeamSummary(name: "same", teamUUID: "uuid", workingDirectory: "/tmp",
                                        projectRootPath: nil, agentNames: [], projectID: "team:uuid")
        XCTAssertNotEqual(gui.id, durable.id)
        let both = try XCTUnwrap(RemoteHostStore.mergeProjectRosters(previous: [], gui: [gui], durable: [durable]))
        XCTAssertEqual(both.count, 2)
        let failedGUI = try XCTUnwrap(RemoteHostStore.mergeProjectRosters(previous: both, gui: nil, durable: []))
        XCTAssertEqual(failedGUI.count, 1)
        XCTAssertTrue(failedGUI[0].isGUILive)
        XCTAssertFalse(failedGUI[0].rosterVerified)
        let failedDaemon = try XCTUnwrap(RemoteHostStore.mergeProjectRosters(previous: both, gui: [], durable: nil))
        XCTAssertEqual(failedDaemon.count, 1)
        XCTAssertFalse(failedDaemon[0].isGUILive)
        XCTAssertFalse(failedDaemon[0].rosterVerified)
        XCTAssertNil(RemoteHostStore.mergeProjectRosters(previous: both, gui: nil, durable: nil))
    }

    func test_lateRemoteAgentCheckoutPlanIsDistinctFromRequestedCheckout() {
        let requested = "/app/tm-projects/term-mesh-reviewer-260729-c741"
        let plan = TeamOrchestrator.lateRemoteAgentCheckoutPlan(
            primaryRepository: "/app/tm-projects/term-mesh",
            agentName: "fixer",
            instanceTag: "260729-b4c7"
        )

        XCTAssertEqual(plan.agentCheckouts.count, 1)
        XCTAssertNotEqual(plan.agentCheckouts[0].path, requested)
        XCTAssertEqual(plan.agentCheckouts[0].path, "/app/tm-projects/term-mesh-fixer-260729-b4c7")
        XCTAssertEqual(plan.agentCheckouts[0].branch, "agent/fixer-260729-b4c7")
    }

    func test_remoteWorkingDirectoryRequiresHostResolvedPath() throws {
        XCTAssertEqual(
            try TeamOrchestrator.requiredRemoteWorkingDirectory(
                "  /srv/project  ",
                hostKey: "ssh:builder"
            ),
            "/srv/project"
        )

        for path: String? in [nil, "", "   "] {
            XCTAssertThrowsError(
                try TeamOrchestrator.requiredRemoteWorkingDirectory(
                    path,
                    hostKey: "ssh:builder"
                )
            ) { error in
                let message = String(describing: error)
                XCTAssertTrue(message.contains("ssh:builder"))
                XCTAssertTrue(message.contains("path"))
                XCTAssertTrue(message.contains("--dir <remote-path>"))
            }
        }
    }

    private func row(
        _ name: String,
        hostKey: String?,
        directory: String = ""
    ) -> TeamAgentRow {
        TeamAgentRow(
            preset: AgentRolePreset(
                id: UUID(),
                name: name,
                displayName: name.capitalized,
                cli: "claude",
                model: "sonnet",
                color: "blue",
                instructions: "",
                isBuiltIn: false
            ),
            customInstructions: "",
            hostKey: hostKey,
            hostDirectory: directory
        )
    }

    func test_isolated_agents_each_get_their_own_checkout_and_branch() {
        let plan = PeerProjectBootstrap.plan(
            projectRoot: "/app/tm-projects",
            projectName: "myproj",
            agents: ["executor", "architect"],
            isolateAgents: true
        )
        XCTAssertEqual(plan.primaryPath, "/app/tm-projects/myproj")
        XCTAssertEqual(
            plan.agentCheckouts.map(\.path),
            ["/app/tm-projects/myproj-executor", "/app/tm-projects/myproj-architect"]
        )
        // Distinct branches, because two agents starting from the same one is
        // the collision this exists to prevent.
        XCTAssertEqual(plan.agentCheckouts.map(\.branch), ["agent/executor", "agent/architect"])
    }

    func test_sharing_puts_everyone_in_the_project_itself() {
        let plan = PeerProjectBootstrap.plan(
            projectRoot: "/app/tm-projects",
            projectName: "myproj",
            agents: ["executor", "architect"],
            isolateAgents: false
        )
        XCTAssertEqual(Set(plan.agentCheckouts.map(\.path)), ["/app/tm-projects/myproj"])
    }

    func test_placements_group_source_local_member_and_remote_leader() throws {
        let source = ProjectSource(
            hostKey: "ssh:jw-server",
            projectPath: "/app/tm-projects/bloom",
            gitURL: "git@github.com:org/bloom.git",
            isolateAgents: true,
            kind: .clone
        )
        let rows = [
            row("executor", hostKey: "ssh:jw-server", directory: "/app/tm-projects/bloom"),
            row("architect", hostKey: nil),
        ]

        let placements = try PeerProjectBootstrap.placements(
            source: source,
            rows: rows,
            leaderHostKey: "ssh:mac-sub",
            localProjectsRoot: "/Users/me/work"
        ) { hostKey in
            hostKey == "ssh:mac-sub" ? "/Users/sub/work/bloom" : nil
        }

        XCTAssertEqual(placements, [
            .init(
                hostKey: "ssh:jw-server",
                projectPath: "/app/tm-projects/bloom",
                agentIndices: [0],
                includesLeader: false,
                isSource: true
            ),
            .init(
                hostKey: nil,
                projectPath: "/Users/me/work/bloom",
                agentIndices: [1],
                includesLeader: false,
                isSource: false
            ),
            .init(
                hostKey: "ssh:mac-sub",
                projectPath: "/Users/sub/work/bloom",
                agentIndices: [],
                includesLeader: true,
                isSource: false
            ),
        ])
    }

    func test_placements_keep_explicit_agent_folders_on_each_host() throws {
        let source = ProjectSource(
            hostKey: nil,
            projectPath: "/Users/me/work/bloom",
            gitURL: "git@github.com:org/bloom.git",
            isolateAgents: true,
            kind: .clone
        )
        let rows = [
            row("executor", hostKey: "ssh:a", directory: "/srv/a/bloom"),
            row("architect", hostKey: "ssh:b", directory: "/opt/projects/bloom"),
        ]

        let placements = try PeerProjectBootstrap.placements(
            source: source,
            rows: rows,
            leaderHostKey: nil,
            localProjectsRoot: "/Users/me/work",
            additionalRemoteProjectPath: { _ in nil }
        )

        XCTAssertEqual(placements.map(\.hostKey), [nil, "ssh:a", "ssh:b"])
        XCTAssertEqual(
            placements.map(\.projectPath),
            ["/Users/me/work/bloom", "/srv/a/bloom", "/opt/projects/bloom"]
        )
        XCTAssertEqual(placements.map(\.agentIndices), [[], [0], [1]])
        XCTAssertTrue(placements[0].includesLeader)
    }

    func test_placements_group_multiple_agents_on_the_same_peer() throws {
        let source = ProjectSource(
            hostKey: nil,
            projectPath: "/Users/me/work/bloom",
            gitURL: "git@github.com:org/bloom.git",
            isolateAgents: true,
            kind: .clone
        )
        let rows = [
            row("executor", hostKey: "ssh:jw-server", directory: "/app/tm-projects/bloom"),
            row("architect", hostKey: "ssh:jw-server", directory: "/app/tm-projects/bloom"),
        ]

        let placements = try PeerProjectBootstrap.placements(
            source: source,
            rows: rows,
            leaderHostKey: nil,
            localProjectsRoot: "/Users/me/work",
            additionalRemoteProjectPath: { _ in nil }
        )

        XCTAssertEqual(placements.count, 2)
        XCTAssertEqual(placements[1].hostKey, "ssh:jw-server")
        XCTAssertEqual(placements[1].projectPath, "/app/tm-projects/bloom")
        XCTAssertEqual(placements[1].agentIndices, [0, 1])
    }

    func test_placements_require_a_folder_for_an_additional_peer() {
        let source = ProjectSource(
            hostKey: nil,
            projectPath: "/Users/me/work/bloom",
            gitURL: "",
            isolateAgents: false,
            kind: .empty
        )

        XCTAssertThrowsError(
            try PeerProjectBootstrap.placements(
                source: source,
                rows: [row("executor", hostKey: "ssh:unknown")],
                leaderHostKey: nil,
                localProjectsRoot: "/Users/me/work",
                additionalRemoteProjectPath: { _ in nil }
            )
        ) { error in
            XCTAssertEqual(
                error as? PeerProjectBootstrap.PlacementError,
                .missingProjectPath(hostKey: "ssh:unknown")
            )
        }
    }

    func test_creates_each_agent_as_a_worktree_of_the_primary_copy() {
        let plan = PeerProjectBootstrap.plan(
            projectRoot: "/app/p", projectName: "x", agents: ["a"], isolateAgents: true
        )
        let script = PeerProjectBootstrap.script(for: plan, gitURL: "git@github.com:org/x.git")
        let text = try! XCTUnwrap(script)
        XCTAssertTrue(
            text.contains(
                "GIT_SSH_COMMAND='ssh -o BatchMode=yes "
                    + "-o StrictHostKeyChecking=accept-new' "
                    + "git clone 'git@github.com:org/x.git' '/app/p/x'"
            )
        )
        // The network and credentials are needed once; agent checkouts share
        // objects safely through Git's first-class worktree mechanism.
        XCTAssertTrue(
            text.contains(
                "git -C '/app/p/x' worktree add -b 'agent/a' '/app/p/x-a' HEAD"
            )
        )
        XCTAssertFalse(text.contains("git clone '/app/p/x'"))
    }

    func test_selected_repository_branch_is_cloned_before_worktrees_are_created() {
        let plan = PeerProjectBootstrap.plan(
            projectRoot: "/app/p", projectName: "x", agents: ["a"], isolateAgents: true
        )
        let text = try! XCTUnwrap(
            PeerProjectBootstrap.script(
                for: plan,
                gitURL: "git@github.com:org/x.git",
                gitBranch: "release/v2"
            )
        )

        XCTAssertTrue(
            text.contains(
                "git clone --branch 'release/v2' "
                    + "'git@github.com:org/x.git' '/app/p/x'"
            )
        )
        XCTAssertTrue(
            text.contains(
                "git -C '/app/p/x' worktree add -b 'agent/a' '/app/p/x-a' HEAD"
            )
        )
    }

    func test_running_it_twice_is_running_it_once() {
        let plan = PeerProjectBootstrap.plan(
            projectRoot: "/app/p", projectName: "x", agents: ["a"], isolateAgents: true
        )
        let text = try! XCTUnwrap(PeerProjectBootstrap.script(for: plan, gitURL: "u"))
        // Every step is guarded on its own result already existing.
        XCTAssertTrue(text.contains("if tm_is_repo_root '/app/p/x'; then"))
        XCTAssertTrue(text.contains("git -C '/app/p/x-a' rev-parse --git-dir"))
        // A branch left over from a previous run is the normal second visit.
        XCTAssertTrue(text.contains("show-ref --verify --quiet refs/heads/'agent/a'"))
        XCTAssertTrue(text.contains("worktree add '/app/p/x-a' 'agent/a'"))
    }

    func test_failed_bootstrap_rolls_back_owned_artifacts_and_preserves_existing_targets() throws {
        let root = try Self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let primary = (root as NSString).appendingPathComponent("x")
        let first = (root as NSString).appendingPathComponent("x-a")
        let existing = (root as NSString).appendingPathComponent("x-b")
        try FileManager.default.createDirectory(
            atPath: primary,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: existing,
            withIntermediateDirectories: true
        )
        let marker = (existing as NSString).appendingPathComponent("keep.txt")
        XCTAssertTrue(FileManager.default.createFile(atPath: marker, contents: Data("keep".utf8)))
        XCTAssertEqual(Self.shellStatus("git -C \(Self.quoted(primary)) init -q"), 0)
        XCTAssertEqual(
            Self.shellStatus(
                "git -C \(Self.quoted(primary)) -c user.name=test "
                    + "-c user.email=test@example.invalid commit --allow-empty -qm initial"
            ),
            0
        )

        let plan = PeerProjectBootstrap.Plan(
            primaryPath: primary,
            agentCheckouts: [
                (agent: "a", path: first, branch: "agent/a"),
                (agent: "b", path: existing, branch: "agent/b"),
            ]
        )
        let text = try XCTUnwrap(
            PeerProjectBootstrap.script(for: plan, gitURL: nil, sourceKind: .existingFolder)
        )
        XCTAssertTrue(text.contains("trap tm_rollback EXIT"))
        XCTAssertNotEqual(Self.shellStatus(text), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker))
        XCTAssertTrue(FileManager.default.fileExists(atPath: (primary as NSString).appendingPathComponent(".git")))
        XCTAssertNotEqual(
            Self.shellStatus(
                "git -C \(Self.quoted(primary)) show-ref --verify --quiet refs/heads/\(Self.quoted("agent/a"))"
            ),
            0
        )
    }

    func test_bootstrap_rollback_is_emitted_in_reverse_creation_order() throws {
        let plan = PeerProjectBootstrap.plan(
            projectRoot: "/app/p",
            projectName: "x",
            agents: ["a", "b"],
            isolateAgents: true
        )
        let text = try XCTUnwrap(PeerProjectBootstrap.script(for: plan, gitURL: "u"))
        let second = try XCTUnwrap(text.range(of: "worktree remove --force '/app/p/x-b'"))
        let first = try XCTUnwrap(text.range(of: "worktree remove --force '/app/p/x-a'"))
        let primary = try XCTUnwrap(text.range(of: "else rm -rf -- '/app/p/x'; fi; fi"))
        XCTAssertLessThan(second.lowerBound, first.lowerBound)
        XCTAssertLessThan(first.lowerBound, primary.lowerBound)
    }

    func test_failed_bootstrap_restores_a_preexisting_unborn_repository() throws {
        let root = try Self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let primary = (root as NSString).appendingPathComponent("x")
        let blockedWorktree = (root as NSString).appendingPathComponent("x-a")
        try FileManager.default.createDirectory(
            atPath: primary,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: blockedWorktree,
            withIntermediateDirectories: true
        )
        XCTAssertTrue(FileManager.default.createFile(
            atPath: (blockedWorktree as NSString).appendingPathComponent("keep.txt"),
            contents: Data("keep".utf8)
        ))
        XCTAssertEqual(Self.shellStatus("git -C \(Self.quoted(primary)) init -q"), 0)

        let plan = PeerProjectBootstrap.Plan(
            primaryPath: primary,
            agentCheckouts: [(agent: "a", path: blockedWorktree, branch: "agent/a")]
        )
        let text = try XCTUnwrap(
            PeerProjectBootstrap.script(for: plan, gitURL: nil, sourceKind: .empty)
        )
        XCTAssertNotEqual(Self.shellStatus(text), 0)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: (primary as NSString).appendingPathComponent(".git")
        ))
        XCTAssertNotEqual(
            Self.shellStatus("git -C \(Self.quoted(primary)) rev-parse --verify HEAD"),
            0,
            "the initial commit created by the failed run must be removed"
        )
    }

    func test_empty_project_initializes_and_commits_before_adding_worktrees() {
        let plan = PeerProjectBootstrap.plan(
            projectRoot: "/app/p", projectName: "x", agents: ["a"], isolateAgents: true
        )
        let text = try! XCTUnwrap(
            PeerProjectBootstrap.script(for: plan, gitURL: nil, sourceKind: .empty)
        )

        let initRange = try! XCTUnwrap(text.range(of: "git -C '/app/p/x' init"))
        let commitRange = try! XCTUnwrap(text.range(of: "commit --allow-empty"))
        let worktreeRange = try! XCTUnwrap(text.range(of: "worktree add"))
        XCTAssertLessThan(initRange.lowerBound, commitRange.lowerBound)
        XCTAssertLessThan(commitRange.lowerBound, worktreeRange.lowerBound)
    }

    func test_duplicate_agent_roles_receive_unique_paths_and_branches() {
        let plan = PeerProjectBootstrap.plan(
            projectRoot: "/app/p",
            projectName: "x",
            agents: ["executor", "executor"],
            isolateAgents: true
        )

        XCTAssertEqual(
            plan.agentCheckouts.map(\.path),
            ["/app/p/x-executor", "/app/p/x-executor-2"]
        )
        XCTAssertEqual(
            plan.agentCheckouts.map(\.branch),
            ["agent/executor", "agent/executor-2"]
        )
    }

    func test_instance_tag_makes_each_creations_checkouts_unique() {
        let plan = PeerProjectBootstrap.plan(
            projectRoot: "/app/p",
            projectName: "x",
            agents: ["executor", "executor"],
            isolateAgents: true,
            instanceTag: "260728-a3f2"
        )

        XCTAssertEqual(
            plan.agentCheckouts.map(\.path),
            ["/app/p/x-executor-260728-a3f2", "/app/p/x-executor-2-260728-a3f2"]
        )
        XCTAssertEqual(
            plan.agentCheckouts.map(\.branch),
            ["agent/executor-260728-a3f2", "agent/executor-2-260728-a3f2"]
        )
        // The primary is the project itself — instance tags are for the
        // temporary stations only.
        XCTAssertEqual(plan.primaryPath, "/app/p/x")
    }

    func test_instance_tag_format_is_date_dash_hex() {
        let tag = PeerProjectBootstrap.makeInstanceTag(
            now: Date(timeIntervalSince1970: 1_785_000_000) // 2026-07-25 UTC
        )
        // yyMMdd-xxxx: 6 digits, dash, 4 hex. The date half depends on the
        // machine's zone, so assert shape rather than the exact day.
        XCTAssertEqual(tag.count, 11)
        let parts = tag.split(separator: "-")
        XCTAssertEqual(parts.count, 2)
        XCTAssertTrue(parts[0].allSatisfy(\.isNumber))
        XCTAssertTrue(parts[1].allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) })
    }

    func test_bootstrap_prunes_stale_worktree_registrations_when_isolating() throws {
        let isolated = PeerProjectBootstrap.plan(
            projectRoot: "/app/p", projectName: "x", agents: ["a"],
            isolateAgents: true, instanceTag: "260728-ffff"
        )
        let text = try XCTUnwrap(PeerProjectBootstrap.script(for: isolated, gitURL: "u"))
        let prune = try XCTUnwrap(text.range(of: "git -C '/app/p/x' worktree prune"))
        let add = try XCTUnwrap(text.range(of: "worktree add"))
        XCTAssertLessThan(prune.lowerBound, add.lowerBound, "reclaim before adding more")

        // A shared plan has no worktrees to prune.
        let shared = PeerProjectBootstrap.plan(
            projectRoot: "/app/p", projectName: "x", agents: ["a"], isolateAgents: false
        )
        let sharedText = PeerProjectBootstrap.script(for: shared, gitURL: "u")
        XCTAssertFalse(sharedText?.contains("worktree prune") ?? false)
    }

    func test_reap_script_only_deletes_a_clean_linked_worktree() throws {
        let script = try PeerProjectBootstrap.reapWorktreeScript(
            path: "/app/p/x-executor-260728-a3f2"
        )
        // Structural guards, in the script itself: linked worktree only
        // (git-dir differs from git-common-dir; a primary checkout fails
        // this), and clean only (porcelain empty).
        XCTAssertTrue(script.contains("--absolute-git-dir"))
        XCTAssertTrue(script.contains("--git-common-dir"))
        XCTAssertTrue(script.contains(#"[ "$GD" != "$CD" ]"#))
        XCTAssertTrue(script.contains("status --porcelain"))
        XCTAssertTrue(script.contains("worktree prune"))
        XCTAssertTrue(script.contains("rm -rf -- \"$WT\""))
    }

    func test_reap_script_refuses_unsafe_paths() {
        XCTAssertThrowsError(try PeerProjectBootstrap.reapWorktreeScript(path: "/"))
        XCTAssertThrowsError(try PeerProjectBootstrap.reapWorktreeScript(path: "relative/path"))
        XCTAssertThrowsError(try PeerProjectBootstrap.reapWorktreeScript(path: "/app"))
    }

    func test_existing_shared_folder_is_validated_without_modifying_it() {
        let plan = PeerProjectBootstrap.plan(
            projectRoot: "/app/p", projectName: "x", agents: ["a"], isolateAgents: false
        )
        // The ownership report brackets every script: the initialiser first,
        // the `printf` last. It reads the state the steps between them left,
        // and here that state is untouched — validating a folder is not
        // creating one, so the marker must come back 0.
        XCTAssertEqual(
            PeerProjectBootstrap.script(
                for: plan, gitURL: nil, sourceKind: .existingFolder
            ),
            "tm_primary_owned=0 && test -d '/app/p/x' && "
                + "{ printf '%s%s %s\\n' 'tm-checkout-commit=' "
                + "\"$(git -C '/app/p/x' rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null || true)\" '/app/p/x'; "
                + "printf '%s%s\\n' 'tm-primary-owned=' \"$tm_primary_owned\"; }"
        )
        // The whole-script form is the only guard against a step being added
        // that nobody declared, so the named variant is spelled out too — the
        // unscoped `|| true` that used to end this script was invisible to
        // every substring assertion in this file.
        XCTAssertEqual(
            PeerProjectBootstrap.script(
                for: plan, gitURL: nil, sourceKind: .existingFolder, memMeshProjectID: "demo"
            ),
            "tm_primary_owned=0 && test -d '/app/p/x' && "
                + "( top=$(git -C '/app/p/x' rev-parse --show-toplevel 2>/dev/null) "
                + "&& here=$(cd '/app/p/x' 2>/dev/null && pwd -P) "
                + "&& [ -n \"$top\" ] && [ \"$top\" = \"$here\" ] "
                + "&& { git -C '/app/p/x' config --local --get mem-mesh.project-id >/dev/null 2>&1 "
                + "|| git -C '/app/p/x' config --local mem-mesh.project-id 'demo'; } "
                + "|| true ) && "
                + "{ printf '%s%s %s\\n' 'tm-checkout-commit=' "
                + "\"$(git -C '/app/p/x' rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null || true)\" '/app/p/x'; "
                + "printf '%s%s\\n' 'tm-primary-owned=' \"$tm_primary_owned\"; }"
        )
    }

    func test_a_plain_legacy_shared_folder_needs_no_script() {
        let plan = PeerProjectBootstrap.plan(
            projectRoot: "/app/p", projectName: "x", agents: ["a"], isolateAgents: false
        )
        XCTAssertNil(PeerProjectBootstrap.script(for: plan, gitURL: nil))
        // Naming a project that is not being set up would resurrect a script
        // for the one case that deliberately has none.
        XCTAssertNil(
            PeerProjectBootstrap.script(for: plan, gitURL: nil, memMeshProjectID: "demo")
        )
    }

    func test_project_name_is_pinned_as_the_mem_mesh_identity_once() throws {
        let plan = PeerProjectBootstrap.plan(
            projectRoot: "/app/p", projectName: "x", agents: ["a"], isolateAgents: true
        )
        let text = try XCTUnwrap(
            PeerProjectBootstrap.script(
                for: plan, gitURL: nil, sourceKind: .empty, memMeshProjectID: "demo"
            )
        )
        // Written on the primary copy only: worktrees share one local config,
        // so naming each checkout separately would be the drift, not the fix.
        XCTAssertTrue(
            text.contains("git -C '/app/p/x' config --local mem-mesh.project-id 'demo'")
        )
        XCTAssertFalse(text.contains("git -C '/app/p/x-a' config --local mem-mesh.project-id"))
        // An id the repository already carries is the user's, not ours.
        XCTAssertTrue(
            text.contains("config --local --get mem-mesh.project-id >/dev/null 2>&1 ||")
        )
        // The repository has to exist before it can be named.
        let initRange = try XCTUnwrap(text.range(of: "git -C '/app/p/x' init"))
        let idRange = try XCTUnwrap(text.range(of: "config --local mem-mesh.project-id"))
        XCTAssertLessThan(initRange.lowerBound, idRange.lowerBound)
    }

    /// Every setup shape, not just the one the feature was written against —
    /// moving the append inside `sourceKind == .empty` would leave the whole
    /// suite green while cloned and existing-folder projects lost their id.
    func test_identity_is_pinned_for_every_kind_of_project_setup() throws {
        let isolated = PeerProjectBootstrap.plan(
            projectRoot: "/app/p", projectName: "x", agents: ["a"], isolateAgents: true
        )
        let shared = PeerProjectBootstrap.plan(
            projectRoot: "/app/p", projectName: "x", agents: ["a"], isolateAgents: false
        )
        let cases: [(String, String?)] = [
            ("clone-isolated", PeerProjectBootstrap.script(
                for: isolated, gitURL: "u", memMeshProjectID: "demo")),
            ("clone-shared", PeerProjectBootstrap.script(
                for: shared, gitURL: "u", memMeshProjectID: "demo")),
            ("new-folder-isolated", PeerProjectBootstrap.script(
                for: isolated, gitURL: nil, memMeshProjectID: "demo")),
            ("existing-isolated", PeerProjectBootstrap.script(
                for: isolated, gitURL: nil, sourceKind: .existingFolder, memMeshProjectID: "demo")),
            ("existing-shared", PeerProjectBootstrap.script(
                for: shared, gitURL: nil, sourceKind: .existingFolder, memMeshProjectID: "demo")),
            ("empty-isolated", PeerProjectBootstrap.script(
                for: isolated, gitURL: nil, sourceKind: .empty, memMeshProjectID: "demo")),
            ("empty-shared", PeerProjectBootstrap.script(
                for: shared, gitURL: nil, sourceKind: .empty, memMeshProjectID: "demo")),
        ]
        for (label, script) in cases {
            let text = try XCTUnwrap(script, label)
            XCTAssertTrue(
                text.contains("git -C '/app/p/x' config --local mem-mesh.project-id 'demo'"),
                "\(label) lost the pinned identity"
            )
        }
    }

    func test_mem_mesh_identity_omitted_when_the_caller_names_nothing() throws {
        let plan = PeerProjectBootstrap.plan(
            projectRoot: "/app/p", projectName: "x", agents: ["a"], isolateAgents: true
        )
        let text = try XCTUnwrap(
            PeerProjectBootstrap.script(for: plan, gitURL: nil, sourceKind: .empty)
        )
        XCTAssertFalse(text.contains("mem-mesh.project-id"))
    }

    /// The composed script is one `&&` chain, so a naming step that ends in a
    /// bare `|| true` reports a failed clone as a success. Asserted by running
    /// it, because the shape alone is what fooled the substring assertions.
    func test_pinning_an_identity_does_not_swallow_a_failed_setup_step() throws {
        let missing = "/app/definitely-not-here-\(UUID().uuidString)"
        let plan = PeerProjectBootstrap.plan(
            projectRoot: (missing as NSString).deletingLastPathComponent,
            projectName: (missing as NSString).lastPathComponent,
            agents: ["a"],
            isolateAgents: false
        )
        let text = try XCTUnwrap(
            PeerProjectBootstrap.script(
                for: plan, gitURL: nil, sourceKind: .existingFolder, memMeshProjectID: "demo"
            )
        )
        XCTAssertNotEqual(
            Self.shellStatus(text), 0,
            "an absent existing folder must still fail the script"
        )
    }

    /// `rev-parse --git-dir` answers for any ancestor repository, so naming a
    /// project folder that merely sits inside somebody else's checkout would
    /// rename that checkout instead.
    func test_identity_is_not_written_into_a_repository_that_merely_contains_it() throws {
        let root = try Self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let outer = (root as NSString).appendingPathComponent("outer")
        let inner = (outer as NSString).appendingPathComponent("packages/proj")
        try FileManager.default.createDirectory(
            atPath: inner, withIntermediateDirectories: true
        )
        XCTAssertEqual(Self.shellStatus("git -C \(Self.quoted(outer)) init -q"), 0)

        let plan = PeerProjectBootstrap.Plan(primaryPath: inner, agentCheckouts: [])
        let text = try XCTUnwrap(
            PeerProjectBootstrap.script(
                for: plan, gitURL: nil, sourceKind: .existingFolder, memMeshProjectID: "proj"
            )
        )
        XCTAssertEqual(Self.shellStatus(text), 0, "naming must stay non-fatal")
        XCTAssertEqual(
            Self.shellStatus(
                "git -C \(Self.quoted(outer)) config --local --get mem-mesh.project-id"
            ),
            1,
            "the surrounding repository must be left alone"
        )

        // The project's own repository, by contrast, is named — including when
        // the caller's path is unresolved (/var vs /private/var on macOS).
        XCTAssertEqual(Self.shellStatus("git -C \(Self.quoted(inner)) init -q"), 0)
        XCTAssertEqual(Self.shellStatus(text), 0)
        XCTAssertEqual(
            Self.shellStatus(
                "test \"$(git -C \(Self.quoted(inner)) config --local "
                    + "--get mem-mesh.project-id)\" = proj"
            ),
            0
        )
    }

    func test_mem_mesh_project_id_meets_the_id_charset() {
        XCTAssertEqual(PeerProjectBootstrap.memMeshProjectID(for: "term-mesh"), "term-mesh")
        XCTAssertEqual(PeerProjectBootstrap.memMeshProjectID(for: " my project "), "my-project")
        XCTAssertEqual(PeerProjectBootstrap.memMeshProjectID(for: "under_score"), "under_score")
        // Lowercased like the repo's other slugs, so a project is not `My-App`
        // to mem-mesh and `my-app` to its own team.
        XCTAssertEqual(PeerProjectBootstrap.memMeshProjectID(for: "My App"), "my-app")
        // Runs collapse and edges are trimmed, so the id never starts, ends or
        // doubles up on the separator the substitution introduces.
        XCTAssertEqual(PeerProjectBootstrap.memMeshProjectID(for: "--a  b--"), "a-b")
        XCTAssertNil(PeerProjectBootstrap.memMeshProjectID(for: "   "))
    }

    /// A name the charset cannot render is the common case here, not the
    /// exotic one — and collapsing it silently is how two projects end up
    /// sharing one memory namespace.
    func test_a_name_the_charset_cannot_render_stays_distinct_and_still_pins() throws {
        let payment = try XCTUnwrap(PeerProjectBootstrap.memMeshProjectID(for: "결제-api"))
        let auth = try XCTUnwrap(PeerProjectBootstrap.memMeshProjectID(for: "인증-api"))
        XCTAssertTrue(payment.hasPrefix("api-"), payment)
        XCTAssertTrue(auth.hasPrefix("api-"), auth)
        XCTAssertNotEqual(payment, auth, "two projects must not share one identity")

        // Nothing renderable at all is still pinned: unpinned is the
        // per-directory drift this exists to prevent.
        let korean = try XCTUnwrap(PeerProjectBootstrap.memMeshProjectID(for: "한글"))
        XCTAssertNotEqual(korean, PeerProjectBootstrap.memMeshProjectID(for: "가나"))
        // Separator-only names have nothing to render either.
        XCTAssertNotNil(PeerProjectBootstrap.memMeshProjectID(for: "..."))

        for name in ["결제-api", "한글", "...", String(repeating: "a-", count: 60), "a/b.c"] {
            let id = try XCTUnwrap(PeerProjectBootstrap.memMeshProjectID(for: name), name)
            XCTAssertLessThanOrEqual(id.count, 100, name)
            XCTAssertFalse(id.hasPrefix("-"), name)
            XCTAssertFalse(id.hasSuffix("-"), name)
            XCTAssertNil(id.rangeOfCharacter(from: Self.forbiddenInProjectID), name)
        }
        // Truncation happens after the collapse, so it must not put the
        // separator back at the edge it just removed.
        let long = try XCTUnwrap(
            PeerProjectBootstrap.memMeshProjectID(for: String(repeating: "a-", count: 60))
        )
        XCTAssertEqual(long.count, 100)
        XCTAssertFalse(long.hasSuffix("-"))
    }

    private static let forbiddenInProjectID =
        CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_-").inverted

    private static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func makeTemporaryDirectory() throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("tm-bootstrap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: true
        )
        return path
    }

    private static func shellStatus(_ script: String) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    func test_project_deletion_quotes_deduplicates_and_removes_only_exact_paths() throws {
        let script = try PeerProjectBootstrap.deletionScript(paths: [
            "/app/projects/demo-agent",
            "/app/projects/demo",
            "/app/projects/demo",
        ])

        XCTAssertEqual(
            script,
            "rm -rf -- '/app/projects/demo' '/app/projects/demo-agent'"
        )
    }

    func test_project_deletion_rejects_broad_or_relative_paths() {
        for path in ["/", "/tmp", "tmp/demo", ".", ""] {
            XCTAssertThrowsError(try PeerProjectBootstrap.deletionScript(paths: [path]))
        }
    }

    func test_project_deletion_standardizes_before_validation() {
        XCTAssertThrowsError(
            try PeerProjectBootstrap.deletionScript(paths: ["/tmp/project/../.."])
        )
    }

    /// The tilde belongs to the peer's account, so the host expands it. The
    /// word stays one word: `"$HOME"` unquoted, the remainder quoted.
    func test_project_deletion_leaves_home_relative_paths_for_the_host_to_expand() throws {
        let script = try PeerProjectBootstrap.deletionScript(paths: [
            "~/work/tm-projects/demo",
        ])

        XCTAssertEqual(script, "rm -rf -- \"$HOME\"'/work/tm-projects/demo'")
    }

    /// A project recorded with one home-relative path among its absolute ones
    /// used to fail every path in the batch, leaving the whole project on the
    /// peer. Each path now stands on its own.
    func test_project_deletion_keeps_absolute_paths_when_one_is_home_relative() throws {
        let script = try PeerProjectBootstrap.deletionScript(paths: [
            "/Users/peer/work/tm-projects/demo",
            "/Users/peer/work/tm-projects/demo-executor-260803-8bdf",
            "~/work/tm-projects/demo",
        ])

        XCTAssertEqual(
            script,
            "rm -rf -- '/Users/peer/work/tm-projects/demo' "
                + "'/Users/peer/work/tm-projects/demo-executor-260803-8bdf' "
                + "\"$HOME\"'/work/tm-projects/demo'"
        )
    }

    func test_project_deletion_confines_home_relative_paths_to_the_home_directory() throws {
        let script = try PeerProjectBootstrap.deletionScript(paths: ["~/../demo/./work"])

        XCTAssertEqual(script, "rm -rf -- \"$HOME\"'/demo/work'")
    }

    func test_project_deletion_rejects_the_home_directory_itself() {
        for path in ["~", "~/", "~/.", "~/..", "~/../.."] {
            XCTAssertThrowsError(
                try PeerProjectBootstrap.deletionScript(paths: [path]),
                "expected \(path) to be refused"
            )
        }
    }

    func test_remote_setup_refusal_is_shown_as_its_own_sentence() {
        // ssh joins the script's stdout and stderr into one detail.
        let error = PeerHostReadinessError.sshFailed(
            """
            tm-primary-owned=0
            term-mesh: /app/tm-projects/bloom already has files. Use Existing folder to open it, or choose an empty folder.
            """
        )

        XCTAssertEqual(
            PeerProjectBootstrap.remoteFailureDescription(error, gitURL: nil),
            "/app/tm-projects/bloom already has files. Use Existing folder to open it, or choose an empty folder."
        )
    }

    func test_remote_git_ssh_auth_failure_has_an_actionable_message() {
        let error = PeerHostReadinessError.sshFailed(
            """
            Cloning into '/app/tm-projects/bloom'...
            git@github.com: Permission denied (publickey).
            fatal: Could not read from remote repository.
            """
        )

        XCTAssertEqual(
            PeerProjectBootstrap.remoteFailureDescription(
                error,
                gitURL: "git@github.com:JINWOO-J/bloom.git"
            ),
            "Git SSH authentication failed. Add an SSH key with access to this repository on this machine, then try again."
        )
        XCTAssertEqual(
            error.localizedDescription,
            """
            Cloning into '/app/tm-projects/bloom'...
            git@github.com: Permission denied (publickey).
            fatal: Could not read from remote repository.
            """
        )
    }

    func test_remote_git_network_failure_has_an_actionable_message() {
        XCTAssertEqual(
            PeerProjectBootstrap.remoteFailureDescription(
                PeerHostReadinessError.sshFailed(
                    "ssh: Could not resolve hostname github.com: Name or service not known"
                ),
                gitURL: "git@github.com:org/repo.git"
            ),
            "This machine could not reach the Git host. Check its network and DNS settings."
        )
    }

    func test_remote_git_changed_host_key_has_an_actionable_message() {
        XCTAssertEqual(
            PeerProjectBootstrap.remoteFailureDescription(
                PeerHostReadinessError.sshFailed("Host key verification failed."),
                gitURL: "git@github.com:org/repo.git"
            ),
            "The Git host identity could not be verified. Check this machine's SSH known_hosts entry, then try again."
        )
    }

    func test_remote_ref_keeps_peer_namespace_with_optional_surface() {
        let workspace = UUID()
        let surface = UUID()
        let ref = RemoteRef(hostPeerID: "peer-a", workspaceID: workspace, surfaceID: surface)

        XCTAssertEqual(ref.hostPeerID, "peer-a")
        XCTAssertEqual(ref.workspaceID, workspace)
        XCTAssertEqual(ref.surfaceID, surface)
        XCTAssertEqual(SelectionTarget.remote(ref).workspaceID, workspace)
        XCTAssertEqual(SelectionTarget.remote(ref).surfaceID, surface)
    }

    func test_local_selection_has_no_peer_namespace() {
        let workspace = UUID()
        let surface = UUID()
        let target = SelectionTarget.local(workspaceID: workspace, surfaceID: surface)

        XCTAssertEqual(target.workspaceID, workspace)
        XCTAssertEqual(target.surfaceID, surface)
        XCTAssertNotEqual(target, .remote(RemoteRef(hostPeerID: "peer-a", workspaceID: workspace, surfaceID: surface)))
    }

    func test_leader_endpoint_round_trips_remote_host_without_a_pane_uuid() throws {
        let endpoint = LeaderEndpoint.peer(hostKey: "peer-jw-server")
        let decoded = try JSONDecoder().decode(
            LeaderEndpoint.self,
            from: JSONEncoder().encode(endpoint)
        )

        XCTAssertEqual(decoded, endpoint)
        XCTAssertEqual(decoded.hostKey, "peer-jw-server")
    }

    func test_project_leader_defaults_to_local_for_legacy_callers() {
        let leader = ProjectLeader(mode: "codex", model: "gpt-5")

        XCTAssertEqual(leader.endpoint, .local)
        XCTAssertNil(leader.endpoint.hostKey)
    }

    @MainActor
    func test_remote_leader_keeps_requested_identity_with_inert_local_anchor() {
        XCTAssertEqual(
            TeamOrchestrator.initialLeaderEndpoint(
                forRequestedEndpoint: .peer(hostKey: "peer-jw-server")
            ),
            .peer(hostKey: "peer-jw-server")
        )
        XCTAssertEqual(
            TeamOrchestrator.initialLeaderEndpoint(forRequestedEndpoint: .local),
            .local
        )
        XCTAssertFalse(
            TeamOrchestrator.shouldLaunchLeaderLocally(
                forRequestedEndpoint: .peer(hostKey: "peer-jw-server")
            )
        )
        XCTAssertTrue(
            TeamOrchestrator.shouldLaunchLeaderLocally(forRequestedEndpoint: .local)
        )
    }

    @MainActor
    func test_remote_project_workspace_title_is_distinct_and_single_line() {
        XCTAssertEqual(
            TeamOrchestrator.remoteProjectWorkspaceTitle(teamName: "term-mesh"),
            "Project · term-mesh"
        )
        XCTAssertEqual(
            TeamOrchestrator.remoteProjectWorkspaceTitle(teamName: "line one\nline two"),
            "Project · line one line two"
        )
        XCTAssertLessThanOrEqual(
            TeamOrchestrator.remoteProjectWorkspaceTitle(
                teamName: String(repeating: "x", count: 100)
            ).count,
            "Project · ".count + 72
        )
    }

    func test_direct_local_peer_endpoint_is_rejected_before_attach() {
        let defaults = UserDefaults.standard
        let old = defaults.object(forKey: PeerFederationSettings.socketPathKey)
        defer {
            if let old { defaults.set(old, forKey: PeerFederationSettings.socketPathKey) }
            else { defaults.removeObject(forKey: PeerFederationSettings.socketPathKey) }
        }
        defaults.set("/tmp/term-mesh-test-peer.sock", forKey: PeerFederationSettings.socketPathKey)

        XCTAssertTrue(PeerPaneHostSpec.direct(sockPath: "/tmp/./term-mesh-test-peer.sock").targetsLocalPeerServer)
        XCTAssertFalse(PeerPaneHostSpec.direct(sockPath: "/tmp/other-peer.sock").targetsLocalPeerServer)
        XCTAssertFalse(PeerPaneHostSpec.ssh(target: "peer", remoteSockPath: "/tmp/peer.sock", port: nil, identityFile: nil).targetsLocalPeerServer)
    }

    @MainActor
    func test_remote_leader_launch_exports_route_to_final_cli_without_visible_grant_stage() throws {
        var grant = Termmesh_Peer_V1_TeamLeaderGrant()
        grant.grantID = Data(repeating: 0xab, count: 32)
        grant.projectID = "name:demo"
        grant.teamUuid = "team-uuid"
        grant.expiresAtUnixSecs = 123

        let prepare = TeamOrchestrator.remoteLeaderPrepareCommand()
        let launch = TeamOrchestrator.remoteLeaderCommand(
            cli: "codex",
            model: "gpt-5",
            teamName: "demo",
            workingDirectory: "/srv/demo",
            grant: grant,
            leaderRequestToken: "leader-request-token"
        )

        XCTAssertFalse(prepare.contains("abab"), "the visible preparation must contain no grant")
        XCTAssertEqual(prepare, "unset HISTFILE; stty -echo")
        XCTAssertTrue(launch.hasPrefix("export TERMMESH_SAVED_"))
        XCTAssertTrue(launch.contains(#"getent passwd "$term_mesh_login_user""#))
        // `getent` is glibc-only, so a macOS peer needs the directory service
        // or it silently falls back to the launching process's shell.
        XCTAssertTrue(launch.contains(#"dscl . -read /Users/"#))
        XCTAssertTrue(launch.contains(#"exec "$term_mesh_login_shell" -l -c"#))
        XCTAssertTrue(launch.contains(#"export SHELL="$term_mesh_login_shell""#))
        XCTAssertTrue(launch.contains("$HOME/.profile"))
        XCTAssertTrue(launch.contains("$HOME/.config/term-mesh/agent-env"))
        XCTAssertTrue(launch.contains("[term-mesh environment]"))
        XCTAssertTrue(launch.contains("present="))
        let profile = try XCTUnwrap(launch.range(of: "$HOME/.config/term-mesh/agent-env"))
        let protected = try XCTUnwrap(
            launch.range(of: "TERMMESH_LEADER_GRANT_ID=", options: .backwards)
        )
        XCTAssertLessThan(profile.lowerBound, protected.lowerBound)
        let loginShell = try XCTUnwrap(launch.range(of: #"exec "$term_mesh_login_shell" -l -c"#))
        XCTAssertFalse(launch[loginShell.lowerBound...].contains(String(repeating: "ab", count: 32)))
        XCTAssertFalse(launch.contains("exec /bin/sh -lc"))
        // The model is shell-quoted, and this whole launch is then quoted again
        // for `sh -lc` — so the inner quotes arrive escaped. One level is
        // consumed by that shell, leaving the CLI with `--model gpt-5`.
        XCTAssertTrue(launch.contains(#"codex --model '\''gpt-5'\''"#))
    }

    @MainActor
    func test_remote_leader_stages_prompt_in_bounded_commands_from_attached_shell() throws {
        let prompt = String(repeating: "leader 정책\n", count: 500)
        let promptFile = "/tmp/term-mesh-leader-prompt-team-uuid.txt"
        let commands = TeamOrchestrator.remoteLeaderPromptStageCommands(
            systemPrompt: prompt,
            promptFile: promptFile
        )

        XCTAssertGreaterThan(commands.count, 2)
        XCTAssertTrue(commands[0].contains(": > '\(promptFile)'"))
        XCTAssertTrue(commands[0].contains("TERMMESH_B64_FLAG"))
        XCTAssertTrue(
            commands.allSatisfy { $0.utf8.count < 1_024 },
            "prompt staging must stay below conservative PTY canonical-line limits"
        )
        XCTAssertFalse(commands.joined().contains(prompt))
        let decoded = commands.dropFirst().reduce(into: Data()) { result, command in
            let prefix = "printf %s '"
            let suffix = "' | base64"
            guard let start = command.range(of: prefix)?.upperBound,
                  let end = command.range(of: suffix, range: start..<command.endIndex)?.lowerBound,
                  let chunk = Data(base64Encoded: String(command[start..<end]))
            else {
                return XCTFail("invalid prompt chunk command: \(command)")
            }
            result.append(chunk)
        }
        XCTAssertEqual(decoded, Data(prompt.utf8))

        for shell in ["/bin/sh", "/bin/zsh"] {
            let actualFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("term-mesh-prompt-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: actualFile) }
            let actualCommands = TeamOrchestrator.remoteLeaderPromptStageCommands(
                systemPrompt: prompt,
                promptFile: actualFile.path
            )
            let process = Process()
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = ["-f", "-c", actualCommands.joined(separator: "; ")]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "\(shell) staging failed")
            XCTAssertEqual(try Data(contentsOf: actualFile), Data(prompt.utf8), shell)
        }

        let checked = TeamOrchestrator.remoteLeaderCommandCheckingPrompt(
            launch: "exec claude",
            systemPrompt: prompt,
            promptFile: promptFile
        )
        XCTAssertTrue(checked.contains("wc -c"))
        XCTAssertTrue(checked.contains("-ne \(Data(prompt.utf8).count)"))
        XCTAssertTrue(checked.contains("stty echo"))
        XCTAssertTrue(checked.contains("else exec claude; fi"))
    }

    func test_remote_paste_directory_is_shared_home_cache_in_sh_and_zsh() throws {
        XCTAssertFalse(RemotePasteTransfer.remoteDirectoryCommand.contains("/tmp"))
        XCTAssertTrue(RemotePasteTransfer.remoteDirectoryCommand.contains("XDG_CACHE_HOME"))
        XCTAssertTrue(RemotePasteTransfer.remoteDirectoryCommand.contains("$HOME/.cache"))
        XCTAssertTrue(RemotePasteTransfer.remoteDirectoryCommand.contains("systemctl show -p User"))
        XCTAssertTrue(RemotePasteTransfer.remoteDirectoryCommand.contains("runuser -u"))

        for shell in ["/bin/sh", "/bin/zsh"] {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("term-mesh-paste-\(UUID().uuidString)")
            let cache = root.appendingPathComponent("cache")
            defer { try? FileManager.default.removeItem(at: root) }
            let output = Pipe()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = ["-f", "-c", RemotePasteTransfer.remoteDirectoryCommand]
            process.environment = ProcessInfo.processInfo.environment.merging([
                "HOME": root.path,
                "XDG_CACHE_HOME": cache.path,
            ]) { _, override in override }
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            let expected = cache.appendingPathComponent("term-mesh/paste")
            XCTAssertEqual(process.terminationStatus, 0, shell)
            XCTAssertEqual(String(data: data, encoding: .utf8), expected.path, shell)
            let attributes = try FileManager.default.attributesOfItem(atPath: expected.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        }
    }

    func test_remote_paste_uses_saved_port_and_identity_for_every_ssh_call() throws {
        let identity = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-paste-key-\(UUID().uuidString)")
        try Data("key".utf8).write(to: identity)
        defer { try? FileManager.default.removeItem(at: identity) }

        let destination = RemotePasteTransfer.Destination(
            sshTarget: "root@example.com",
            port: 2222,
            identityFile: identity.path
        )
        let command = "printf ready"

        XCTAssertEqual(
            RemotePasteTransfer.sshArguments(to: destination, command: command),
            ["-p", "2222", "-i", identity.path, "--", "root@example.com", command]
        )
    }

    func test_remote_paste_ssh_arguments_keep_default_auth_when_profile_omits_it() {
        let destination = RemotePasteTransfer.Destination(
            sshTarget: "builder",
            port: nil,
            identityFile: nil
        )

        XCTAssertEqual(
            RemotePasteTransfer.sshArguments(to: destination, command: "true"),
            ["--", "builder", "true"]
        )
    }

    func test_remote_paste_rejects_invalid_auth_arguments() {
        XCTAssertNil(RemotePasteTransfer.sshArguments(
            to: .init(sshTarget: "builder", port: 0, identityFile: nil),
            command: "true"
        ))
        XCTAssertNil(RemotePasteTransfer.sshArguments(
            to: .init(sshTarget: "builder", port: nil, identityFile: "-oProxyCommand=bad"),
            command: "true"
        ))
    }

    func test_remote_paste_names_the_rejected_setting() {
        XCTAssertNil(RemotePasteTransfer.settingsProblem(
            in: .init(sshTarget: "root@jw-server", port: nil, identityFile: nil)
        ))
        XCTAssertEqual(
            RemotePasteTransfer.settingsProblem(
                in: .init(sshTarget: "a\u{200B}b", port: nil, identityFile: nil)
            ),
            "host name [U+0061 U+200B U+0062]"
        )
        XCTAssertEqual(
            RemotePasteTransfer.settingsProblem(
                in: .init(sshTarget: "builder", port: 0, identityFile: nil)
            ),
            "SSH port must be 1-65535 (got 0)"
        )
        XCTAssertEqual(
            RemotePasteTransfer.settingsProblem(
                in: .init(sshTarget: "builder", port: nil, identityFile: "-oProxyCommand=bad")
            ),
            "Identity file path may not start with '-'"
        )
    }

    /// The SSH target check allows exactly ASCII letters, digits and
    /// `._-@[]:`. Every ASCII scalar is checked, so a slip at a range edge
    /// (`/`, `:`, `;`, `@`, `[`, `\`, `^`, `` ` ``, `{`) cannot pass unnoticed.
    func test_remote_paste_target_allows_exactly_the_documented_ascii() {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-@[]:".unicodeScalars)
        for value in UInt32(0)...127 {
            let scalar = Unicode.Scalar(value)!
            XCTAssertEqual(
                RemotePasteTransfer.validTarget("a" + String(scalar) + "b"),
                allowed.contains(scalar),
                String(format: "U+%04X", value)
            )
        }
        for target in ["root@jwserver68", "user@host.example.com", "build_box-01", "[::1]", "user@[fe80::1]", "host-"] {
            XCTAssertTrue(RemotePasteTransfer.validTarget(target), target)
        }
    }

    /// ssh reads a leading `-` as an option, and look-alike or invisible
    /// characters make a target that renders as a valid host name.
    func test_remote_paste_target_rejects_empty_options_and_non_ascii() {
        for target in ["", "-", "--", "-host", "-oProxyCommand=touch /tmp/x"] {
            XCTAssertFalse(RemotePasteTransfer.validTarget(target), target)
        }
        let lookAlikes: [Unicode.Scalar] = [
            "\u{00A0}", // no-break space
            "\u{200B}", // zero-width space
            "\u{00E9}", // é
            "\u{0301}", // combining acute accent
            "\u{0130}", // İ, uppercases from i in Turkish
            "\u{212A}", // Kelvin sign, lowercases to k
            "\u{FF48}", // fullwidth h
            "\u{D638}", // 호
        ]
        for scalar in lookAlikes {
            XCTAssertFalse(
                RemotePasteTransfer.validTarget("host" + String(scalar)),
                String(format: "U+%04X", scalar.value)
            )
        }
    }

    @MainActor
    func test_remote_leader_prompt_streams_to_shared_cache_atomically() throws {
        let prompt = Data(String(repeating: "leader 정책\n", count: 1_500).utf8)
        let fileName = "term-mesh-leader-prompt-team-uuid.txt"

        for shell in ["/bin/sh", "/bin/zsh"] {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("term-mesh-leader-cache-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let process = Process()
            let input = Pipe()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = [
                "-f", "-c",
                TeamOrchestrator.remoteLeaderPromptSSHStageCommand(fileName: fileName),
            ]
            process.environment = [
                "HOME": root.path,
                "PATH": "/usr/bin:/bin",
                "XDG_CACHE_HOME": "",
            ]
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: prompt)
            try input.fileHandleForWriting.close()
            let path = String(
                data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8
            )
            process.waitUntilExit()

            XCTAssertEqual(process.terminationStatus, 0, shell)
            let expected = root.appendingPathComponent(
                ".cache/term-mesh/leader-prompts/\(fileName)"
            ).path
            XCTAssertEqual(path, expected, shell)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: expected)), prompt, shell)
            let entries = try FileManager.default.contentsOfDirectory(
                atPath: (expected as NSString).deletingLastPathComponent
            )
            XCTAssertFalse(entries.contains { $0.contains(".tmp.") }, shell)
        }
    }

    @MainActor
    func test_remote_leader_launch_is_staged_outside_the_bounded_pty_line() throws {
        let fileName = "leader-team-uuid.sh"
        let stage = TeamOrchestrator.remoteLeaderLaunchSSHStageCommand(fileName: fileName)
        XCTAssertTrue(stage.contains("leader-launches"))
        XCTAssertTrue(stage.contains("cat >"))
        XCTAssertTrue(stage.contains(fileName))

        let path = "/home/test/.cache/term-mesh/leader-launches/\(fileName)"
        let paneCommand = TeamOrchestrator.remoteLeaderStagedLaunchCommand(path: path)
        XCTAssertEqual(paneCommand, "/bin/sh '\(path)'")
        XCTAssertLessThan(paneCommand.utf8.count, 256)
    }

    @MainActor
    func test_remote_leader_does_not_inject_policy_into_local_anchor_shell() {
        XCTAssertTrue(
            TeamOrchestrator.shouldInjectLocalLeaderPrompt(
                launchLeaderLocally: true,
                leaderMode: "codex"
            )
        )
        XCTAssertFalse(
            TeamOrchestrator.shouldInjectLocalLeaderPrompt(
                launchLeaderLocally: false,
                leaderMode: "codex"
            )
        )
        XCTAssertFalse(
            TeamOrchestrator.shouldInjectLocalLeaderPrompt(
                launchLeaderLocally: true,
                leaderMode: "claude"
            )
        )
    }

    @MainActor
    func test_remote_leader_restore_selects_latest_exact_managed_surface() {
        let older = ManagedPeerSurfaceStore.Record(
            hostKey: "ssh:mac-sub",
            surfaceIDBase64: Data([0x01]).base64EncodedString(),
            teamName: "term-mesh",
            role: "leader",
            workingDirectory: "/old",
            createdAt: Date(timeIntervalSince1970: 10)
        )
        let latest = ManagedPeerSurfaceStore.Record(
            hostKey: "ssh:mac-sub",
            surfaceIDBase64: Data([0x02]).base64EncodedString(),
            teamName: "term-mesh",
            role: "leader",
            workingDirectory: "/current",
            createdAt: Date(timeIntervalSince1970: 20)
        )
        let otherRole = ManagedPeerSurfaceStore.Record(
            hostKey: "ssh:mac-sub",
            surfaceIDBase64: Data([0x03]).base64EncodedString(),
            teamName: "term-mesh",
            role: "executor",
            workingDirectory: "/agent",
            createdAt: Date(timeIntervalSince1970: 30)
        )
        let otherTeam = ManagedPeerSurfaceStore.Record(
            hostKey: "ssh:mac-sub",
            surfaceIDBase64: Data([0x04]).base64EncodedString(),
            teamName: "other",
            role: "leader",
            workingDirectory: "/other",
            createdAt: Date(timeIntervalSince1970: 40)
        )

        let selected = ManagedPeerSurfaceStore.leaderRecord(
            in: [older, latest, otherRole, otherTeam],
            hostKey: "ssh:mac-sub",
            teamName: "term-mesh"
        )

        XCTAssertEqual(selected?.surfaceID, Data([0x02]))
        XCTAssertEqual(selected?.workingDirectory, "/current")
    }

    @MainActor
    func test_project_presentation_move_preserves_remote_identity_and_clears_old_viewers() {
        let oldWorkspaceID = UUID()
        let newWorkspaceID = UUID()
        let oldPanelID = UUID()
        let instanceID = UUID().uuidString
        let surfaceID = Data([0xaa, 0xbb])
        let member = TeamOrchestrator.AgentMember(
            id: "reviewer@term-mesh",
            agentInstanceId: instanceID,
            name: "reviewer",
            teamName: "term-mesh",
            cli: "claude",
            launchCommand: "claude",
            model: "opus",
            agentType: "reviewer",
            color: "blue",
            instructions: "",
            workspaceId: oldWorkspaceID,
            panelId: oldPanelID,
            createdAt: Date(),
            remoteSurfaceID: surfaceID,
            remoteSurfaceSpawned: true,
            hostKey: "ssh:mac-sub"
        )
        let team = TeamOrchestrator.Team(
            id: "term-mesh",
            leaderSessionId: UUID().uuidString,
            leaderMode: "claude",
            leaderModel: "opus",
            leaderCli: "claude",
            leaderPanelId: UUID(),
            leaderWorkspaceId: oldWorkspaceID,
            leaderEndpoint: .peer(hostKey: "ssh:mac-sub"),
            workingDirectory: "/project/term-mesh",
            workspaceId: oldWorkspaceID,
            agents: [member],
            createdAt: Date(),
            worktreeMode: "isolated"
        )

        let moved = TeamOrchestrator.projectPresentationTeam(
            team,
            movedTo: newWorkspaceID
        )

        XCTAssertEqual(moved.workspaceId, newWorkspaceID)
        XCTAssertNil(moved.leaderWorkspaceId)
        XCTAssertEqual(moved.agents[0].workspaceId, newWorkspaceID)
        XCTAssertNil(moved.agents[0].panelId)
        XCTAssertEqual(moved.agents[0].agentInstanceId, instanceID)
        XCTAssertEqual(moved.agents[0].remoteSurfaceID, surfaceID)
        XCTAssertEqual(moved.agents[0].hostKey, "ssh:mac-sub")
    }

    @MainActor
    func test_window_close_preserves_and_re_adopts_exact_project_workspace() {
        let orchestrator = TeamOrchestrator.shared
        let teamName = "preserve-\(UUID().uuidString)"
        let source = TabManager()
        let destination = TabManager()
        let workspace = source.addWorkspace(
            workingDirectory: "/tmp/\(teamName)",
            select: true
        )
        guard let anchorPanelID = workspace.focusedPanelId,
              let nativeAgent = workspace.newAgentSplit(
                  from: anchorPanelID,
                  orientation: .horizontal,
                  agentName: "executor",
                  teamName: teamName,
                  workingDirectory: "/tmp/\(teamName)"
              )
        else {
            XCTFail("expected native agent panel")
            return
        }
        let nativeSession = nativeAgent.session
        defer {
            _ = orchestrator.takePreservedProjectPresentation(teamName: teamName)
        }

        let panelIDs = Set(workspace.panels.keys)
        let detached = source.detachWorkspace(tabId: workspace.id)
        XCTAssertTrue(detached === workspace)
        orchestrator.rememberPreservedProjectPresentation(
            teamName: teamName,
            workspace: workspace
        )

        XCTAssertFalse(source.tabs.contains(where: { $0.id == workspace.id }))
        XCTAssertTrue(orchestrator.hasPreservedProjectPresentation(teamName: teamName))

        let adopted = orchestrator.takePreservedProjectPresentation(teamName: teamName)
        XCTAssertTrue(adopted === workspace)
        guard let adopted else {
            XCTFail("expected preserved workspace")
            return
        }
        destination.attachWorkspace(adopted, select: true)

        XCTAssertTrue(destination.tabs.contains(where: { $0 === workspace }))
        XCTAssertEqual(Set(adopted.panels.keys), panelIDs)
        XCTAssertTrue(adopted.agentPanel(for: nativeAgent.id) === nativeAgent)
        XCTAssertTrue(adopted.agentPanel(for: nativeAgent.id)?.session === nativeSession)
    }

    @MainActor
    func test_sidebar_window_mover_relocates_exact_workspace_and_reobserves_directory() {
        let source = TabManager()
        let destination = TabManager()
        let workspace = source.addWorkspace(
            workingDirectory: "/tmp/window-move-source",
            select: true
        )
        let sourceCount = source.tabs.count
        let destinationCount = destination.tabs.count

        XCTAssertTrue(
            SidebarWorkspaceWindowMover.move(
                tabId: workspace.id,
                from: source,
                to: destination
            )
        )
        XCTAssertFalse(source.tabs.contains(where: { $0 === workspace }))
        XCTAssertTrue(destination.tabs.contains(where: { $0 === workspace }))
        XCTAssertEqual(source.tabs.count, sourceCount - 1)
        XCTAssertEqual(destination.tabs.count, destinationCount + 1)
        XCTAssertEqual(destination.selectedTabId, workspace.id)

        let saveRequestsBeforeDirectoryChange = destination.debugSessionSaveRequestCount
        workspace.currentDirectory = "/tmp/window-move-destination"
        XCTAssertEqual(
            destination.debugSessionSaveRequestCount,
            saveRequestsBeforeDirectoryChange + 1,
            "attachWorkspace must reinstall the directory observer removed by detachWorkspace"
        )
    }

    @MainActor
    func test_sidebar_window_mover_rejectsSameWindowAndUnknownWorkspace() {
        let source = TabManager()
        let workspace = source.tabs[0]

        XCTAssertFalse(
            SidebarWorkspaceWindowMover.move(
                tabId: workspace.id,
                from: source,
                to: source
            )
        )
        XCTAssertFalse(
            SidebarWorkspaceWindowMover.move(
                tabId: UUID(),
                from: source,
                to: TabManager()
            )
        )
        XCTAssertTrue(source.tabs.contains(where: { $0 === workspace }))
    }

    @MainActor
    func test_window_close_does_not_tombstone_preserved_project_workspace() {
        let preserved = UUID()
        let ordinaryWorkspace = UUID()

        let closed = AppDelegate.workspaceIDsClosedWithWindow(
            preserved: [preserved],
            remaining: [ordinaryWorkspace, preserved]
        )

        XCTAssertEqual(closed, [ordinaryWorkspace])
        XCTAssertFalse(closed.contains(preserved))
    }

    @MainActor
    func test_window_close_notification_cleanup_uses_only_closed_workspaces() {
        let preserved = UUID()
        let closed = UUID()

        let notificationCleanup = AppDelegate.workspaceIDsClosedWithWindow(
            preserved: [preserved],
            remaining: [preserved, closed]
        )

        XCTAssertEqual(notificationCleanup, [closed])
        XCTAssertFalse(
            notificationCleanup.contains(preserved),
            "a preserved live project still owns notifications that can be opened later"
        )
    }

    @MainActor
    func test_remote_claude_leader_launch_injects_term_mesh_prompt() {
        var grant = Termmesh_Peer_V1_TeamLeaderGrant()
        grant.grantID = Data(repeating: 0xcd, count: 32)
        grant.projectID = "name:demo"
        grant.teamUuid = "team-uuid"
        grant.expiresAtUnixSecs = 123

        let launch = TeamOrchestrator.remoteLeaderCommand(
            cli: "claude",
            model: "sonnet",
            teamName: "demo",
            workingDirectory: "/srv/demo",
            grant: grant,
            leaderRequestToken: "leader-request-token",
            systemPromptFile: "/tmp/term-mesh-leader-prompt-team-uuid.txt"
        )

        // Escaped for the same reason as the codex leader above: quoted once
        // for the CLI, then again by `exec /bin/sh -lc`.
        XCTAssertTrue(launch.contains(#"claude --model '\''sonnet'\''"#))
        XCTAssertTrue(launch.contains("--system-prompt"))
        XCTAssertTrue(launch.contains("TERMMESH_LEADER_PROMPT=$(cat"))
        XCTAssertTrue(launch.contains("rm -f"))
        XCTAssertTrue(launch.contains("--dangerously-skip-permissions"))
    }

    @MainActor
    func test_all_peer_leader_clis_receive_the_canonical_policy_directive() {
        let promptFile = "/tmp/term-mesh-leader-policy.md"
        let directive = LeaderParallelPolicy.launchDirective(promptFile: promptFile)
        XCTAssertTrue(directive.contains("version \(LeaderParallelPolicy.version)"))
        XCTAssertTrue(directive.contains("digest \(LeaderParallelPolicy.digest)"))

        for (cli, expectedLaunch) in [
            // Read straight off `remoteAgentCommand`, so the model carries the
            // single level of quoting it is built with — no `sh -lc` wrapper
            // here to escape it a second time.
            ("codex", "codex --model 'gpt-5'"),
            ("kiro", "kiro chat --model 'gpt-5'"),
            ("gemini", "gemini --model 'gpt-5'"),
        ] {
            let launch = TeamOrchestrator.remoteAgentCommand(
                cli: cli,
                model: "gpt-5",
                agentName: "leader",
                teamName: "demo",
                workingDirectory: "/srv/demo",
                systemPromptFile: promptFile
            )
            XCTAssertTrue(launch.contains(expectedLaunch), "\(cli) launch missing")
            XCTAssertTrue(launch.contains(promptFile), "\(cli) policy file missing")
            XCTAssertTrue(launch.contains(LeaderParallelPolicy.digest), "\(cli) policy digest missing")
        }
    }

    /// The launch looks where the CLI was actually installed.
    ///
    /// A host whose only `claude` sits in `~/.local/bin` — where the official
    /// installer puts it — read back as "not installed", because the PATH line
    /// installers add lives in `~/.bashrc` below its non-interactive guard, and
    /// every shell this app opens is non-interactive.
    @MainActor
    func test_remote_launch_puts_user_bin_dirs_on_path() {
        let launch = TeamOrchestrator.remoteAgentCommand(
            cli: "claude",
            model: "sonnet",
            agentName: "worker",
            teamName: "demo",
            workingDirectory: "/srv/demo"
        )

        XCTAssertTrue(launch.hasPrefix("export PATH="), "PATH has to be set before anything runs")
        XCTAssertEqual(
            RemoteShellPath.binDirs.first,
            "/Applications/term-mesh.app/Contents/Resources/bin",
            "the app-matched CLI must win over a stale user install"
        )
        XCTAssertTrue(RemoteShellPath.binDirs.contains("$HOME/.local/bin"))
        XCTAssertTrue(launch.contains("$HOME/.local/bin"))
        XCTAssertTrue(launch.contains(":\"$PATH\""), "the host's own PATH must survive, last")
        // Ordering matters as much as membership: a cd into the project before
        // PATH is set would run the CLI lookup with the old PATH.
        let pathEnd = try? XCTUnwrap(launch.range(of: ":\"$PATH\";"))
        let cd = try? XCTUnwrap(launch.range(of: "cd '"))
        if let pathEnd, let cd {
            XCTAssertLessThan(pathEnd.lowerBound, cd.lowerBound)
        }
    }

    /// A worker typed into a peer host's terminal is a Claude session like
    /// any other, and mgrep's hook would start a watcher for it on that host.
    @MainActor
    func test_remote_terminal_worker_turns_worker_plugins_off_but_the_leader_keeps_them() {
        let worker = TeamOrchestrator.remoteAgentCommand(
            cli: "claude", model: "sonnet", agentName: "worker",
            teamName: "demo", workingDirectory: "/srv/demo"
        )
        XCTAssertTrue(worker.contains("--settings '\(AgentSession.workerSettingsJSON)'"), worker)

        let leader = TeamOrchestrator.remoteLeaderCommand(
            cli: "claude", model: "sonnet", teamName: "demo", workingDirectory: "/srv/demo",
            grant: Termmesh_Peer_V1_TeamLeaderGrant(), leaderRequestToken: "token"
        )
        XCTAssertFalse(leader.contains("mgrep@Mixedbread-Grep"), leader)
    }

    /// The host profile's environment reaches a typed launch as an
    /// assignment prefix on the CLI itself, values quoted, keys validated.
    @MainActor
    func test_remote_launch_carries_the_hosts_environment() {
        let launch = TeamOrchestrator.remoteAgentCommand(
            cli: "claude",
            model: "sonnet",
            agentName: "worker",
            teamName: "demo",
            workingDirectory: "/srv/demo",
            environment: [
                "IS_SANDBOX": "1",
                "HTTP_PROXY": "http://proxy:3128",
                "bad-key": "dropped",
                "QUOTED": "it's",
            ]
        )
        XCTAssertTrue(
            launch.contains(
                "HTTP_PROXY='http://proxy:3128' IS_SANDBOX='1' QUOTED='it'\\''s' claude"
            ),
            "sorted assignments, quoted values, directly before the CLI: \(launch)"
        )
        XCTAssertFalse(launch.contains("bad-key"), "invalid names never reach the shell")
    }

    /// The exact field-paste failure: a chat block with a URL inside it must
    /// die in the form, not as `fatal: protocol 'available skills\n https'`
    /// from a remote git.
    func test_repository_url_rejects_pasted_prose() {
        XCTAssertNotNil(PeerProjectBootstrap.repositoryURLProblem(
            "available skills\n https://github.com/org/repo.git"
        ))
        XCTAssertNotNil(PeerProjectBootstrap.repositoryURLProblem("two words"))
        XCTAssertNotNil(PeerProjectBootstrap.repositoryURLProblem("no-colon-no-path"))
        XCTAssertNotNil(PeerProjectBootstrap.repositoryURLProblem("bad scheme://x"))
    }

    func test_repository_url_accepts_the_shapes_git_does() {
        XCTAssertNil(PeerProjectBootstrap.repositoryURLProblem(""))
        XCTAssertNil(PeerProjectBootstrap.repositoryURLProblem("  \n"))
        XCTAssertNil(PeerProjectBootstrap.repositoryURLProblem(
            "https://github.com/org/repo.git"
        ))
        XCTAssertNil(PeerProjectBootstrap.repositoryURLProblem(
            "git@github.com:org/repo.git"
        ))
        XCTAssertNil(PeerProjectBootstrap.repositoryURLProblem(
            "ssh://git@host:2222/org/repo.git"
        ))
        XCTAssertNil(PeerProjectBootstrap.repositoryURLProblem("/srv/git/repo.git"))
        XCTAssertNil(PeerProjectBootstrap.repositoryURLProblem("~/repos/demo"))
        // Leading/trailing paste debris is forgiven; interior junk is not.
        XCTAssertNil(PeerProjectBootstrap.repositoryURLProblem(
            "  https://github.com/org/repo.git\n"
        ))
    }

    func test_inline_assignments_are_empty_for_no_valid_variables() {
        XCTAssertEqual(PeerHostEnvironment.inlineAssignments([:]), "")
        XCTAssertEqual(PeerHostEnvironment.inlineAssignments(["2bad": "x", "a-b": "y"]), "")
        XCTAssertEqual(
            PeerHostEnvironment.inlineAssignments(["GOOD": "kept", "한글": "dropped"]),
            "GOOD='kept'",
            "legacy shell callers keep valid siblings; typed ensure validates the whole map"
        )
        XCTAssertEqual(
            PeerHostEnvironment.inlineAssignments(["_OK": "v"]),
            "_OK='v'"
        )
    }

    /// The probe and the launch have to agree on where to look. Finding a CLI
    /// and then starting a shell that cannot is the worst of both outcomes:
    /// the guard passes and the pane dies with "command not found".
    @MainActor
    func test_probe_and_launch_share_one_path_rule() {
        let launch = TeamOrchestrator.remoteAgentCommand(
            cli: "claude", model: "sonnet", agentName: "worker",
            teamName: "demo", workingDirectory: "/srv/demo"
        )
        XCTAssertTrue(launch.hasPrefix(RemoteShellPath.prologue()))
        XCTAssertTrue(RemoteShellPath.binDirs.contains("$HOME/.local/bin"))
    }

    @MainActor
    func test_remote_launch_prepends_authenticated_shell_quoted_host_bin_dirs() {
        let hostBinDirs = [
            "/Applications/Term Mesh.app/Contents/Resources/bin",
            "/opt/it's-here/bin",
        ]
        let launch = TeamOrchestrator.remoteAgentCommand(
            cli: "codex",
            model: "gpt-5",
            agentName: "executor",
            teamName: "quoted-path",
            workingDirectory: "/tmp/project",
            hostBinDirs: hostBinDirs
        )

        XCTAssertTrue(launch.hasPrefix(RemoteShellPath.prologue(hostBinDirs: hostBinDirs)))
        XCTAssertTrue(launch.contains("'/Applications/Term Mesh.app/Contents/Resources/bin'"))
        XCTAssertTrue(launch.contains("'/opt/it'\\''s-here/bin'"))
        XCTAssertTrue(launch.contains("\"$HOME/.local/bin\""))
        XCTAssertTrue(launch.contains(":\"$PATH\"; mkdir -p"))
    }

    func test_readiness_bin_dirs_match_exact_saved_profile_identity() {
        let wantedID = UUID()
        let hosts = [
            HostEntry(
                id: "ssh:stale",
                displayName: "stale",
                connectionState: .connected,
                workspaces: [],
                activeSockPath: "/tmp/stale.sock",
                sshTarget: "shared",
                remoteSockPath: "/tmp/shared.sock",
                profileID: UUID(),
                hostCLIBinDirs: ["/stale/bin"],
                hostCLIBinDirsResolved: true,
                configuredEndpoint: PeerHostEndpointProvenance(
                    sshTarget: "shared", port: nil, identityFile: nil,
                    remoteSocket: "/tmp/shared.sock"
                ),
                hostCLIBinDirsProvenance: PeerHostEndpointProvenance(
                    sshTarget: "shared", port: nil, identityFile: nil,
                    remoteSocket: "/tmp/shared.sock"
                )
            ),
            HostEntry(
                id: "ssh:saved",
                displayName: "saved",
                connectionState: .connected,
                workspaces: [],
                activeSockPath: "/tmp/saved.sock",
                sshTarget: "shared",
                remoteSockPath: "/tmp/shared.sock",
                sshPort: 22,
                identityFile: "/Users/x/.ssh/id_ed25519",
                profileID: wantedID,
                hostCLIBinDirs: ["/exact/bin"],
                hostCLIBinDirsResolved: true,
                configuredEndpoint: PeerHostEndpointProvenance(
                    sshTarget: "shared", port: 22,
                    identityFile: "/Users/x/.ssh/id_ed25519",
                    remoteSocket: "/tmp/shared.sock"
                ),
                hostCLIBinDirsProvenance: PeerHostEndpointProvenance(
                    sshTarget: "shared", port: 22,
                    identityFile: "/Users/x/.ssh/id_ed25519",
                    remoteSocket: "/tmp/shared.sock"
                )
            ),
        ]

        XCTAssertEqual(
            RemoteHostStore.hostCLIBinDirs(
                forProfileID: wantedID,
                sshTarget: "shared",
                port: 22,
                identityFile: "/Users/x/.ssh/id_ed25519",
                remoteSocket: "/tmp/shared.sock",
                in: hosts
            ),
            ["/exact/bin"]
        )
        XCTAssertEqual(
            RemoteHostStore.hostCLIBinDirs(
                forProfileID: UUID(),
                sshTarget: "shared",
                port: 22,
                identityFile: "/Users/x/.ssh/id_ed25519",
                remoteSocket: "/tmp/shared.sock",
                in: hosts
            ),
            []
        )
    }

    /// The stale-cache leak the exact-SHA review flagged: a profile keeps
    /// its id across an edit to sshTarget/port/identityFile/remoteSocket,
    /// so matching on `profileID` alone (the pre-fix behavior) would still
    /// return a still-`.connected` host's authenticated bin dirs even
    /// though that connection was never authenticated against the
    /// endpoint the caller is now asking about.
    func test_readiness_bin_dirs_reject_stale_endpoint_on_the_same_profile_id() {
        let wantedID = UUID()
        let connectedUnderOldEndpoint = HostEntry(
            id: "ssh:old",
            displayName: "old",
            connectionState: .connected,
            workspaces: [],
            activeSockPath: "/tmp/old.sock",
            sshTarget: "old-target",
            remoteSockPath: "/tmp/old.sock",
            sshPort: 22,
            identityFile: "/Users/x/.ssh/id_old",
            profileID: wantedID,
            hostCLIBinDirs: ["/old/bin"],
            hostCLIBinDirsResolved: true,
            configuredEndpoint: PeerHostEndpointProvenance(
                sshTarget: "old-target", port: 22,
                identityFile: "/Users/x/.ssh/id_old",
                remoteSocket: "/tmp/old.sock"
            ),
            hostCLIBinDirsProvenance: PeerHostEndpointProvenance(
                sshTarget: "old-target", port: 22,
                identityFile: "/Users/x/.ssh/id_old",
                remoteSocket: "/tmp/old.sock"
            )
        )

        // sshTarget changed since that connection was authenticated.
        XCTAssertEqual(
            RemoteHostStore.hostCLIBinDirs(
                forProfileID: wantedID,
                sshTarget: "new-target",
                port: 22,
                identityFile: "/Users/x/.ssh/id_old",
                remoteSocket: "/tmp/old.sock",
                in: [connectedUnderOldEndpoint]
            ),
            []
        )
        // port changed.
        XCTAssertEqual(
            RemoteHostStore.hostCLIBinDirs(
                forProfileID: wantedID,
                sshTarget: "old-target",
                port: 2222,
                identityFile: "/Users/x/.ssh/id_old",
                remoteSocket: "/tmp/old.sock",
                in: [connectedUnderOldEndpoint]
            ),
            []
        )
        // identityFile changed.
        XCTAssertEqual(
            RemoteHostStore.hostCLIBinDirs(
                forProfileID: wantedID,
                sshTarget: "old-target",
                port: 22,
                identityFile: "/Users/x/.ssh/id_new",
                remoteSocket: "/tmp/old.sock",
                in: [connectedUnderOldEndpoint]
            ),
            []
        )
        // pinned remote socket changed.
        XCTAssertEqual(
            RemoteHostStore.hostCLIBinDirs(
                forProfileID: wantedID,
                sshTarget: "old-target",
                port: 22,
                identityFile: "/Users/x/.ssh/id_old",
                remoteSocket: "/tmp/new.sock",
                in: [connectedUnderOldEndpoint]
            ),
            []
        )
        // Unchanged tuple still matches — the guard isn't overzealous.
        XCTAssertEqual(
            RemoteHostStore.hostCLIBinDirs(
                forProfileID: wantedID,
                sshTarget: "old-target",
                port: 22,
                identityFile: "/Users/x/.ssh/id_old",
                remoteSocket: "/tmp/old.sock",
                in: [connectedUnderOldEndpoint]
            ),
            ["/old/bin"]
        )
    }

    /// A directory with a quote in it stays one argument.
    @MainActor
    func test_remote_launch_escapes_a_quote_in_the_working_directory() {
        let launch = TeamOrchestrator.remoteAgentCommand(
            cli: "claude", model: "sonnet", agentName: "worker",
            teamName: "demo", workingDirectory: "/srv/it's here"
        )

        XCTAssertTrue(launch.contains("'/srv/it'\\''s here'"))
        XCTAssertFalse(launch.contains("cd '/srv/it's here'"), "an unescaped quote would end the argument early")
    }

    @MainActor
    func test_remote_launch_shell_quotes_the_model() {
        let launch = TeamOrchestrator.remoteAgentCommand(
            cli: "claude",
            model: "sonnet; touch /tmp/term-mesh-injected #",
            agentName: "worker",
            teamName: "demo",
            workingDirectory: "/srv/demo"
        )

        XCTAssertTrue(launch.contains("--model 'sonnet; touch /tmp/term-mesh-injected #'"))
        XCTAssertFalse(launch.contains("--model sonnet;"))
    }

    func test_process_run_timeout_escalates_to_sigkill() async throws {
        let started = Date()
        let output = try await ProcessRun.capture(
            executable: "/bin/sh",
            arguments: ["-c", "trap '' TERM; while :; do :; done"],
            timeout: 0.05
        )

        XCTAssertTrue(output.timedOut)
        XCTAssertNotEqual(output.status, 0)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func test_process_run_timeout_kills_descendant_after_parent_exits_on_term() async throws {
        let pidFile = "/tmp/term-mesh-processrun-child-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: pidFile) }
        let script = """
        trap 'exit 0' TERM
        /bin/sh -c 'trap "" TERM; exec >/dev/null 2>&1; echo $$ > \(pidFile); while :; do sleep 1; done' &
        wait
        """

        let output = try await ProcessRun.capture(
            executable: "/bin/sh",
            arguments: ["-c", script],
            timeout: 0.2
        )

        XCTAssertTrue(output.timedOut)
        let childPID = try XCTUnwrap(
            Int32(
                String(contentsOfFile: pidFile, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        )
        defer { Darwin.kill(childPID, SIGKILL) }
        let deadline = Date().addingTimeInterval(1)
        while Darwin.kill(childPID, 0) == 0, Date() < deadline {
            usleep(10_000)
        }
        XCTAssertEqual(
            Darwin.kill(childPID, 0),
            -1,
            "timeout must not leave a TERM-ignoring descendant alive"
        )
    }

    /// A local bootstrap whose script floods stderr must finish, not time out.
    ///
    /// `runLocalScript` used to attach stderr to a pipe and read it only once
    /// the process had already exited. A `git clone` that emits enough
    /// progress fills the 64 KiB pipe buffer, the child blocks in `write`,
    /// the parent keeps polling `isRunning`, and a perfectly healthy
    /// bootstrap is reported as `.timedOut`. Driving `runLocal` for real is
    /// what makes this a regression test for *that* function: a version that
    /// reintroduces a bespoke `Process` loop fails here even though the
    /// `ProcessRun` tests above still pass.
    func test_local_bootstrap_survives_a_stderr_flood_from_git() async throws {
        let root = NSTemporaryDirectory() + "tm-bootstrap-\(UUID().uuidString)"
        let source = root + "/source"
        try FileManager.default.createDirectory(
            atPath: source, withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(atPath: root) }

        // A source repo with enough objects that clone/checkout chatter is
        // real rather than a single quiet line. Automatic gc/maintenance stays
        // off: Apple Git 2.54 starts it after the commit, and it rewrites the
        // loose objects while the local clone copies them, so the clone fails
        // ("failed to copy file … No such file or directory") and, under the
        // test host, hangs in its exit path until the timeout.
        let seed = """
        set -e
        cd \(source)
        git init -q .
        git config user.email t@example.com
        git config user.name t
        git config gc.auto 0
        git config maintenance.auto false
        for i in $(seq 1 400); do
          mkdir -p "dir$((i % 20))"
          printf 'content %s\\n' "$i" > "dir$((i % 20))/file$i.txt"
        done
        git add -A
        git commit -qm seed
        """
        let seeded = try await ProcessRun.capture(
            executable: "/bin/sh", arguments: ["-lc", seed], timeout: 60
        )
        try XCTSkipUnless(seeded.status == 0, "git unavailable: \(seeded.stderrText)")

        let plan = PeerProjectBootstrap.plan(
            projectRoot: root,
            projectName: "checkout",
            agents: ["executor", "reviewer"],
            isolateAgents: true
        )
        let started = Date()
        try await PeerProjectBootstrap.runLocal(
            plan: plan,
            gitURL: source,
            sourceKind: .clone,
            baseCommit: nil,
            primaryPolicy: .keep,
            memMeshProjectID: nil,
            timeoutSeconds: 120
        )
        XCTAssertLessThan(
            Date().timeIntervalSince(started), 120,
            "a healthy bootstrap must not be reported as a timeout"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: plan.primaryPath),
            "the project checkout must exist after a successful bootstrap"
        )
        for checkout in plan.agentCheckouts {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: checkout.path),
                "agent checkout missing: \(checkout.path)"
            )
        }
    }

    /// The actual deadlock: a script that writes past the pipe buffer.
    ///
    /// The old `runLocalScript` attached stderr to a pipe and read it only
    /// after the process exited. Once the child has written 64 KiB with
    /// nobody draining, it blocks in `write` forever, the parent keeps
    /// polling `isRunning`, and a script that would have finished instantly
    /// is reported as `.timedOut`. This drives the function directly because
    /// `runLocal` cannot reach the condition — git emits progress only to a
    /// TTY, so a piped clone never fills the buffer.
    func test_run_local_script_does_not_deadlock_on_large_stderr() async throws {
        let started = Date()
        try await PeerProjectBootstrap.runLocalScript(
            // ~1 MiB of stderr, well past the 64 KiB pipe buffer.
            "i=0; while [ $i -lt 8192 ]; do "
                + "printf '%0128d\\n' $i >&2; i=$((i+1)); done; exit 0",
            timeoutSeconds: 30
        )
        XCTAssertLessThan(
            Date().timeIntervalSince(started), 30,
            "an undrained stderr pipe must not turn a fast script into a timeout"
        )
    }

    /// The same flood on a failing script must still surface its message
    /// rather than a bare exit code — the drain has to survive the error path
    /// too, and the message the user sees comes out of it.
    func test_run_local_script_reports_stderr_from_a_failing_flood() async throws {
        do {
            try await PeerProjectBootstrap.runLocalScript(
                "i=0; while [ $i -lt 8192 ]; do "
                    + "printf '%0128d\\n' $i >&2; i=$((i+1)); done; "
                    + "echo 'fatal: could not read Username' >&2; exit 128",
                timeoutSeconds: 30
            )
            XCTFail("a non-zero exit must be reported as a failure")
        } catch let error as PeerProjectBootstrap.ProjectBootstrapError {
            guard case .commandFailed(let message) = error else {
                return XCTFail("expected commandFailed, got \(error)")
            }
            XCTAssertTrue(
                message.contains("could not read Username"),
                "the real diagnostic must survive the flood, got: \(message.suffix(120))"
            )
        }
    }

    /// The timeout path must not leave a descendant mutating the checkout.
    ///
    /// The old implementation sent `terminate()` to `/bin/sh` alone and
    /// resumed its continuation immediately, so a `git` still running under
    /// that shell kept writing while the caller had already started
    /// transaction rollback or a retry — two writers in one directory.
    /// `ProcessRun.capture` kills the whole process group and waits for it.
    func test_run_local_script_timeout_kills_a_term_ignoring_descendant() async throws {
        let pidFile = NSTemporaryDirectory() + "tm-bootstrap-child-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: pidFile) }
        let started = Date()
        do {
            try await PeerProjectBootstrap.runLocalScript(
                """
                trap 'exit 0' TERM
                /bin/sh -c 'trap "" TERM; exec >/dev/null 2>&1; \
                echo $$ > \(pidFile); while :; do sleep 1; done' &
                wait
                """,
                timeoutSeconds: 0.3
            )
            XCTFail("a script that never finishes must report a timeout")
        } catch let error as PeerProjectBootstrap.ProjectBootstrapError {
            guard case .timedOut = error else {
                return XCTFail("expected timedOut, got \(error)")
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)

        let childPID = try XCTUnwrap(
            Int32(
                String(contentsOfFile: pidFile, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        )
        defer { Darwin.kill(childPID, SIGKILL) }
        let deadline = Date().addingTimeInterval(2)
        while Darwin.kill(childPID, 0) == 0, Date() < deadline {
            usleep(10_000)
        }
        XCTAssertEqual(
            Darwin.kill(childPID, 0), -1,
            "rollback must not race a surviving descendant of the timed-out script"
        )
    }

    func test_remote_leader_hex_route_decodes_exact_width_only() {
        XCTAssertEqual(
            TerminalController.decodeFixedHex("0011aaff", byteCount: 4),
            Data([0x00, 0x11, 0xAA, 0xFF])
        )
        XCTAssertNil(TerminalController.decodeFixedHex("0011aa", byteCount: 4))
        XCTAssertNil(TerminalController.decodeFixedHex("0011zzff", byteCount: 4))
    }

    /// A refusal from the leader app must reach the worker's `tm-agent` with
    /// its code. The daemon nests it in `result`; this app put it beside an
    /// empty `result`, which `tm-agent` read as a codeless refusal (1b E2E).
    func test_remote_leader_proxy_envelope_nests_a_refusal_like_the_daemon() throws {
        var refused = Termmesh_Peer_V1_TeamLeaderCommandResponse()
        refused.ok = false
        refused.errorCode = "forged_agent"
        refused.errorMessage = "the report names an agent its route does not belong to"
        let envelope = TerminalController.peerLeaderCallEnvelope(refused)
        XCTAssertEqual(envelope["ok"] as? Bool, false)
        let result = try XCTUnwrap(envelope["result"] as? [String: Any])
        XCTAssertEqual(result["error_code"] as? String, "forged_agent")
        XCTAssertEqual(
            result["error_message"] as? String,
            "the report names an agent its route does not belong to"
        )
        // Kept for readers of the earlier shape (`delegate.rs`).
        XCTAssertEqual(envelope["error_code"] as? String, "forged_agent")
        XCTAssertEqual(
            envelope["error_message"] as? String,
            "the report names an agent its route does not belong to"
        )

        var accepted = Termmesh_Peer_V1_TeamLeaderCommandResponse()
        accepted.ok = true
        accepted.cached = true
        accepted.resultJson = #"{"reported":true}"#
        let ok = TerminalController.peerLeaderCallEnvelope(accepted)
        XCTAssertEqual(ok["ok"] as? Bool, true)
        XCTAssertEqual(ok["cached"] as? Bool, true)
        XCTAssertEqual((ok["result"] as? [String: Any])?["reported"] as? Bool, true)
    }

    // MARK: - Who the creation sheet waits for
    //
    // `createTeam` returns as soon as the team record exists while the peer
    // attaches run on behind it, so the sheet used to close on a success that
    // had not happened. A leader could then fail to start with nothing left on
    // screen to say so — the only report was a log line and a pane title set on
    // a pane the failure had prevented from existing. These fix who is expected
    // to report, which is what the wait is measured against.

    @MainActor
    func test_onlyPeerParticipantsAreWaitedFor() {
        let participants = ProjectCreationFlow.remoteParticipantLabels(
            leaderEndpoint: .peer(hostKey: "ssh:mac-sub"),
            rows: [
                row("executor", hostKey: "ssh:mac-sub", directory: "/w/e"),
                row("reviewer", hostKey: nil)
            ]
        )
        XCTAssertEqual(participants.map(\.label), ["leader", "Executor"],
                       "a local agent has no attach to wait on")
        XCTAssertEqual(participants.first?.stepID, "leader")
    }

    @MainActor
    func test_aLocalLeaderIsNotWaitedFor() {
        let participants = ProjectCreationFlow.remoteParticipantLabels(
            leaderEndpoint: .local,
            rows: [row("executor", hostKey: "ssh:mac-sub", directory: "/w/e")]
        )
        XCTAssertEqual(participants.map(\.label), ["Executor"])
    }

    @MainActor
    func test_anAllLocalTeamWaitsForNobody() {
        XCTAssertTrue(
            ProjectCreationFlow.remoteParticipantLabels(
                leaderEndpoint: .local,
                rows: [row("executor", hostKey: nil)]
            ).isEmpty,
            "waiting on a settle that will never be reported would hang the sheet"
        )
    }

    // MARK: - Seeding a pane into a freshly created peer workspace
    //
    // The leader is placed by creating a workspace on the peer and then asking
    // it to open a tab. That ask carries an empty `pane_id` — the workspace has
    // no pane to name yet — and a `workspace_id`, which is the field the proto
    // added for exactly this. The Rust host reads both. The Mac host read only
    // `pane_id`, so the empty id failed its guard and the request did nothing:
    // the placement loop then waited fifteen polls for a pane nobody was going
    // to open, and the project came up with every agent running and no leader.

    func test_anEmptyPaneIDFallsBackToTheNamedWorkspace() {
        XCTAssertEqual(
            GhosttyPaneSurfaceProvider.newTabTarget(
                paneResolved: false,
                hasWorkspaceID: true,
                workspaceFound: true,
                workspaceHasPanels: false
            ),
            .seedWorkspace
        )
    }

    func test_aResolvablePaneWins() {
        XCTAssertEqual(
            GhosttyPaneSurfaceProvider.newTabTarget(
                paneResolved: true,
                hasWorkspaceID: true,
                workspaceFound: true,
                workspaceHasPanels: false
            ),
            .besidePane,
            "workspace_id is the empty-workspace fallback, not an override"
        )
    }

    /// Once the workspace has a panel, an unresolvable pane id is a stale
    /// locator — seeding another terminal off it would be a second, unasked-for
    /// tab every time a client retried with an old id.
    ///
    /// The condition counts *panels*, not surfaces, and the difference is the
    /// whole second half of this bug: `createWorkspace` leaves a workspace with
    /// one panel and no surface, so this correctly declines to seed while the
    /// asking machine still reports an empty workspace. Realizing that panel is
    /// a separate job (`TabManager.surfaceRealizationPins`) — reading this
    /// parameter as "has surfaces" sends you to seed a pane that already exists.
    func test_aWorkspaceThatAlreadyHasAPanelIsNotSeededAgain() {
        XCTAssertEqual(
            GhosttyPaneSurfaceProvider.newTabTarget(
                paneResolved: false,
                hasWorkspaceID: true,
                workspaceFound: true,
                workspaceHasPanels: true
            ),
            .ignore
        )
    }

    func test_nothingToActOnIsIgnored() {
        XCTAssertEqual(
            GhosttyPaneSurfaceProvider.newTabTarget(
                paneResolved: false,
                hasWorkspaceID: false,
                workspaceFound: false,
                workspaceHasPanels: false
            ),
            .ignore,
            "the pre-fix behaviour for every request, which is why it was silent"
        )
        XCTAssertEqual(
            GhosttyPaneSurfaceProvider.newTabTarget(
                paneResolved: false,
                hasWorkspaceID: true,
                workspaceFound: false,
                workspaceHasPanels: false
            ),
            .ignore,
            "a workspace id this host does not know is not a licence to guess one"
        )
    }

    /// The failure that started this carried only a host name, so the sheet had
    /// nothing to show and Troubleshoot had nothing to open.
    func test_workspaceUnavailableSaysWhatItWaitedForAndWhetherItAsked() {
        let asked = TeamOrchestrator.RemoteAgentError.projectWorkspaceUnavailable(
            host: "mac-sub",
            workspaceID: "a1b2c3d4",
            attempts: 15,
            seedRequested: true
        ).description
        XCTAssertTrue(asked.contains("15 time(s)"), asked)
        XCTAssertTrue(asked.contains("a1b2c3d4"), asked)
        XCTAssertTrue(asked.contains("after asking it to open one"), asked)

        let neverAsked = TeamOrchestrator.RemoteAgentError.projectWorkspaceUnavailable(
            host: "mac-sub",
            workspaceID: "a1b2c3d4",
            attempts: 3,
            seedRequested: false
        ).description
        XCTAssertTrue(neverAsked.contains("without getting as far as asking"), neverAsked)

        let noWorkspace = TeamOrchestrator.RemoteAgentError.projectWorkspaceUnavailable(
            host: "mac-sub",
            workspaceID: nil,
            attempts: 0,
            seedRequested: false
        ).description
        XCTAssertTrue(noWorkspace.contains("never reported a workspace"), noWorkspace)
    }
}

/// Findings from the adversarial review of #196, each verified in the code
/// before being fixed. Two of the three were introduced by that PR itself:
/// keeping the sheet up on failure is what leaves a team behind for `Retry`
/// to trip over, and letting `auto` step aside is what made a run without
/// isolation indistinguishable from one with it.
@MainActor
final class ProjectCreationRecoveryTests: XCTestCase {

    /// `leaderReady` is documented as "false while a requested peer leader is
    /// still connecting or failed to launch" — the one field that separates a
    /// project that is open from the wreckage of an attempt that was not.
    /// Without consulting it, `Retry project` selected the half-built
    /// workspace and returned success: the recovery button closing the sheet
    /// without recovering anything.
    func test_theFieldThatSeparatesAnOpenProjectFromAFailedAttempt() {
        var team = TeamOrchestrator.Team(
            id: "xm",
            leaderSessionId: UUID().uuidString,
            leaderMode: "codex",
            leaderModel: "gpt-5.6-sol",
            leaderCli: "codex",
            leaderPanelId: UUID(),
            workingDirectory: "/w",
            workspaceId: UUID(),
            agents: [],
            createdAt: Date(),
            worktreeMode: "off"
        )
        XCTAssertTrue(team.leaderReady, "a team is usable until something says otherwise")

        team.leaderReady = false
        team.leaderFailureDescription = "could not prepare the project workspace"
        XCTAssertFalse(
            team.leaderReady,
            "Retry must see this and repair rather than select and report success"
        )
    }

    /// The leader is not the only thing that can be missing, and `leaderReady`
    /// says nothing about the rest: an agent failure appends to the sheet's own
    /// list and writes nothing to the team. Retry checking only the leader
    /// still reported success for a project with no executor in it.
    func test_aMissingMemberIsNoticedEvenWhenTheLeaderIsFine() {
        let requested = ["executor", "reviewer"]
        let joined: Set<String> = ["reviewer"]
        let missing = requested.filter { !joined.contains($0) }
        XCTAssertEqual(
            missing, ["executor"],
            "a healthy leader must not make a half-empty team read as complete"
        )
    }

    /// Local members are left out on purpose: they are created by the local
    /// engine under names this comparison does not own, and reporting them as
    /// missing would block Retry on a project that is fine.
    func test_onlyRemoteMembersAreComparedAgainstTheRoster() {
        let rows: [(name: String, remote: Bool)] = [
            ("executor", true), ("planner", false), ("reviewer", true),
        ]
        let joined: Set<String> = ["reviewer"]
        let missing = rows.filter { $0.remote && !joined.contains($0.name) }.map(\.name)
        XCTAssertEqual(missing, ["executor"])
    }

    /// Deletion tears down against a snapshot taken when it starts. An attach
    /// still in flight commits by writing a surface record and a checkout, so
    /// one that lands after that snapshot leaves a remote process running with
    /// nothing pointing at it. Retiring the generation makes the attach fail
    /// its next `ensureCurrent` instead.
    func test_retiringTheGenerationStopsAnAttachThatIsStillInFlight() {
        let gate = TeamOrchestrator.LeaderAttachGenerationGate.shared
        let inFlight = gate.begin(teamName: "xm-race")
        XCTAssertTrue(gate.isCurrent(inFlight))

        gate.invalidateAll(teamName: "xm-race")
        XCTAssertFalse(
            gate.isCurrent(inFlight),
            "an attach past this point must compensate rather than register anything"
        )
    }

    /// An agent attach is not the leader and carries no attempt, so it notices
    /// a retirement by snapshotting the value instead. Without this it commits
    /// a surface record and a team member into a roster the deletion has
    /// already walked past, and the remote process outlives both.
    func test_anAgentAttachNoticesARetirementWithoutHoldingAGeneration() {
        let gate = TeamOrchestrator.LeaderAttachGenerationGate.shared
        let snapshot = gate.current(teamName: "xm-agents")
        XCTAssertTrue(gate.isCurrent(teamName: "xm-agents", value: snapshot))

        gate.invalidateAll(teamName: "xm-agents")
        XCTAssertFalse(
            gate.isCurrent(teamName: "xm-agents", value: snapshot),
            "the attach must refuse to commit from here"
        )
    }

    /// The leader's own gate and an agent's snapshot read the same counter, so
    /// one deletion retires both rather than only whichever mechanism the
    /// caller happened to use.
    func test_oneRetirementCoversTheLeaderAndItsAgents() {
        let gate = TeamOrchestrator.LeaderAttachGenerationGate.shared
        let leader = gate.begin(teamName: "xm-both")
        let agentSnapshot = gate.current(teamName: "xm-both")

        gate.invalidateAll(teamName: "xm-both")
        XCTAssertFalse(gate.isCurrent(leader))
        XCTAssertFalse(gate.isCurrent(teamName: "xm-both", value: agentSnapshot))
    }

    /// A caller holding no generation is exactly the deletion case, and it
    /// must still retire one that was never begun — a team whose first attach
    /// has not started yet is not a team that may be raced later.
    func test_retiringWorksForATeamThatNeverBeganAnAttach() {
        let gate = TeamOrchestrator.LeaderAttachGenerationGate.shared
        gate.invalidateAll(teamName: "xm-never-began")
        let after = gate.begin(teamName: "xm-never-began")
        XCTAssertTrue(gate.isCurrent(after), "a later attach starts clean")
    }

    func test_scopedLeaderAddCannotChooseAnotherHostOrDirectory() {
        let params = GhosttyPaneSurfaceProvider.canonicalizeScopedLeaderParameters(
            [
                "team_name": "forged-team",
                "host": "ssh:attacker",
                "directory": "/etc",
                "cli": "codex",
            ],
            method: "team.add_agent",
            teamName: "xm",
            leaderHostKey: "ssh:root@leader-host.example",
            leaderDirectory: "/app/tm-prj/xm"
        )

        XCTAssertEqual(params["team"] as? String, "xm")
        XCTAssertEqual(params["team_name"] as? String, "xm")
        XCTAssertEqual(params["host"] as? String, "ssh:root@leader-host.example")
        XCTAssertEqual(params["directory"] as? String, "/app/tm-prj/xm")
        XCTAssertEqual(params["cli"] as? String, "codex")
    }
}

/// Delete Project may remove only what term-mesh created.
///
/// The path-shape heuristic this replaces was wrong in both directions: it
/// marked a checkout the user already kept at a non-source path as deletable,
/// and it marked a clone this app made at the source path as permanent. The
/// setup script is the only party that knows which happened, so it reports it
/// and these tests drive the real script to prove the report.
final class PeerProjectBootstrapOwnershipTests: XCTestCase {
    private func makeRoot(_ name: String) throws -> String {
        let root = NSTemporaryDirectory() + "tm-owned-\(name)-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            atPath: root, withIntermediateDirectories: true
        )
        return root
    }

    private func seedRepository(at path: String) async throws {
        try FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: true
        )
        let seed = """
        set -e
        cd \(path)
        git init -q .
        git config user.email t@example.com
        git config user.name t
        printf 'seed\\n' > file.txt
        git add -A
        git commit -qm seed
        """
        let seeded = try await ProcessRun.capture(
            executable: "/bin/sh", arguments: ["-lc", seed], timeout: 60
        )
        try XCTSkipUnless(seeded.status == 0, "git unavailable: \(seeded.stderrText)")
    }

    /// An absent marker must read as "not ours". A script that never ran, or
    /// one produced by a build without the marker, cannot license a delete.
    func test_missing_marker_reads_as_not_owned() {
        XCTAssertFalse(PeerProjectBootstrap.primaryOwned(inScriptOutput: ""))
        XCTAssertFalse(
            PeerProjectBootstrap.primaryOwned(inScriptOutput: "Cloning into 'x'...\n")
        )
    }

    func test_marker_is_read_from_the_last_line_it_appears_on() {
        XCTAssertTrue(
            PeerProjectBootstrap.primaryOwned(
                inScriptOutput: "noise\ntm-primary-owned=1\n"
            )
        )
        XCTAssertFalse(
            PeerProjectBootstrap.primaryOwned(
                inScriptOutput: "noise\ntm-primary-owned=0\n"
            )
        )
    }

    /// "Existing folder" is a promise the directory is already there. The
    /// script only checks it, so nothing about it is term-mesh's to delete.
    func test_existing_folder_source_is_never_reported_as_created() async throws {
        let root = try makeRoot("existing")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let primary = root + "/mine"
        try FileManager.default.createDirectory(
            atPath: primary, withIntermediateDirectories: true
        )

        let outcome = try await PeerProjectBootstrap.runLocal(
            plan: PeerProjectBootstrap.Plan(primaryPath: primary, agentCheckouts: []),
            gitURL: nil,
            sourceKind: .existingFolder,
            baseCommit: nil,
            primaryPolicy: .keep,
            memMeshProjectID: nil,
            timeoutSeconds: 60
        )

        XCTAssertFalse(outcome.primaryOwned, "a directory the user already had is not ours to delete")
        XCTAssertTrue(FileManager.default.fileExists(atPath: primary))
    }

    /// The clone this run performed is term-mesh's, and saying so is what
    /// keeps Delete Project able to reclaim it.
    func test_a_clone_this_run_performed_is_reported_as_created() async throws {
        let root = try makeRoot("clone")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let source = root + "/source"
        try await seedRepository(at: source)

        let outcome = try await PeerProjectBootstrap.runLocal(
            plan: PeerProjectBootstrap.Plan(
                primaryPath: root + "/copy", agentCheckouts: []
            ),
            gitURL: source,
            sourceKind: .clone,
            baseCommit: nil,
            primaryPolicy: .keep,
            memMeshProjectID: nil,
            timeoutSeconds: 120
        )

        XCTAssertTrue(outcome.primaryOwned, "this run created the checkout, so it may remove it")
    }

    /// The report must never become the last link of the setup chain.
    ///
    /// `set -e` is ignored for every command of an AND-OR list except the
    /// last one, so a step appended after the final setup step disarms that
    /// step's own guards. Appending the ownership report did exactly that: a
    /// worktree step ran past its "the directory is empty" check, claimed a
    /// directory the user had filled, and rollback deleted it. Asserting the
    /// shape here is cheaper than rediscovering it through lost files.
    func test_ownership_report_never_terminates_the_setup_chain() throws {
        let plan = PeerProjectBootstrap.plan(
            projectRoot: "/app/p", projectName: "x", agents: ["a", "b"], isolateAgents: true
        )
        let text = try XCTUnwrap(
            PeerProjectBootstrap.script(for: plan, gitURL: nil, sourceKind: .existingFolder)
        )
        XCTAssertTrue(text.contains("trap tm_rollback EXIT"), text)
        XCTAssertFalse(
            text.hasSuffix("\"$tm_primary_owned\""),
            "a trailing report would suppress set -e for the last setup step"
        )
        XCTAssertTrue(
            text.contains("else printf '%s%s %s\\n' 'tm-checkout-commit=' ")
                && text.contains("; printf '%s%s\\n' 'tm-primary-owned=' \"$tm_primary_owned\"; fi"),
            "with a rollback trap the report belongs on the trap's success path"
        )
    }

    /// The regression this whole change exists for: a checkout the user
    /// already has where a placement points. The script reuses it instead of
    /// cloning, so ownership must come back false even though the path is not
    /// the source project's path.
    func test_a_reused_existing_checkout_is_not_reported_as_created() async throws {
        let root = try makeRoot("reuse")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let source = root + "/source"
        try await seedRepository(at: source)
        // The user's own checkout of the same repository, sitting exactly
        // where the placement points. It has to be a clone of `source`: setup
        // refuses to reuse a repository whose origin is something else.
        let theirs = root + "/theirs"
        try await PeerProjectBootstrap.runLocalScript(
            "git clone -q '\(source)' '\(theirs)'", timeoutSeconds: 60
        )

        let outcome = try await PeerProjectBootstrap.runLocal(
            plan: PeerProjectBootstrap.Plan(primaryPath: theirs, agentCheckouts: []),
            gitURL: source,
            sourceKind: .existingFolder,
            baseCommit: nil,
            primaryPolicy: .keep,
            memMeshProjectID: nil,
            timeoutSeconds: 120
        )

        XCTAssertFalse(
            outcome.primaryOwned,
            "a checkout that was already there must survive Delete Project"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: theirs + "/file.txt"),
            "the user's checkout must be left exactly as it was"
        )
    }
}

/// The folder a clone or an empty project lands in, judged before setup by the
/// sheet and again by the setup script. Each case is one shape a destination
/// folder really had when New Project stopped halfway or used the wrong
/// repository (2026-12-21).
final class ProjectFolderVerdictTests: XCTestCase {
    private var root = ""
    private var upstream = ""
    private var otherUpstream = ""

    override func setUpWithError() throws {
        root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("tm-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        upstream = try makeUpstream("up")
        otherUpstream = try makeUpstream("other")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    // MARK: setup script

    /// The sheet lets agents share these folders; a run that reaches the
    /// script anyway (another machine's checkout, a socket request) must stop
    /// with the reason rather than fail inside `git worktree add` or cut the
    /// agent's worktree from the repository around the folder.
    func test_existing_repository_with_no_commit_stops_before_agent_worktrees() throws {
        let primary = path("project")
        XCTAssertEqual(shell("git init -q \(q(primary))").status, 0)
        try write("notes", to: primary + "/notes.md")

        let run = shell(try existingScript(primary: primary))

        XCTAssertNotEqual(run.status, 0)
        let reason = try XCTUnwrap(PeerProjectBootstrap.guardMessage(in: run.stderr), run.stderr)
        XCTAssertTrue(reason.contains("no commit"), reason)
        XCTAssertTrue(FileManager.default.fileExists(atPath: primary + "/notes.md"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: primary + "-a"))
    }

    func test_existing_folder_inside_another_repository_stops_before_agent_worktrees() throws {
        let outer = path("outer")
        XCTAssertEqual(shell("git init -q \(q(outer)) && git -C \(q(outer)) -c user.name=t -c user.email=t@t commit -q --allow-empty -m i").status, 0)
        let primary = outer + "/project"
        try FileManager.default.createDirectory(atPath: primary, withIntermediateDirectories: true)
        try write("notes", to: primary + "/notes.md")

        let run = shell(try existingScript(primary: primary))

        XCTAssertNotEqual(run.status, 0)
        let reason = try XCTUnwrap(PeerProjectBootstrap.guardMessage(in: run.stderr), run.stderr)
        XCTAssertTrue(reason.contains("inside the repository"), reason)
        XCTAssertFalse(FileManager.default.fileExists(atPath: primary + "-a"))
        XCTAssertEqual(shell("git -C \(q(outer)) worktree list | wc -l").stdout
            .trimmingCharacters(in: .whitespacesAndNewlines), "1",
            "no worktree may be cut from the outer repository")
    }

    func test_existing_repository_with_a_commit_gets_agent_worktrees() throws {
        let primary = path("project")
        XCTAssertEqual(shell("git init -q \(q(primary)) && git -C \(q(primary)) -c user.name=t -c user.email=t@t commit -q --allow-empty -m i").status, 0)

        let run = shell(try existingScript(primary: primary))

        XCTAssertEqual(run.status, 0, run.stderr)
        XCTAssertTrue(FileManager.default.fileExists(atPath: primary + "-a/.git"))
    }

    func test_clone_into_a_folder_with_files_stops_with_a_readable_reason_and_keeps_the_files() throws {
        let primary = path("project")
        try FileManager.default.createDirectory(atPath: primary, withIntermediateDirectories: true)
        try write("notes", to: primary + "/notes.md")

        let run = shell(try cloneScript(primary: primary, url: upstream))

        XCTAssertNotEqual(run.status, 0)
        let reason = try XCTUnwrap(PeerProjectBootstrap.guardMessage(in: run.stderr))
        XCTAssertTrue(reason.contains("is not empty"), reason)
        XCTAssertTrue(FileManager.default.fileExists(atPath: primary + "/notes.md"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: primary + "/.git"))
    }

    func test_clone_into_another_repository_stops_instead_of_using_it() throws {
        let primary = path("project")
        XCTAssertEqual(shell("git clone -q \(q(otherUpstream)) \(q(primary))").status, 0)

        let run = shell(try cloneScript(primary: primary, url: upstream))

        XCTAssertNotEqual(run.status, 0)
        let reason = try XCTUnwrap(PeerProjectBootstrap.guardMessage(in: run.stderr))
        XCTAssertTrue(reason.contains("another repository"), reason)
        XCTAssertTrue(reason.contains(otherUpstream), reason)
        XCTAssertTrue(FileManager.default.fileExists(atPath: primary + "/.git"),
                      "the other repository must be left as it was")
    }

    func test_clone_reuses_the_same_repository_spelled_another_way() throws {
        let primary = path("project")
        XCTAssertEqual(shell("git clone -q \(q(upstream)) \(q(primary))").status, 0)

        let run = shell(try cloneScript(primary: primary, url: "file://\(upstream)/"))

        XCTAssertEqual(run.status, 0, run.stderr)
        XCTAssertFalse(PeerProjectBootstrap.primaryOwned(inScriptOutput: run.stdout),
                       "a reused checkout is not this run's to delete")
    }

    func test_clone_reuses_a_linked_worktree_of_the_same_repository() throws {
        let main = path("main")
        let linked = path("linked")
        XCTAssertEqual(shell("git clone -q \(q(upstream)) \(q(main))").status, 0)
        XCTAssertEqual(shell("git -C \(q(main)) worktree add -q \(q(linked)) -b side").status, 0)

        try write("mine", to: linked + "/notes.md")

        let run = shell(try cloneScript(primary: linked, url: upstream))

        XCTAssertEqual(run.status, 0, run.stderr)
        // Reused, not cloned again: still the same worktree of `main`, on its
        // own branch, with the untracked file the user left there.
        XCTAssertTrue(FileManager.default.fileExists(atPath: linked + "/notes.md"))
        XCTAssertEqual(shell("git -C \(q(linked)) rev-parse --abbrev-ref HEAD").stdout
            .trimmingCharacters(in: .whitespacesAndNewlines), "side")
        XCTAssertEqual(
            shell("cd \(q(linked)) && cd \"$(git rev-parse --git-common-dir)\" && pwd -P").stdout
                .trimmingCharacters(in: .whitespacesAndNewlines),
            shell("cd \(q(main))/.git && pwd -P").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    func test_clone_onto_a_file_names_the_problem() throws {
        let primary = path("project")
        try write("x", to: primary)

        let run = shell(try cloneScript(primary: primary, url: upstream))

        XCTAssertNotEqual(run.status, 0)
        let reason = try XCTUnwrap(PeerProjectBootstrap.guardMessage(in: run.stderr))
        XCTAssertTrue(reason.contains("is a file"), reason)
    }

    func test_empty_project_refuses_a_folder_with_files() throws {
        let primary = path("project")
        try FileManager.default.createDirectory(atPath: primary, withIntermediateDirectories: true)
        try write("hi", to: primary + "/a.txt")

        let run = shell(try emptyScript(primary: primary))

        XCTAssertNotEqual(run.status, 0)
        let reason = try XCTUnwrap(PeerProjectBootstrap.guardMessage(in: run.stderr))
        XCTAssertTrue(reason.contains("already has files"), reason)
        XCTAssertFalse(FileManager.default.fileExists(atPath: primary + "/.git"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: primary + "/a.txt"))
    }

    func test_empty_project_refuses_a_folder_inside_another_repository() throws {
        let outer = path("outer")
        XCTAssertEqual(shell("git clone -q \(q(upstream)) \(q(outer))").status, 0)
        let primary = outer + "/sub"

        let run = shell(try emptyScript(primary: primary))

        XCTAssertNotEqual(run.status, 0)
        let reason = try XCTUnwrap(PeerProjectBootstrap.guardMessage(in: run.stderr))
        XCTAssertTrue(reason.contains("inside the Git repository"), reason)
        XCTAssertFalse(FileManager.default.fileExists(atPath: primary),
                       "the folder this run made is rolled back")
    }

    func test_empty_project_still_creates_a_repository_in_a_new_folder() throws {
        let primary = path("project")

        let run = shell(try emptyScript(primary: primary))

        XCTAssertEqual(run.status, 0, run.stderr)
        XCTAssertEqual(shell("git -C \(q(primary)) rev-parse --verify HEAD").status, 0)
    }

    func test_existing_folder_without_git_explains_why_agents_cannot_get_worktrees() throws {
        let primary = path("project")
        try FileManager.default.createDirectory(atPath: primary, withIntermediateDirectories: true)
        try write("x", to: primary + "/f")
        let plan = PeerProjectBootstrap.Plan(
            primaryPath: primary,
            agentCheckouts: [(agent: "a", path: path("project-a"), branch: "agent/a")]
        )
        let script = try XCTUnwrap(
            PeerProjectBootstrap.script(for: plan, gitURL: nil, sourceKind: .existingFolder)
        )

        let run = shell(script)

        XCTAssertNotEqual(run.status, 0)
        let reason = try XCTUnwrap(PeerProjectBootstrap.guardMessage(in: run.stderr))
        XCTAssertTrue(reason.contains("Shared primary checkout"), reason)
    }

    func test_bootstrap_error_shows_only_the_refusal() {
        let error = PeerProjectBootstrap.ProjectBootstrapError.commandFailed(
            "Cloning…\nterm-mesh: /x is a file, not a folder.\n"
        )
        XCTAssertEqual(error.errorDescription, "/x is a file, not a folder.")
        XCTAssertEqual(
            PeerProjectBootstrap.remoteFailureDescription(error, gitURL: "u"),
            "/x is a file, not a folder."
        )
    }

    func test_an_agent_worktree_folder_with_files_stops_setup_and_keeps_the_files() throws {
        let primary = path("project")
        let taken = primary + "-a"
        try FileManager.default.createDirectory(atPath: taken, withIntermediateDirectories: true)
        try write("mine", to: taken + "/mine.txt")
        let plan = PeerProjectBootstrap.Plan(
            primaryPath: primary,
            agentCheckouts: [
                (agent: "a", path: taken, branch: "agent/a"),
                (agent: "b", path: primary + "-b", branch: "agent/b"),
            ]
        )
        let script = try XCTUnwrap(
            PeerProjectBootstrap.script(
                for: plan, gitURL: upstream, sourceKind: .clone, memMeshProjectID: "demo"
            )
        )

        let run = shell(script)

        XCTAssertNotEqual(run.status, 0)
        let reason = try XCTUnwrap(PeerProjectBootstrap.guardMessage(in: run.stderr))
        XCTAssertTrue(reason.contains("agent worktree"), reason)
        XCTAssertTrue(FileManager.default.fileExists(atPath: taken + "/mine.txt"),
                      "rollback must not delete a folder the user had filled")
        XCTAssertFalse(FileManager.default.fileExists(atPath: primary),
                       "the clone this run made is rolled back")
    }

    func test_clone_reuses_a_checkout_whose_origin_uses_an_ssh_alias() throws {
        let primary = path("project")
        XCTAssertEqual(shell("git clone -q \(q(upstream)) \(q(primary))").status, 0)
        XCTAssertEqual(
            shell("git -C \(q(primary)) remote set-url origin git@github-work:x-mesh/term-mesh.git").status,
            0
        )

        let run = shell(try cloneScript(primary: primary, url: "https://github.com/x-mesh/term-mesh"))

        XCTAssertEqual(run.status, 0, run.stderr)
    }

    // MARK: URL identity

    func test_swift_and_shell_agree_on_what_the_same_repository_is() {
        let urls = [
            "git@github.com:X-Mesh/term-mesh.git",
            "ssh://git@github.com:22/x-mesh/term-mesh",
            "ssh://git@github.com/x-mesh/term-mesh.git/",
            "https://github.com/x-mesh/term-mesh",
            "https://user:token@github.com/x-mesh/term-mesh.git",
            "file:///tmp/up.git",
            "/tmp/up.git/",
            "git@github-work:x-mesh/term-mesh",
            "",
        ]
        for url in urls {
            let shellValue = shell(
                PeerProjectBootstrap.shellHelpers + "; tm_norm_url \(q(url))"
            ).stdout.trimmingCharacters(in: .newlines)
            XCTAssertEqual(RepositoryIdentity.normalized(url), shellValue, url)
        }
        XCTAssertTrue(RepositoryIdentity.same(urls[0], urls[1]))
        XCTAssertTrue(RepositoryIdentity.same(urls[0], urls[3]))
        XCTAssertTrue(RepositoryIdentity.same(urls[3], urls[4]))
        XCTAssertTrue(RepositoryIdentity.same(urls[5], urls[6]))
        XCTAssertTrue(RepositoryIdentity.same(urls[0], urls[7]))
        XCTAssertFalse(RepositoryIdentity.same(urls[0], "git@github.com:x-mesh/term-mesh-fork.git"))
        XCTAssertFalse(RepositoryIdentity.same(urls[0], "git@github.com:jinwoo/term-mesh.git"))
    }

    // MARK: sheet inspection

    func test_inspection_judges_each_destination_like_the_script_does() async throws {
        let missing = path("missing")
        let empty = path("empty")
        let files = path("files")
        let same = path("same")
        let other = path("other")
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: files, withIntermediateDirectories: true)
        try write("n", to: files + "/notes.md")
        XCTAssertEqual(shell("git clone -q \(q(upstream)) \(q(same))").status, 0)
        XCTAssertEqual(shell("git clone -q \(q(otherUpstream)) \(q(other))").status, 0)

        func verdict(_ folder: String, _ kind: ProjectSourceKind = .clone) async throws
            -> ProjectFolderInspection.Verdict? {
            let loaded = await ProjectFolderInspection.load(path: folder, host: nil)
            let inspection = try XCTUnwrap(loaded, "could not read \(folder)")
            return inspection.verdict(sourceKind: kind, gitURL: upstream)
        }

        let missingVerdict = try await verdict(missing)
        XCTAssertEqual(missingVerdict, .willCreate)
        let emptyVerdict = try await verdict(empty)
        XCTAssertEqual(emptyVerdict, .willCreate)
        let sameVerdict = try await verdict(same)
        XCTAssertEqual(sameVerdict, .reuse(branch: "main", hasChanges: false))

        let otherVerdict = try await verdict(other)
        guard case let .blocked(reason, free, canOpen)? = otherVerdict else {
            return XCTFail("another repository must block: \(String(describing: otherVerdict))")
        }
        XCTAssertTrue(reason.contains("another repository"))
        XCTAssertEqual(free.map { ($0 as NSString).lastPathComponent }, "other-2")
        XCTAssertTrue(canOpen)

        let filesVerdict = try await verdict(files)
        guard case let .blocked(filesReason, _, _)? = filesVerdict else {
            return XCTFail("a folder with files must block a clone")
        }
        XCTAssertTrue(filesReason.contains("notes.md"), filesReason)

        let emptyInsideRepo = try await verdict(same + "/new", .empty)
        guard case .blocked? = emptyInsideRepo else {
            return XCTFail("an empty project inside another repository must block")
        }
        let cloneInsideRepo = try await verdict(same + "/new", .clone)
        XCTAssertEqual(cloneInsideRepo, .willCreate)

        let loaded = await ProjectFolderInspection.load(path: same, host: nil)
        let sameInspection = try XCTUnwrap(loaded)
        XCTAssertNil(
            sameInspection.verdict(sourceKind: .clone, gitURL: "  "),
            "with no URL yet there is nothing to compare the folder with"
        )
        XCTAssertEqual(
            sameInspection.verdict(sourceKind: .clone, gitURL: upstream, gitBranch: "release"),
            .reuse(branch: "main", hasChanges: false, requestedBranch: "release")
        )
        XCTAssertEqual(
            sameInspection.verdict(sourceKind: .clone, gitURL: upstream, gitBranch: "main"),
            .reuse(branch: "main", hasChanges: false)
        )
    }

    // MARK: helpers

    private func path(_ name: String) -> String {
        (root as NSString).appendingPathComponent(name)
    }

    private func q(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func write(_ text: String, to path: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    private func makeUpstream(_ name: String) throws -> String {
        let bare = path("\(name).git")
        let seed = path("\(name)-seed")
        let commands = [
            "git init -q --bare -b main \(q(bare))",
            "git init -q -b main \(q(seed))",
            "git -C \(q(seed)) -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init",
            "git -C \(q(seed)) push -q \(q(bare)) main",
        ]
        for command in commands {
            let run = shell(command)
            XCTAssertEqual(run.status, 0, "\(command): \(run.stderr)")
        }
        return bare
    }

    /// Built the way a real creation builds it: an agent checkout and the
    /// mem-mesh step come after the primary step. A guard that relies on
    /// `set -e` does nothing there, because `set -e` does not apply inside
    /// any but the last element of an `&&` chain.
    private func cloneScript(primary: String, url: String) throws -> String {
        try XCTUnwrap(
            PeerProjectBootstrap.script(
                for: realisticPlan(primary: primary),
                gitURL: url,
                sourceKind: .clone,
                memMeshProjectID: "demo"
            )
        )
    }

    private func existingScript(primary: String) throws -> String {
        try XCTUnwrap(
            PeerProjectBootstrap.script(
                for: realisticPlan(primary: primary),
                gitURL: nil,
                sourceKind: .existingFolder,
                memMeshProjectID: "demo"
            )
        )
    }

    private func emptyScript(primary: String) throws -> String {
        try XCTUnwrap(
            PeerProjectBootstrap.script(
                for: realisticPlan(primary: primary),
                gitURL: nil,
                sourceKind: .empty,
                memMeshProjectID: "demo"
            )
        )
    }

    private func realisticPlan(primary: String) -> PeerProjectBootstrap.Plan {
        PeerProjectBootstrap.Plan(
            primaryPath: primary,
            agentCheckouts: [(agent: "a", path: primary + "-a", branch: "agent/a")]
        )
    }

    private func shell(_ script: String) -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do { try process.run() } catch { return (-1, "", "\(error)") }
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            String(decoding: stdout, as: UTF8.self),
            String(decoding: stderr, as: UTF8.self)
        )
    }
}

// MARK: - Review plan matches the run

extension ProjectFolderVerdictTests {
    private func planRow(_ name: String, hostKey: String? = nil, directory: String = "") -> TeamAgentRow {
        TeamAgentRow(
            preset: AgentRolePreset(
                id: UUID(), name: name, displayName: name.capitalized,
                cli: "claude", model: "sonnet", color: "blue",
                instructions: "", isBuiltIn: false
            ),
            customInstructions: "",
            hostKey: hostKey,
            hostDirectory: directory
        )
    }

    /// Review draws the plan; Start hands the same list to the progress view,
    /// and the run updates it by id. A plan row the run never reports stays
    /// pending forever and makes "N of M steps" wrong.
    @MainActor
    func test_the_planned_checkout_is_the_step_the_run_reports() async throws {
        let primary = path("demo")
        let rows = [planRow("executor"), planRow("reviewer")]
        let source = ProjectSource(
            hostKey: nil, projectPath: primary, gitURL: upstream, gitBranch: "",
            isolateAgents: true, kind: .clone
        )
        let leader = ProjectLeader(mode: "repl", model: "")

        let planned = try ProjectCreationFlow.plannedRun(
            directory: primary, rows: rows, source: source, leader: leader
        )
        var reported: [String] = []
        _ = try await ProjectCreationFlow.prepareCheckouts(
            name: "demo", rows: rows, source: source, leaderHostKey: nil,
            progress: { event in
                if case .started(let step) = event { reported.append(step.id) }
            }
        )
        PeerProjectBootstrap.finishTransaction(
            PeerProjectBootstrap.transactionKey(name: "demo", sourcePath: primary)
        )

        XCTAssertEqual(reported, [try XCTUnwrap(planned.sourceCheckoutStepID)])
        XCTAssertEqual(
            planned.steps.map(\.id),
            [reported[0], "leader"] + rows.map { "agent:\($0.id.uuidString)" }
        )
        XCTAssertTrue(planned.steps.allSatisfy { $0.status == .pending && $0.attention == nil })
    }

    /// `create` reports an agent's outcome by name and finds the row through
    /// this map; a planned agent row it cannot reach stays pending.
    @MainActor
    func test_every_planned_agent_row_is_reachable_from_the_name_the_run_reports() throws {
        let primary = path("demo")
        let rows = [planRow("executor"), planRow("reviewer", hostKey: "host-a", directory: "/srv/p/demo")]
        let planned = try ProjectCreationFlow.plannedRun(
            directory: primary, rows: rows,
            source: ProjectSource(
                hostKey: nil, projectPath: primary, gitURL: upstream, gitBranch: "",
                isolateAgents: true, kind: .clone
            ),
            leader: ProjectLeader(mode: "repl", model: "")
        )

        let byName = ProjectCreationFlow.agentStepIDsByName(rows)

        XCTAssertEqual(Set(byName.keys), ["executor", "reviewer"])
        XCTAssertEqual(
            Set(byName.values),
            Set(planned.steps.map(\.id).filter { $0.hasPrefix("agent:") })
        )
        XCTAssertTrue(planned.steps.contains { $0.id == ProjectBootStep.leaderID })
    }

    /// A request that skips the sheet still must not cut agent worktrees from
    /// the repository around the chosen folder.
    func test_local_worktrees_are_refused_only_for_a_folder_inside_another_repository() async throws {
        let outer = path("outer")
        XCTAssertEqual(shell("git init -q \(q(outer)) && git -C \(q(outer)) -c user.name=t -c user.email=t@t commit -q --allow-empty -m i").status, 0)
        let nested = outer + "/project"
        try FileManager.default.createDirectory(atPath: nested, withIntermediateDirectories: true)
        let plain = path("plain")
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)

        let nestedState = await RemoteDirectoryLookup.localGitFolderState(at: nested)
        let outerState = await RemoteDirectoryLookup.localGitFolderState(at: outer)
        let plainState = await RemoteDirectoryLookup.localGitFolderState(at: plain)

        let refusal = try XCTUnwrap(nestedState?.localWorktreeRefusal(for: nested))
        XCTAssertTrue(refusal.contains("inside the repository"), refusal)
        XCTAssertEqual(outerState, .repository)
        XCTAssertNil(outerState?.localWorktreeRefusal(for: outer))
        // createTeam refuses a folder with no repository itself, with its reason.
        XCTAssertEqual(plainState, .notRepository)
        XCTAssertNil(plainState?.localWorktreeRefusal(for: plain))
    }

    @MainActor
    func test_a_remote_agent_gets_its_own_checkout_step_on_its_machine() throws {
        let primary = path("demo")
        let remote = planRow("reviewer", hostKey: "host-a", directory: "/srv/p/demo")
        let rows = [planRow("executor"), remote]
        let source = ProjectSource(
            hostKey: nil, projectPath: primary, gitURL: upstream, gitBranch: "",
            isolateAgents: true, kind: .clone
        )

        let planned = try ProjectCreationFlow.plannedRun(
            directory: primary, rows: rows,
            source: source, leader: ProjectLeader(mode: "repl", model: "")
        )

        let localID = try XCTUnwrap(planned.checkoutStepIDsByHost[nil])
        let remoteID = try XCTUnwrap(planned.checkoutStepIDsByHost["host-a"])
        XCTAssertEqual(planned.sourceCheckoutStepID, localID)
        XCTAssertEqual(remoteID, "checkout:host-a:/srv/p/demo")
        let remoteStep = try XCTUnwrap(planned.steps.first { $0.id == remoteID })
        XCTAssertEqual(remoteStep.title, "Clone repository", "other machines always clone the URL")
        let agentStep = try XCTUnwrap(planned.steps.first { $0.id == "agent:\(remote.id.uuidString)" })
        XCTAssertTrue(agentStep.detail.contains("/srv/p/demo-reviewer"), agentStep.detail)
    }
}

// MARK: - One known commit for every member

/// Runs the generated script for real against a local bare origin.
private final class BaselineFixture {
    let root: String
    let origin: String
    let seed: String
    let primary: String
    let agent: String

    struct Run {
        let status: Int32
        let stdout: String
        let stderr: String
        var outcome: PeerProjectBootstrap.Outcome {
            PeerProjectBootstrap.outcome(inScriptOutput: stdout)
        }
        var refusal: String { PeerProjectBootstrap.guardMessage(in: stderr) ?? "" }
    }

    init() throws {
        root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("tm-baseline-\(UUID().uuidString)")
        origin = root + "/origin.git"
        seed = root + "/seed"
        primary = root + "/it's demo"
        agent = primary + "-a"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try git("init -q --bare -b main '\(origin)'")
        try git("init -q -b main '\(seed)'")
        try git("remote add origin '\(origin)'", in: seed)
        try commit("one", in: seed)
        try git("push -q origin main main:old", in: seed)
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func shell(_ script: String, shell: String = "/bin/sh", flags: String = "-c") -> Run {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = [flags, script]
        process.environment = ProcessInfo.processInfo.environment.merging([
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid",
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null",
        ]) { $1 }
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do { try process.run() } catch { return Run(status: -1, stdout: "", stderr: "\(error)") }
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Run(
            status: process.terminationStatus,
            stdout: String(decoding: stdout, as: UTF8.self),
            stderr: String(decoding: stderr, as: UTF8.self)
        )
    }

    @discardableResult
    func git(_ arguments: String, in directory: String? = nil) throws -> String {
        let location = directory.map { "-C \(Self.quote($0)) " } ?? ""
        let run = shell("git -c protocol.file.allow=always \(location)\(arguments)")
        guard run.status == 0 else {
            throw NSError(domain: "git \(arguments): \(run.stderr)", code: Int(run.status))
        }
        return run.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func write(_ text: String, _ file: String, in directory: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: directory + "/" + file))
    }

    func read(_ file: String, in directory: String) -> String? {
        try? String(contentsOfFile: directory + "/" + file, encoding: .utf8)
    }

    @discardableResult
    func commit(_ text: String, file: String = "file.txt", in directory: String) throws -> String {
        try write(text, file, in: directory)
        try git("add -A", in: directory)
        try git("commit -qm '\(text)'", in: directory)
        return try head(directory)
    }

    func head(_ directory: String) throws -> String { try git("rev-parse HEAD", in: directory) }
    func branch(_ directory: String) throws -> String {
        try git("symbolic-ref --short HEAD", in: directory)
    }

    /// The user's own checkout, already at the primary path.
    func clonePrimary(branch: String = "main") throws {
        try git("clone -q -b \(branch) '\(origin)' \(Self.quote(primary))")
    }

    /// A commit only origin has, as after a colleague's push.
    @discardableResult
    func advanceOrigin(_ text: String = "two") throws -> String {
        let sha = try commit(text, in: seed)
        try git("push -q origin main", in: seed)
        return sha
    }

    /// HEAD, branch, index and files, without refreshing the index.
    func state(_ directory: String) throws -> [String] {
        [
            try head(directory), try git("symbolic-ref -q HEAD", in: directory),
            try git("ls-files -s", in: directory),
            try git("--no-optional-locks status --porcelain", in: directory),
        ]
    }

    func script(
        gitURL: String? = nil, branch: String = "", base: String? = nil,
        policy: PeerProjectBootstrap.PrimaryPolicy = .keep,
        kind: ProjectSourceKind = .clone, isolate: Bool = true, useURL: Bool = true,
        agent sharedAgent: Bool = false
    ) throws -> String {
        try XCTUnwrap(PeerProjectBootstrap.script(
            for: PeerProjectBootstrap.Plan(
                primaryPath: primary,
                agentCheckouts: isolate ? [(agent: "a", path: agent, branch: "agent/a")]
                    : sharedAgent ? [(agent: "a", path: primary, branch: "")] : []
            ),
            gitURL: useURL ? (gitURL ?? origin) : nil, gitBranch: branch, sourceKind: kind,
            baseCommit: base, primaryPolicy: policy, memMeshProjectID: "demo"
        ))
    }
}

extension PeerProjectBootstrapTests {
    private static let shells = ["/bin/sh", "/bin/zsh"]

    func test_baseline_agent_starts_at_the_commit_while_a_parked_primary_stays_put() throws {
        for shell in Self.shells {
            let f = try BaselineFixture()
            try f.clonePrimary(branch: "old")
            try f.write("mine", "file.txt", in: f.primary)
            try f.write("note", "untracked.txt", in: f.primary)
            let base = try f.advanceOrigin()
            let before = try f.state(f.primary)

            let run = f.shell(try f.script(base: base), shell: shell)

            XCTAssertEqual(run.status, 0, run.stderr)
            XCTAssertEqual(run.outcome, .init(
                primaryOwned: false, baseCommit: base,
                checkoutCommits: [f.primary: try f.head(f.primary), f.agent: base]
            ))
            XCTAssertEqual(try f.head(f.agent), base)
            XCTAssertEqual(try f.branch(f.agent), "agent/a")
            XCTAssertEqual(try f.state(f.primary), before)
        }
    }

    func test_baseline_clean_leader_fast_forwards_and_reports_the_commit() throws {
        for shell in Self.shells {
            let f = try BaselineFixture()
            try f.clonePrimary()
            let base = try f.advanceOrigin()

            let run = f.shell(try f.script(policy: .align), shell: shell)

            XCTAssertEqual(run.status, 0, run.stderr)
            XCTAssertEqual(run.outcome, .init(
                primaryOwned: false, baseCommit: base, checkoutCommits: [f.primary: base, f.agent: base]
            ))
            XCTAssertEqual(try f.head(f.primary), base)
            XCTAssertEqual(try f.branch(f.primary), "main")
            XCTAssertEqual(try f.head(f.agent), base)
        }
    }

    func test_baseline_fresh_clone_is_owned_and_reports_its_commit() throws {
        let f = try BaselineFixture()
        let base = try f.advanceOrigin()
        let run = f.shell(try f.script(branch: "main", policy: .align))
        XCTAssertEqual(run.status, 0, run.stderr)
        XCTAssertEqual(run.outcome, .init(
            primaryOwned: true, baseCommit: base, checkoutCommits: [f.primary: base, f.agent: base]
        ))
        XCTAssertEqual(try f.head(f.agent), base)
    }

    func test_baseline_without_a_branch_follows_the_upstream_else_the_default_branch() throws {
        let tracked = try BaselineFixture()
        try tracked.clonePrimary(branch: "old")
        let oldTip = try tracked.head(tracked.primary)
        try tracked.advanceOrigin()
        let onUpstream = tracked.shell(try tracked.script(policy: .align))
        XCTAssertEqual(onUpstream.outcome.baseCommit, oldTip, onUpstream.stderr)
        XCTAssertEqual(try tracked.branch(tracked.primary), "old")

        let gone = try BaselineFixture()
        try gone.clonePrimary(branch: "old")
        let base = try gone.advanceOrigin()
        try gone.git("push -q origin :old", in: gone.seed)
        let onDefault = gone.shell(try gone.script(policy: .align))
        XCTAssertEqual(onDefault.outcome.baseCommit, base, onDefault.stderr)
        XCTAssertEqual(try gone.branch(gone.primary), "main")
    }

    func test_baseline_dirty_leader_is_refused_untouched() throws {
        for file in ["file.txt", "untracked.txt"] {
            let f = try BaselineFixture()
            try f.clonePrimary()
            try f.advanceOrigin()
            try f.write("mine", file, in: f.primary)
            let before = try f.state(f.primary)

            let run = f.shell(try f.script(policy: .align))

            XCTAssertNotEqual(run.status, 0)
            XCTAssertTrue(run.refusal.contains("has uncommitted changes"), run.stderr)
            XCTAssertEqual(try f.state(f.primary), before)
            XCTAssertEqual(f.read(file, in: f.primary), "mine")
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.agent))
        }
    }

    private static let kept = "Uncommitted changes stay in this folder; agents start without them"

    func test_baseline_leader_already_at_the_tip_keeps_its_changes_under_both_policies() throws {
        for shell in Self.shells {
            for policy in [PeerProjectBootstrap.PrimaryPolicy.align, .alignAfterBackup] {
                let f = try BaselineFixture()
                try f.clonePrimary()
                let base = try f.head(f.primary)
                try f.write("staged", "file.txt", in: f.primary)
                try f.git("add file.txt", in: f.primary)
                try f.write("staged then edited", "file.txt", in: f.primary)
                try f.write("note", "untracked.txt", in: f.primary)
                let before = try f.state(f.primary)

                let run = f.shell(try f.script(policy: policy), shell: shell)

                XCTAssertEqual(run.status, 0, run.stderr)
                XCTAssertFalse(run.stderr.contains(PeerProjectBootstrap.workAtRiskMarkerPrefix), run.stderr)
                XCTAssertEqual(run.outcome.baseCommit, base)
                XCTAssertTrue(run.outcome.keptChanges)
                XCTAssertEqual(run.outcome.keptChangesSummary, Self.kept)
                XCTAssertNil(run.outcome.backupSummary)
                XCTAssertEqual(try f.state(f.primary), before)
                XCTAssertEqual(try f.git("show :file.txt", in: f.primary), "staged")
                XCTAssertEqual(f.read("file.txt", in: f.primary), "staged then edited")
                XCTAssertEqual(f.read("untracked.txt", in: f.primary), "note")
                XCTAssertEqual(try f.git("stash list", in: f.primary), "")
                XCTAssertEqual(try f.head(f.agent), base)
                XCTAssertEqual(f.read("file.txt", in: f.agent), "one")
                XCTAssertNil(f.read("untracked.txt", in: f.agent))
            }
        }
    }

    func test_baseline_clean_leader_at_the_tip_reports_no_kept_changes() throws {
        let f = try BaselineFixture()
        try f.clonePrimary()

        let run = f.shell(try f.script(policy: .align))

        XCTAssertEqual(run.status, 0, run.stderr)
        XCTAssertEqual(run.outcome.baseCommit, try f.head(f.primary))
        XCTAssertFalse(run.outcome.keptChanges)
        XCTAssertNil(run.outcome.keptChangesSummary)
    }

    func test_baseline_leader_at_the_tip_keeps_a_dirty_submodule() throws {
        let f = try BaselineFixture()
        let library = f.root + "/library"
        try f.git("init -q -b main '\(library)'")
        try f.commit("lib one", in: library)
        try f.git("submodule add -q '\(library)' sub", in: f.seed)
        try f.git("commit -qm submodule", in: f.seed)
        try f.git("push -q origin main", in: f.seed)
        try f.git("clone -q --recurse-submodules '\(f.origin)' \(BaselineFixture.quote(f.primary))")
        let base = try f.head(f.primary)
        let sub = f.primary + "/sub"
        try f.write("edited", "file.txt", in: sub)
        try f.write("new", "extra.txt", in: sub)

        for policy in [PeerProjectBootstrap.PrimaryPolicy.align, .alignAfterBackup] {
            let run = f.shell(try f.script(policy: policy))

            XCTAssertEqual(run.status, 0, run.stderr)
            XCTAssertEqual(run.outcome.baseCommit, base)
            XCTAssertTrue(run.outcome.keptChanges)
            XCTAssertNil(run.outcome.backupSummary)
            XCTAssertEqual(try f.head(f.primary), base)
            XCTAssertEqual(f.read("file.txt", in: sub), "edited")
            XCTAssertEqual(f.read("extra.txt", in: sub), "new")
        }
        XCTAssertEqual(try f.git("stash list", in: f.primary), "")
        XCTAssertEqual(try f.git("stash list", in: sub), "")
    }

    func test_baseline_leader_one_commit_behind_with_changes_still_asks() throws {
        for shell in Self.shells {
            let f = try BaselineFixture()
            try f.clonePrimary()
            try f.write("staged", "file.txt", in: f.primary)
            try f.git("add file.txt", in: f.primary)
            try f.write("note", "untracked.txt", in: f.primary)
            try f.advanceOrigin()
            let before = try f.state(f.primary)

            let run = f.shell(try f.script(policy: .align), shell: shell)

            XCTAssertNotEqual(run.status, 0)
            XCTAssertTrue(run.stderr.contains("\(PeerProjectBootstrap.workAtRiskMarkerPrefix)changes"), run.stderr)
            XCTAssertTrue(run.refusal.contains("has uncommitted changes"), run.stderr)
            XCTAssertFalse(run.outcome.keptChanges)
            XCTAssertEqual(try f.state(f.primary), before)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.agent))
        }
    }

    func test_baseline_merge_in_progress_at_the_tip_is_refused_under_both_policies() throws {
        let f = try BaselineFixture()
        try f.clonePrimary()
        let base = try f.head(f.primary)
        try f.git("checkout -q -b side", in: f.primary)
        try f.commit("side", file: "side.txt", in: f.primary)
        try f.git("checkout -q main", in: f.primary)
        try f.git("merge -q --no-commit --no-ff side", in: f.primary)
        let before = try f.state(f.primary)

        for policy in [PeerProjectBootstrap.PrimaryPolicy.align, .alignAfterBackup] {
            let run = f.shell(try f.script(policy: policy))

            XCTAssertNotEqual(run.status, 0)
            XCTAssertTrue(run.refusal.contains("merge, rebase or bisect in progress"), run.stderr)
            XCTAssertEqual(try f.head(f.primary), base)
            XCTAssertEqual(try f.state(f.primary), before)
        }
        XCTAssertEqual(try f.git("stash list", in: f.primary), "")
    }

    func test_baseline_explicit_branch_at_its_tip_keeps_changes() throws {
        let f = try BaselineFixture()
        try f.clonePrimary(branch: "old")
        let old = try f.head(f.primary)
        try f.advanceOrigin()
        try f.write("mine", "file.txt", in: f.primary)
        let before = try f.state(f.primary)

        let run = f.shell(try f.script(branch: "old", policy: .align))

        XCTAssertEqual(run.status, 0, run.stderr)
        XCTAssertEqual(run.outcome.baseCommit, old)
        XCTAssertTrue(run.outcome.keptChanges)
        XCTAssertEqual(try f.state(f.primary), before)
        XCTAssertEqual(try f.branch(f.primary), "old")
    }

    func test_baseline_explicit_branch_moves_a_clean_leader_to_that_branch() throws {
        let f = try BaselineFixture()
        try f.clonePrimary()
        let old = try f.git("rev-parse origin/old", in: f.primary)
        try f.advanceOrigin()

        let run = f.shell(try f.script(branch: "old", policy: .align))

        XCTAssertEqual(run.status, 0, run.stderr)
        XCTAssertEqual(run.outcome.baseCommit, old)
        XCTAssertFalse(run.outcome.keptChanges)
        XCTAssertEqual(try f.branch(f.primary), "old")
        XCTAssertEqual(try f.head(f.primary), old)
        XCTAssertEqual(try f.head(f.agent), old)
    }

    /// The app runs the script with `sh -lc`, so the user's login profile
    /// runs first.
    func test_baseline_runs_under_a_login_shell_as_the_app_starts_it() throws {
        let f = try BaselineFixture()
        try f.clonePrimary()
        try f.write("mine", "file.txt", in: f.primary)
        let tip = try f.advanceOrigin()

        let refused = f.shell(try f.script(policy: .align), flags: "-lc")
        XCTAssertNotEqual(refused.status, 0)
        XCTAssertTrue(refused.stderr.contains("\(PeerProjectBootstrap.workAtRiskMarkerPrefix)changes"), refused.stderr)

        let saved = f.shell(try f.script(policy: .alignAfterBackup), flags: "-lc")
        XCTAssertEqual(saved.status, 0, saved.stderr)
        XCTAssertEqual(saved.outcome.baseCommit, tip)
        XCTAssertNotNil(saved.outcome.backupStash)
        XCTAssertEqual(try f.head(f.primary), tip)

        try f.write("again", "file.txt", in: f.primary)
        let kept = f.shell(try f.script(policy: .align), flags: "-lc")
        XCTAssertEqual(kept.status, 0, kept.stderr)
        XCTAssertTrue(kept.outcome.keptChanges)
        XCTAssertEqual(f.read("file.txt", in: f.primary), "again")
    }

    func test_baseline_unpushed_commits_are_refused_untouched() throws {
        let f = try BaselineFixture()
        try f.clonePrimary()
        try f.advanceOrigin()
        try f.commit("local", in: f.primary)
        let before = try f.state(f.primary)

        let run = f.shell(try f.script(policy: .align))

        XCTAssertNotEqual(run.status, 0)
        XCTAssertTrue(run.refusal.contains("not on origin"), run.stderr)
        XCTAssertEqual(try f.state(f.primary), before)
    }

    /// The branch being switched to can hold unpushed work of its own.
    func test_baseline_unpushed_commits_on_the_requested_branch_are_refused_then_saved() throws {
        let f = try BaselineFixture()
        try f.clonePrimary()
        let local = try f.commit("local", in: f.primary)
        try f.git("checkout -q old", in: f.primary)
        let base = try f.advanceOrigin()

        let refused = f.shell(try f.script(branch: "main", policy: .align))
        XCTAssertNotEqual(refused.status, 0)
        XCTAssertTrue(refused.refusal.contains("does not fast-forward"), refused.stderr)
        XCTAssertEqual(try f.git("rev-parse main", in: f.primary), local)

        let saved = f.shell(try f.script(branch: "main", policy: .alignAfterBackup))
        XCTAssertEqual(saved.status, 0, saved.stderr)
        XCTAssertEqual(try f.head(f.primary), base)
        let ref = try XCTUnwrap(saved.outcome.backupRefs.first)
        XCTAssertEqual(try f.git("rev-parse \(ref)", in: f.primary), local)
    }

    func test_baseline_backup_saves_commits_and_changes_before_the_reset() throws {
        for shell in Self.shells {
            let f = try BaselineFixture()
            try f.clonePrimary()
            let base = try f.advanceOrigin()
            let local = try f.commit("local", in: f.primary)
            try f.write("edited", "file.txt", in: f.primary)
            try f.write("note", "untracked.txt", in: f.primary)

            let run = f.shell(try f.script(policy: .alignAfterBackup), shell: shell)

            XCTAssertEqual(run.status, 0, run.stderr)
            XCTAssertEqual(try f.head(f.primary), base)
            XCTAssertEqual(try f.git("status --porcelain", in: f.primary), "")
            XCTAssertEqual(run.outcome.backupRefs.count, 1)
            let ref = try XCTUnwrap(run.outcome.backupRefs.first)
            let stash = try XCTUnwrap(run.outcome.backupStash)
            XCTAssertEqual(try f.git("rev-parse \(ref)", in: f.primary), local)

            // A rollback of the transaction leaves both.
            let plan = PeerProjectBootstrap.Plan(
                primaryPath: f.primary,
                agentCheckouts: [(agent: "a", path: f.agent, branch: "agent/a")]
            )
            _ = f.shell(try XCTUnwrap(PeerProjectBootstrap.cleanupScript(for: plan, instanceTag: "a")))
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.agent))

            try f.git("checkout -q --detach \(ref)", in: f.primary)
            try f.git("stash apply -q \(stash)", in: f.primary)
            XCTAssertEqual(f.read("file.txt", in: f.primary), "edited")
            XCTAssertEqual(f.read("untracked.txt", in: f.primary), "note")
        }
    }

    /// The step after the backup fails, so the caller gets no markers: the
    /// refusal itself has to name the backup, and rollback must keep it.
    func test_baseline_failure_after_a_backup_names_it_and_keeps_it() throws {
        let f = try BaselineFixture()
        try f.clonePrimary()
        try f.advanceOrigin()
        try f.write("edited", "file.txt", in: f.primary)
        try FileManager.default.createDirectory(atPath: f.agent, withIntermediateDirectories: true)
        try f.write("keep", "keep.txt", in: f.agent)

        let run = f.shell(try f.script(policy: .alignAfterBackup))

        XCTAssertNotEqual(run.status, 0)
        let stash = try f.git("rev-parse refs/stash", in: f.primary)
        XCTAssertTrue(run.refusal.contains(stash), run.stderr)
        XCTAssertEqual(f.read("keep.txt", in: f.agent), "keep")
    }

    func test_baseline_switches_branch_without_moving_the_old_one() throws {
        let f = try BaselineFixture()
        try f.clonePrimary(branch: "old")
        let old = try f.head(f.primary)
        let base = try f.advanceOrigin()

        let run = f.shell(try f.script(branch: "main", policy: .align))

        XCTAssertEqual(run.status, 0, run.stderr)
        XCTAssertEqual(try f.branch(f.primary), "main")
        XCTAssertEqual(try f.head(f.primary), base)
        XCTAssertEqual(try f.git("rev-parse old", in: f.primary), old)
        XCTAssertEqual(try f.git("rev-parse --abbrev-ref 'main@{upstream}'", in: f.primary), "origin/main")
    }

    /// A file the user has ignored has no copy in a stash or a commit.
    func test_baseline_does_not_overwrite_an_ignored_file() throws {
        let f = try BaselineFixture()
        try f.clonePrimary()
        try f.write("local.cfg\n", ".git/info/exclude", in: f.primary)
        try f.write("secret", "local.cfg", in: f.primary)
        try f.commit("theirs", file: "local.cfg", in: f.seed)
        try f.git("push -q origin main", in: f.seed)

        for policy in [PeerProjectBootstrap.PrimaryPolicy.align, .alignAfterBackup] {
            let run = f.shell(try f.script(policy: policy))
            XCTAssertNotEqual(run.status, 0)
            XCTAssertEqual(f.read("local.cfg", in: f.primary), "secret")
        }
    }

    func test_baseline_refuses_a_dirty_submodule_under_both_policies() throws {
        let f = try BaselineFixture()
        let library = f.root + "/library"
        try f.git("init -q -b main '\(library)'")
        try f.commit("lib one", in: library)
        try f.git("submodule add -q '\(library)' sub", in: f.seed)
        try f.git("commit -qm submodule", in: f.seed)
        try f.git("push -q origin main", in: f.seed)
        try f.git("clone -q --recurse-submodules '\(f.origin)' \(BaselineFixture.quote(f.primary))")
        let sub = f.primary + "/sub"

        // Origin moves the submodule pointer. The files under it stay at the
        // old commit after the first run, and that must not block the next.
        let libraryTip = try f.commit("lib two", in: library)
        try f.git("fetch -q origin", in: f.seed + "/sub")
        try f.git("checkout -q \(libraryTip)", in: f.seed + "/sub")
        let base = try f.commit("bump", in: f.seed)
        try f.git("push -q origin main", in: f.seed)
        for _ in 0..<2 {
            let run = f.shell(try f.script(policy: .align))
            XCTAssertEqual(run.status, 0, run.stderr)
            XCTAssertEqual(try f.head(f.primary), base)
        }

        try f.write("edited", "file.txt", in: sub)
        try f.advanceOrigin()
        for policy in [PeerProjectBootstrap.PrimaryPolicy.align, .alignAfterBackup] {
            let run = f.shell(try f.script(policy: policy))
            XCTAssertNotEqual(run.status, 0)
            XCTAssertTrue(run.refusal.contains("submodule"), run.stderr)
            XCTAssertEqual(try f.head(f.primary), base)
            XCTAssertEqual(f.read("file.txt", in: sub), "edited")
        }
        XCTAssertEqual(try f.git("stash list", in: f.primary), "")
    }

    func test_baseline_fetch_failure_stops_instead_of_using_head() throws {
        let f = try BaselineFixture()
        try f.clonePrimary()
        let head = try f.head(f.primary)
        let align = try f.script(policy: .align)
        let follow = try f.script(base: head)
        try FileManager.default.moveItem(atPath: f.origin, toPath: f.origin + ".away")

        for script in [align, follow] {
            let run = f.shell(script)
            XCTAssertNotEqual(run.status, 0)
            XCTAssertTrue(run.refusal.contains("Could not fetch from origin"), run.stderr)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.agent))
        }
    }

    func test_baseline_missing_commit_asks_for_a_push() throws {
        for shell in Self.shells {
            let f = try BaselineFixture()
            try f.clonePrimary()
            let unpushed = try f.commit("unpushed", in: f.seed)

            let run = f.shell(try f.script(base: unpushed), shell: shell)

            XCTAssertNotEqual(run.status, 0)
            XCTAssertTrue(run.refusal.contains("Push the commit the leader is on first"), run.stderr)
            XCTAssertTrue(run.refusal.contains(unpushed), run.stderr)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.agent))
            XCTAssertThrowsError(try f.git("rev-parse --verify agent/a", in: f.primary))
        }
    }

    /// Same instance tag, so the same paths and branches. Origin may have
    /// moved between the attempts.
    func test_baseline_retry_adopts_the_checkout_and_moves_it_to_the_new_commit() throws {
        let f = try BaselineFixture()
        try f.clonePrimary()
        let first = f.shell(try f.script(policy: .align))
        XCTAssertEqual(first.status, 0, first.stderr)
        let again = f.shell(try f.script(policy: .align))
        XCTAssertEqual(again.status, 0, again.stderr)
        XCTAssertEqual(again.outcome, first.outcome)

        let base = try f.advanceOrigin()
        let moved = f.shell(try f.script(policy: .align))
        XCTAssertEqual(moved.status, 0, moved.stderr)
        XCTAssertEqual(try f.head(f.agent), base)

        try f.commit("agent work", in: f.agent)
        let work = try f.head(f.agent)
        let refused = f.shell(try f.script(policy: .align))
        XCTAssertNotEqual(refused.status, 0)
        XCTAssertTrue(refused.refusal.contains("earlier attempt"), refused.stderr)
        XCTAssertEqual(try f.head(f.agent), work)
    }

    func test_baseline_existing_folder_keeps_its_primary_and_head() throws {
        let f = try BaselineFixture()
        try f.clonePrimary(branch: "old")
        try f.write("mine", "file.txt", in: f.primary)
        try f.advanceOrigin()
        let before = try f.state(f.primary)
        let head = try f.head(f.primary)

        for useURL in [false, true] {
            let run = f.shell(try f.script(kind: .existingFolder, useURL: useURL))
            XCTAssertEqual(run.status, 0, run.stderr)
            XCTAssertEqual(run.outcome.baseCommit, useURL ? head : nil)
            XCTAssertEqual(try f.head(f.agent), head)
            XCTAssertEqual(try f.state(f.primary), before)
        }
    }

    /// A late agent has no repository URL. A commit the host already has needs
    /// no network; one it lacks is fetched.
    func test_baseline_late_agent_fetches_only_a_commit_the_host_lacks() throws {
        let f = try BaselineFixture()
        try f.clonePrimary(branch: "old")
        let base = try f.advanceOrigin()
        let fetched = f.shell(try f.script(base: base, kind: .existingFolder, useURL: false))
        XCTAssertEqual(fetched.status, 0, fetched.stderr)
        XCTAssertEqual(try f.head(f.agent), base)
        XCTAssertEqual(try f.branch(f.primary), "old")

        try f.git("worktree remove --force \(BaselineFixture.quote(f.agent))", in: f.primary)
        try f.git("branch -qD agent/a", in: f.primary)
        try f.git("remote remove origin", in: f.primary)
        let local = try f.head(f.primary)
        let present = f.shell(try f.script(base: local, kind: .existingFolder, useURL: false))
        XCTAssertEqual(present.status, 0, present.stderr)
        XCTAssertEqual(try f.head(f.agent), local)

        let missing = f.shell(try f.script(
            base: String(repeating: "a", count: 40), kind: .existingFolder, useURL: false
        ))
        XCTAssertNotEqual(missing.status, 0)
        XCTAssertTrue(missing.refusal.contains("Could not fetch"), missing.stderr)
    }

    func test_baseline_commit_is_read_from_a_checkout_and_noise_is_rejected() throws {
        let f = try BaselineFixture()
        let run = f.shell("echo motd; " + PeerProjectBootstrap.headCommitScript(path: f.seed))
        XCTAssertEqual(run.outcome.baseCommit, try f.head(f.seed))
        XCTAssertNotEqual(f.shell(PeerProjectBootstrap.headCommitScript(path: f.root)).status, 0)
        XCTAssertNil(PeerProjectBootstrap.commitID("HEAD"))
        XCTAssertNil(PeerProjectBootstrap.commitID(""))
    }

    @MainActor
    func test_baseline_leader_is_prepared_before_the_source_and_its_commit_is_shared() async throws {
        let f = try BaselineFixture()
        try f.clonePrimary()
        let base = try f.advanceOrigin()
        let source = ProjectSource(
            hostKey: nil, projectPath: f.primary, gitURL: f.origin, gitBranch: "",
            isolateAgents: true, kind: .clone
        )
        let prepared = try await ProjectCreationFlow.prepareCheckouts(
            name: "baseline", rows: [], source: source, leaderHostKey: nil
        )
        XCTAssertEqual(prepared.baseCommit, base)
        XCTAssertEqual(try f.head(f.primary), base)

        let remoteLed = ProjectSource(
            hostKey: "host-a", projectPath: "/srv/p/demo", gitURL: f.origin, gitBranch: "",
            isolateAgents: true, kind: .clone
        )
        let run = try ProjectCreationFlow.plannedRun(
            directory: f.primary, rows: [], source: remoteLed,
            leader: ProjectLeader(mode: "repl", model: "")
        )
        XCTAssertTrue(run.steps[0].id.hasPrefix("checkout:local:"), "\(run.steps.map(\.id))")
        XCTAssertEqual(run.steps[1].id, run.sourceCheckoutStepID)
    }

    /// Another recorded folder can be an agent's worktree, so a missing leader
    /// record has to read as unknown.
    @MainActor
    func test_baseline_late_agent_reads_only_the_leaders_own_checkout() {
        func team(_ endpoint: LeaderEndpoint) -> TeamOrchestrator.Team {
            var team = TeamOrchestrator.Team(
                id: "demo", leaderSessionId: "s", leaderMode: "claude", leaderModel: "opus",
                leaderPanelId: UUID(), leaderEndpoint: endpoint, workingDirectory: "/local/demo",
                workspaceId: UUID(), agents: [], createdAt: Date(), worktreeMode: "off"
            )
            team.remoteProjectLocations = [.init(hostKey: "host-a", path: "/srv/demo-executor")]
            return team
        }
        XCTAssertEqual(
            TeamOrchestrator.leaderCheckoutPath(team: team(.local), recordedDirectory: nil), "/local/demo"
        )
        let remote = team(.peer(hostKey: "host-a"))
        XCTAssertNil(TeamOrchestrator.leaderCheckoutPath(team: remote, recordedDirectory: nil))
        XCTAssertEqual(
            TeamOrchestrator.leaderCheckoutPath(team: remote, recordedDirectory: "/srv/demo"), "/srv/demo"
        )
        var adopted = remote
        adopted.remotePresentationHostKey = "host-a"
        XCTAssertEqual(
            TeamOrchestrator.leaderCheckoutPath(team: adopted, recordedDirectory: nil), "/local/demo"
        )
    }

    // MARK: Work the leader would lose

    private func risk(_ run: BaselineFixture.Run) -> [PeerProjectBootstrap.WorkAtRisk] {
        // The two shapes a failed run reaches the caller in.
        let local = PeerProjectBootstrap.workAtRisk(
            in: PeerProjectBootstrap.ProjectBootstrapError.commandFailed(run.stderr)
        )
        XCTAssertEqual(local, PeerProjectBootstrap.workAtRisk(
            in: PeerHostReadinessError.sshFailed(run.stdout + "\n" + run.stderr)
        ))
        return local
    }

    func test_decision_marker_names_each_kind_of_work_a_backup_saves() throws {
        for shell in Self.shells {
            let f = try BaselineFixture()
            try f.clonePrimary()
            try f.advanceOrigin()
            try f.write("note", "untracked.txt", in: f.primary)
            XCTAssertEqual(risk(f.shell(try f.script(policy: .align), shell: shell)), [.changes])

            try f.commit("local", in: f.primary)
            XCTAssertEqual(risk(f.shell(try f.script(policy: .align), shell: shell)), [.commits])

            try f.write("edited", "file.txt", in: f.primary)
            XCTAssertEqual(risk(f.shell(try f.script(policy: .align), shell: shell)), [.changes, .commits])

            try f.git("checkout -q -f old", in: f.primary)
            XCTAssertEqual(
                risk(f.shell(try f.script(branch: "main", policy: .align), shell: shell)), [.branch]
            )
        }
    }

    func test_decision_marker_is_absent_when_a_backup_does_not_help() throws {
        let fetch = try BaselineFixture()
        try fetch.clonePrimary()
        try fetch.write("edited", "file.txt", in: fetch.primary)
        try FileManager.default.moveItem(atPath: fetch.origin, toPath: fetch.origin + ".away")

        let nested = try BaselineFixture()
        try nested.clonePrimary()
        try nested.advanceOrigin()
        try nested.write("edited", "file.txt", in: nested.primary)
        try nested.git("init -q inner", in: nested.primary)

        let merging = try BaselineFixture()
        try merging.clonePrimary()
        try merging.advanceOrigin("theirs")
        try merging.commit("mine", in: merging.primary)
        try merging.git("fetch -q", in: merging.primary)
        _ = try? merging.git("merge -q origin/main", in: merging.primary)

        let elsewhere = try BaselineFixture()
        try elsewhere.clonePrimary(branch: "old")
        try elsewhere.write("edited", "file.txt", in: elsewhere.primary)
        try elsewhere.git("worktree add -q ../elsewhere main", in: elsewhere.primary)

        for (f, sentence) in [
            (fetch, "Could not fetch"), (nested, "nested repository"),
            (merging, "in progress"), (elsewhere, "another worktree"),
        ] {
            let run = f.shell(try f.script(branch: "main", policy: .align))
            XCTAssertNotEqual(run.status, 0)
            XCTAssertTrue(run.refusal.contains(sentence), run.stderr)
            XCTAssertEqual(risk(run), [], run.stderr)
        }
        XCTAssertEqual(PeerProjectBootstrap.workAtRisk(in: URLError(.timedOut)), [])
    }

    // MARK: Agents that work in the primary itself

    func test_shared_clone_made_by_this_run_is_put_on_the_commit_and_a_branch() throws {
        for shell in Self.shells {
            // The leader is on another branch than the clone's default one.
            let f = try BaselineFixture()
            try f.git("checkout -q -b feature", in: f.seed)
            let base = try f.commit("feature", in: f.seed)
            try f.git("push -q origin feature", in: f.seed)
            let run = f.shell(try f.script(base: base, isolate: false, agent: true), shell: shell)
            XCTAssertEqual(run.status, 0, run.stderr)
            XCTAssertTrue(run.outcome.primaryOwned)
            XCTAssertEqual(try f.head(f.primary), base)
            XCTAssertEqual(try f.branch(f.primary), "feature")

            // Origin moved on after the leader's placement.
            let late = try BaselineFixture()
            let first = try late.head(late.seed)
            try late.advanceOrigin()
            try late.git("push -q origin :old", in: late.seed)
            let second = late.shell(try late.script(base: first, isolate: false, agent: true), shell: shell)
            XCTAssertEqual(second.status, 0, second.stderr)
            XCTAssertEqual(try late.head(late.primary), first)
            XCTAssertEqual(try late.branch(late.primary), "main")
        }
    }

    func test_shared_existing_primary_is_refused_unless_it_is_on_the_commit() throws {
        let f = try BaselineFixture()
        try f.clonePrimary(branch: "old")
        try f.write("mine", "file.txt", in: f.primary)
        let own = try f.head(f.primary)
        let base = try f.advanceOrigin()
        let before = try f.state(f.primary)

        let refused = f.shell(try f.script(base: base, isolate: false, agent: true))
        XCTAssertNotEqual(refused.status, 0)
        XCTAssertTrue(refused.refusal.contains("choose separate worktrees"), refused.stderr)
        XCTAssertEqual(risk(refused), [])
        XCTAssertEqual(try f.state(f.primary), before)

        let equal = f.shell(try f.script(base: own, isolate: false, agent: true))
        XCTAssertEqual(equal.status, 0, equal.stderr)
        XCTAssertEqual(try f.state(f.primary), before)

        // A source machine that runs no agent has nobody to put on the commit.
        let noAgent = f.shell(try f.script(base: base, isolate: false))
        XCTAssertEqual(noAgent.status, 0, noAgent.stderr)
        XCTAssertEqual(try f.state(f.primary), before)
    }

    // MARK: The commit each checkout starts on

    func test_start_commit_of_agents_that_share_another_machines_primary() throws {
        for shell in Self.shells {
            let f = try BaselineFixture()
            let base = try f.head(f.seed)
            try f.advanceOrigin()
            let script = try f.script(base: base, isolate: false, agent: true)
            for attempt in ["cloned", "existing"] {
                let run = f.shell(script, shell: shell)
                XCTAssertEqual(run.status, 0, "\(attempt): \(run.stderr)")
                XCTAssertEqual(run.outcome.checkoutCommits, [f.primary: base], attempt)
            }
            try f.git("reset -q --hard origin/main", in: f.primary)
            let refused = f.shell(script, shell: shell)
            XCTAssertNotEqual(refused.status, 0)
            XCTAssertEqual(refused.outcome.checkoutCommits, [:])
        }
    }

    /// Start As Is and an existing folder both cut worktrees from the primary's
    /// HEAD, and neither moves a worktree that a retry finds.
    func test_start_commit_without_a_base_is_what_each_checkout_is_on() throws {
        for (kind, useURL) in [(ProjectSourceKind.clone, true), (.existingFolder, false)] {
            for shell in Self.shells {
                let f = try BaselineFixture()
                try f.clonePrimary(branch: "old")
                let head = try f.commit("own", in: f.primary)
                try f.write("mine", "file.txt", in: f.primary)
                let script = try f.script(kind: kind, useURL: useURL)

                let first = f.shell(script, shell: shell)
                XCTAssertEqual(first.status, 0, first.stderr)
                XCTAssertEqual(first.outcome.checkoutCommits, [f.primary: head, f.agent: head])

                let moved = try f.commit("later", in: f.primary)
                let retry = f.shell(script, shell: shell)
                XCTAssertEqual(retry.status, 0, retry.stderr)
                XCTAssertEqual(retry.outcome.checkoutCommits, [f.primary: moved, f.agent: head])
                XCTAssertEqual(try f.head(f.agent), head)
                let fields = TeamOrchestrator.startCommitFields(
                    memberStartCommit: retry.outcome.checkoutCommits[f.agent],
                    leaderStartCommit: retry.outcome.checkoutCommits[f.primary]
                )
                XCTAssertEqual(fields["matches_leader_start"] as? Bool, false)
            }
        }
    }

    func test_start_commit_is_absent_for_a_folder_without_one() throws {
        let f = try BaselineFixture()
        try FileManager.default.createDirectory(atPath: f.primary, withIntermediateDirectories: true)
        for repository in [false, true] {
            if repository { try f.git("init -q", in: f.primary) }
            for shell in Self.shells {
                let run = f.shell(
                    try f.script(kind: .existingFolder, isolate: false, useURL: false), shell: shell
                )
                XCTAssertEqual(run.status, 0, run.stderr)
                XCTAssertEqual(run.outcome.checkoutCommits, [:])
            }
        }
    }

    @MainActor
    func test_start_commit_of_the_leader_and_local_members_reaches_the_caller() async throws {
        for gitURL in [true, false] {
            let f = try BaselineFixture()
            try f.clonePrimary(branch: "old")
            let head = try f.commit("own", in: f.primary)
            let prepared = try await ProjectCreationFlow.prepareCheckouts(
                name: "start", rows: [],
                source: ProjectSource(
                    hostKey: nil, projectPath: f.primary, gitURL: gitURL ? f.origin : "", gitBranch: "",
                    isolateAgents: false, kind: gitURL ? .clone : .existingFolder
                ),
                leaderHostKey: nil, leaderPrimaryPolicy: .keep
            )
            XCTAssertEqual(prepared.leaderStartCommit, head)
            XCTAssertEqual(prepared.localProjectPath, f.primary)
            XCTAssertEqual(prepared.localProjectCommit, head)
        }
    }

    // MARK: The typed error and its answer

    private func source(_ f: BaselineFixture, kind: ProjectSourceKind = .clone) -> ProjectSource {
        ProjectSource(
            hostKey: nil, projectPath: f.primary, gitURL: f.origin, gitBranch: "",
            isolateAgents: true, kind: kind
        )
    }

    /// The second machine does not exist, so reaching it would throw
    /// `remoteHostUnavailable` instead.
    @MainActor
    func test_leader_work_is_a_typed_error_thrown_before_any_other_placement() async throws {
        let f = try BaselineFixture()
        try f.clonePrimary()
        try f.advanceOrigin()
        try f.write("edited", "file.txt", in: f.primary)
        let before = try f.state(f.primary)
        var started: [String] = []
        let rows = [planRowForBaseline(hostKey: "missing-host", directory: "/srv/p/demo")]
        do {
            _ = try await ProjectCreationFlow.prepareCheckouts(
                name: "decision", rows: rows, source: source(f), leaderHostKey: nil,
                progress: { if case .started(let step) = $0 { started.append(step.id) } }
            )
            XCTFail("a dirty leader needs a decision")
        } catch ProjectCreationFlow.CreationError.leaderWorkAtRisk(let work) {
            XCTAssertEqual(work, .init(hostKey: nil, host: "This Mac", path: f.primary, kinds: [.changes]))
        }
        XCTAssertEqual(started.count, 1, "\(started)")
        XCTAssertEqual(try f.state(f.primary), before)
        XCTAssertEqual(try f.git("worktree list --porcelain", in: f.primary)
            .components(separatedBy: "worktree ").count, 2)
    }

    @MainActor
    func test_leader_work_answer_covers_one_attempt() async throws {
        let f = try BaselineFixture()
        try f.clonePrimary()
        let old = try f.head(f.primary)
        let base = try f.advanceOrigin()
        try f.write("edited", "file.txt", in: f.primary)

        let asIs = try await ProjectCreationFlow.prepareCheckouts(
            name: "decision", rows: [], source: source(f), leaderHostKey: nil, leaderPrimaryPolicy: .keep
        )
        XCTAssertEqual(asIs.baseCommit, old)
        XCTAssertEqual(f.read("file.txt", in: f.primary), "edited")

        let backedUp = try await ProjectCreationFlow.prepareCheckouts(
            name: "decision", rows: [], source: source(f), leaderHostKey: nil,
            leaderPrimaryPolicy: .alignAfterBackup
        )
        XCTAssertEqual(backedUp.baseCommit, base)
        let stash = try f.git("rev-parse refs/stash", in: f.primary)
        XCTAssertTrue(
            RemoteWorkLogBuffer.shared.entries.contains { $0.message.contains(stash) },
            "the backup's name has to outlive the sheet"
        )

        try f.advanceOrigin("three")
        try f.write("again", "file.txt", in: f.primary)
        do {
            _ = try await ProjectCreationFlow.prepareCheckouts(
                name: "decision", rows: [], source: source(f), leaderHostKey: nil
            )
            XCTFail("the earlier answer must not carry over")
        } catch ProjectCreationFlow.CreationError.leaderWorkAtRisk {}
        XCTAssertEqual(f.read("file.txt", in: f.primary), "again")
    }

    func test_leader_work_dialog_says_what_each_answer_does() {
        let work = ProjectCreationFlow.LeaderWorkAtRisk(
            hostKey: "h", host: "mac-studio", path: "/srv/demo", kinds: [.changes, .commits]
        )
        let text = NewProjectView.leaderWorkMessage(work, isolatesAgents: true)
        for part in [
            "/srv/demo on mac-studio",
            "uncommitted or untracked changes and commits that are not on origin",
            "kept there", "Remote-work log", "leader's current commit",
            "uncommitted changes are not in their copies",
        ] {
            XCTAssertTrue(text.contains(part), "\(part): \(text)")
        }
        XCTAssertFalse(
            NewProjectView.leaderWorkMessage(work, isolatesAgents: false).contains("not in their copies")
        )
    }

    @MainActor
    func test_texts_say_a_reused_clone_is_moved() throws {
        let clone = NewProjectView.reuseDescription(sourceKind: .clone, branch: "main", hasChanges: true, use: .leader)
        XCTAssertTrue(clone.contains("moved to the latest commit of its branch on origin"), clone)
        XCTAssertTrue(clone.contains("asked before anything is reset"), clone)
        XCTAssertFalse(clone.contains("as it is"), clone)
        let switched = NewProjectView.reuseDescription(
            sourceKind: .clone, branch: "main", hasChanges: false, requestedBranch: "release", use: .leader
        )
        XCTAssertTrue(switched.contains("switched to release"), switched)
        XCTAssertTrue(NewProjectView.reuseDescription(
            sourceKind: .empty, branch: "main", hasChanges: false, use: .leader
        ).contains("used as it is"))

        for (use, sentence) in [
            (NewProjectView.FolderUse.worktreeSource, "their own worktrees at the leader's commit"),
            (.sharedByAgents, "setup stops unless it is already on the leader's commit"),
        ] {
            let elsewhere = NewProjectView.reuseDescription(
                sourceKind: .clone, branch: "main", hasChanges: true, requestedBranch: "release", use: use
            )
            XCTAssertTrue(elsewhere.contains("fetched but not moved"), elsewhere)
            XCTAssertTrue(elsewhere.contains(sentence), elsewhere)
            XCTAssertFalse(elsewhere.contains("switched"), elsewhere)
            XCTAssertFalse(elsewhere.contains("asked before"), elsewhere)
        }

        let f = try BaselineFixture()
        func command(_ kind: ProjectSourceKind) throws -> String {
            try XCTUnwrap(ProjectCreationFlow.plannedRun(
                directory: f.primary, rows: [], source: source(f, kind: kind),
                leader: ProjectLeader(mode: "repl", model: "")
            ).steps[0].command)
        }
        XCTAssertTrue(try command(.clone).contains("pull --ff-only origin"))
        XCTAssertFalse(try command(.existingFolder).contains("pull"))
    }

    private func planRowForBaseline(hostKey: String, directory: String) -> TeamAgentRow {
        TeamAgentRow(
            preset: AgentRolePreset(
                id: UUID(), name: "a", displayName: "A", cli: "claude", model: "sonnet",
                color: "blue", instructions: "", isBuiltIn: false
            ),
            customInstructions: "", hostKey: hostKey, hostDirectory: directory
        )
    }
}
