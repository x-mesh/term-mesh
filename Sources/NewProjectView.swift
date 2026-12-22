import AppKit
import Foundation
import SwiftUI

struct ProjectBootStep: Identifiable, Equatable {
    enum Status: Equatable {
        case pending
        case running
        case completed
        case failed(String)
    }

    /// What is already known about a step before the run starts. Shown on
    /// Review only; the run itself reports through `status`.
    enum Attention: Equatable {
        /// Worth knowing; nothing to fix.
        case note(String)
        case warning(String)
        case blocked(String)
    }

    let id: String
    let order: Int
    var title: String
    var detail: String
    var command: String?
    var status: Status
    var attention: Attention? = nil

    /// The part of the run a step belongs to, read from the ids `create`
    /// reports: checkouts, then the leader with its agents, then cleanup.
    enum Phase: Int, CaseIterable {
        case folders, team, cleanup

        var title: String {
            switch self {
            case .folders: "Prepare folders"
            case .team: "Start the team"
            case .cleanup: "Clean up"
            }
        }
    }

    /// The plan and the run must name a step the same way, or its row stays
    /// pending: both build these ids here.
    static let leaderID = "leader"
    static func agentID(rowID: UUID) -> String { "agent:\(rowID.uuidString)" }

    var phase: Phase {
        if id.hasPrefix("checkout:") { return .folders }
        if id == Self.leaderID || id.hasPrefix("agent:") { return .team }
        return .cleanup
    }

    /// Agents start under their leader, so their rows sit one level in.
    var isSubstep: Bool { id.hasPrefix("agent:") }

    struct Section: Equatable {
        let phase: Phase
        let steps: [ProjectBootStep]
        var completedCount: Int { steps.filter { $0.status == .completed }.count }
    }

    static func sections(_ steps: [ProjectBootStep]) -> [Section] {
        let sorted = steps.sorted { $0.order < $1.order }
        return Phase.allCases.compactMap { phase in
            let members = sorted.filter { $0.phase == phase }
            return members.isEmpty ? nil : Section(phase: phase, steps: members)
        }
    }

    /// How far the run is, for the progress bar: a running step counts half,
    /// so the bar moves when a long step starts and not only when it ends.
    static func progressFraction(_ steps: [ProjectBootStep]) -> Double {
        guard !steps.isEmpty else { return 0 }
        let done = steps.reduce(0.0) { total, step in
            switch step.status {
            case .completed, .failed: total + 1
            case .running: total + 0.5
            case .pending: total
            }
        }
        return done / Double(steps.count)
    }
}

/// The New Project sheet's steps. Any step can be opened at any time; the
/// order is only the order most people fill them in.
enum NewProjectStep: Int, CaseIterable, Identifiable {
    case project, team, review

    var id: Int { rawValue }

    /// A taken name is fixed on the Project step, so a sheet opened or left on
    /// another step goes there; clearing the conflict leaves the user where
    /// they are.
    func afterNameConflictChange(blocks: Bool) -> NewProjectStep {
        blocks ? .project : self
    }

    var title: String {
        switch self {
        case .project: "Project"
        case .team: "Team"
        case .review: "Review"
        }
    }
}

/// One reason the project cannot start yet, and the step where it is fixed.
/// CLIs the leader or an agent will run on a machine that, as last asked,
/// does not have them. Only what was actually answered counts: a machine not
/// asked yet, or whose check did not finish, says nothing.
enum RemoteCLICheck {
    struct Missing: Equatable {
        /// The plan row it belongs to: the leader's or that agent's.
        let stepID: String
        let message: String
    }

    /// Remote machines the leader or an agent will run on, once launchable:
    /// a host is connected before it reports its bin dirs, and asking in
    /// between misses a CLI installed in one of them.
    static func hostsToAsk(
        leaderHostKey: String?,
        rows: [TeamAgentRow],
        hosts: [HostEntry]
    ) -> [HostEntry] {
        let keys = Set(([leaderHostKey] + rows.map(\.hostKey)).compactMap { $0 })
        return hosts.filter { keys.contains($0.id) && $0.isLaunchable }
    }

    /// Host and the bin dirs it reported, so a reconnect that reports
    /// other dirs is asked again.
    static func cacheKey(_ host: HostEntry) -> String {
        ([host.id] + host.hostCLIBinDirs).joined(separator: "\u{0}")
    }

    static func missing(
        leaderCLI: String,
        leaderHostKey: String?,
        rows: [TeamAgentRow],
        availability: [String: TeamOrchestrator.RemoteCLIAvailability],
        hostName: (String) -> String
    ) -> [Missing] {
        let known = Set(AgentRolePreset.knownCLIs)
        var result: [Missing] = []
        if let hostKey = leaderHostKey, known.contains(leaderCLI),
           let found = availability[hostKey]?.leader, !found.contains(leaderCLI) {
            result.append(Missing(
                stepID: ProjectBootStep.leaderID,
                message: "\(leaderCLI) is not installed on \(hostName(hostKey)), where the leader runs."
            ))
        }
        for row in rows {
            let cli = row.preset.cli.isEmpty ? "claude" : row.preset.cli
            guard let hostKey = row.hostKey, known.contains(cli),
                  let found = availability[hostKey]?.member, !found.contains(cli) else { continue }
            result.append(Missing(
                stepID: ProjectBootStep.agentID(rowID: row.id),
                message: "\(cli) is not installed on \(hostName(hostKey)), where \(row.preset.name) runs."
            ))
        }
        return result
    }
}

struct CreationBlocker: Equatable {
    enum Kind: Equatable {
        /// Something is wrong with what was entered. Said out loud.
        case blocking
        /// Something is not entered yet. Only keeps Create off: an empty
        /// form is not a problem to warn about.
        case incomplete
        /// Likely to fail, but the check behind it can be wrong, so Create
        /// stays on. Marks its step and is listed on Review.
        case warning
    }

    /// Whether this one keeps Create off.
    var blocksCreate: Bool { kind != .warning }

    /// What the sheet knows when it decides what keeps Create off.
    struct Inputs {
        var projectConflict: String?
        var placement: (step: NewProjectStep, message: String)?
        var folder: String?
        var remoteMemberCannotStayRunning = false
        var missingRemoteCLIs: [RemoteCLICheck.Missing] = []
        var sharedFolderReason: String?
        var folderState: RemoteDirectoryLookup.GitFolderState?
        var sourceKind: ProjectSourceKind
        var branch: String
        var branchPresence: RepositoryBranchLookup.Presence
        var gitURL: String
        var directory: String
        var projectName: String
    }

    static func collect(_ input: Inputs) -> [CreationBlocker] {
        var blockers: [CreationBlocker] = []
        if let message = input.projectConflict {
            blockers.append(.init(step: .project, message: message))
        }
        if let placement = input.placement {
            blockers.append(.init(step: placement.step, message: placement.message))
        }
        if let message = input.folder {
            blockers.append(.init(step: .project, message: message))
        }
        if input.remoteMemberCannotStayRunning {
            blockers.append(.init(
                step: .team,
                message: "An agent's machine cannot keep it running in a Project yet. See the agent list for which one."
            ))
        }
        for missing in input.missingRemoteCLIs {
            blockers.append(.init(step: .team, message: missing.message, kind: .warning))
        }
        // A plain folder shared by its agents is ordinary use; only a folder
        // that looks like a repository but cannot give worktrees is a surprise.
        if let reason = input.sharedFolderReason, input.folderState != .notRepository {
            blockers.append(.init(step: .project, message: reason, kind: .warning))
        }
        if input.sourceKind == .clone, input.branchPresence == .missing {
            blockers.append(.init(
                step: .project,
                message: "\(RepositoryBranchLookup.singleLine(input.branch)) is not a branch of this repository.",
                kind: .warning
            ))
        }
        if input.sourceKind == .clone, input.gitURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            blockers.append(.init(step: .project, message: "Enter a repository URL.", kind: .incomplete))
        }
        if input.directory.isEmpty {
            blockers.append(.init(step: .project, message: "Choose a folder.", kind: .incomplete))
        }
        if input.projectName.isEmpty {
            blockers.append(.init(step: .project, message: "Enter a Project name.", kind: .incomplete))
        }
        return blockers
    }

    let step: NewProjectStep
    let message: String
    var kind: Kind = .blocking

    /// Steps that carry a problem to fix, for the step header's marks.
    static func flaggedSteps(_ blockers: [CreationBlocker]) -> Set<NewProjectStep> {
        Set(blockers.filter { $0.kind != .incomplete }.map(\.step))
    }

    /// The sentence the footer shows in place of the summary, if any.
    static func footerMessage(error: String?, blockers: [CreationBlocker]) -> String? {
        error ?? blockers.first(where: { $0.kind == .blocking })?.message
    }
}

private extension Optional where Wrapped == ProjectBootStep.Attention {
    var isNilOrNote: Bool {
        switch self {
        case nil, .note?: true
        default: false
        }
    }
}

enum ProjectCreationEvent: Equatable {
    case planned(ProjectBootStep)
    case started(ProjectBootStep)
    case completed(id: String, detail: String?)
    case failed(id: String, message: String)
}

/// Starting a project: what it is, where it lives, and who works on it.
///
/// The New Agent Team sheet was doing this job because it was the only thing
/// that could compose a team, and most of it is wrong for the question.
/// "Resume from previous team" is a team's lifecycle, not a project's. Pair
/// mode, worktree isolation, execution mode and auto-recycle are knobs for a
/// team you are about to run, asked of someone who has not decided what they
/// are building yet. A project is made once and lived in; a team is made often
/// and thrown away.
///
/// So this asks the project's questions and hands the rest to the same
/// composer the team sheet uses. One definition of agent composition, two
/// places that present it — because the moment there are two, they drift, and
/// today they did.
struct NewProjectView: View {
    /// `localDirectory` is where the window opens here; `rows` already carry
    /// the machine and path each member actually works in.
    let onCreate: (
        _ name: String,
        _ localDirectory: String,
        _ rows: [TeamAgentRow],
        _ source: ProjectSource,
        _ leader: ProjectLeader,
        _ leaderPrimaryPolicy: PeerProjectBootstrap.PrimaryPolicy,
        _ progress: @escaping @MainActor (ProjectCreationEvent) -> Void
    ) async throws -> ProjectCreationFlow.CreationResult
    let onClose: () -> Void
    /// The window-local workspace owner. Project conflict actions must route
    /// through this exact manager rather than a process-global active window.
    let tabManager: TabManager
    /// Undo a creation that came up incomplete: the team, its workspace, and
    /// the checkouts it made on every peer.
    ///
    /// The default is deliberately a no-op rather than a required argument —
    /// the previews and tests that build this sheet have nothing to discard.
    var onDiscard: (_ name: String) async -> Void = { _ in }
    /// Local repositories the app already knows about. Their `origin` remotes
    /// become lightweight autocomplete suggestions; no home-directory scan is
    /// needed just to open this sheet.
    let repositoryDirectories: [String]
    /// Roots that may contain projects not currently open in term-mesh.
    /// Discovery is shallow, bounded and runs off-main.
    let repositorySearchRoots: [String]

    @State private var directory: String = ""
    /// A remote parent chosen through the directory browser. Clone/empty
    /// destinations keep following the project name inside this parent;
    /// directly typing an exact path still opts out through `folderEdited`.
    @State private var customDestinationParent: String?
    @State private var name: String = ""
    @State private var sourceKind: ProjectSourceKind = .clone
    @State private var nameEdited = false
    /// Whether the folder has been typed into directly, which stops the name
    /// from moving it.
    @State private var folderEdited = false
    /// Placement inheritance is transient form state. TeamAgentRow keeps the
    /// resolved host for the existing creation API.
    @State private var knownAgentIDs: Set<UUID> = []
    @State private var inheritedAgentIDs: Set<UUID> = []
    @State private var agents: [TeamAgentRow] = []
    @State private var delegationLevel: ProjectDelegationLevel = .appDefault()
    /// The machine the leader and primary checkout live on.
    ///
    /// Asked first because everything after it depends on the answer. A folder
    /// on this Mac is chosen with a file panel; a folder on another machine is
    /// a path typed against that machine's own conventions, and no panel here
    /// can browse it. Getting this backwards meant offering a local picker for
    /// a directory that was never going to be local.
    @State private var runsOnHostKey: String?
    /// Where the project comes from. A folder that is already there, or a
    /// repository to clone onto that machine.
    @State private var gitURL: String = ""
    @State private var gitBranch: String = ""
    @State private var repositoryBranches: [String] = []
    @State private var defaultRepositoryBranch: String?
    @State private var isLoadingRepositoryBranches = false
    @State private var repositoryBranchError: String?
    @State private var branchEdited = false
    @State private var repositoryURLSuggestions: [String] = []
    @State private var isLoadingRepositorySuggestions = false
    @State private var remoteDirectorySuggestions: [String] = []
    @State private var isLoadingRemoteDirectorySuggestions = false
    @State private var remoteDirectorySuggestionError: String?
    @State private var showsRemoteDirectoryBrowser = false
    @State private var remoteDirectoryBrowserPath = ""
    @State private var remoteDirectoryListing: RemoteDirectoryListing?
    @State private var isLoadingRemoteDirectoryBrowser = false
    @State private var remoteDirectoryBrowserError: String?
    @State private var agentEnvironmentInventory: PeerHostDoctor.BinaryInventory?
    @State private var isLoadingAgentEnvironment = false
    @State private var agentEnvironmentProbeFailed = false
    /// How many of `repositoryURLSuggestions` came from disk. The rest are
    /// from the account catalog. Kept as a count rather than a second list so
    /// matching and selection keep working on one array.
    @State private var localRepositoryCount = 0
    @State private var remoteRepositoryCount = 0
    @State private var repositoryScanTruncated = false
    @State private var currentStep: NewProjectStep = Self.initialStep

    private static var initialStep: NewProjectStep {
        #if DEBUG
        // Lets a socket test open the sheet on a given step, since moving
        // between steps otherwise needs a click.
        if let raw = UserDefaults.standard.object(forKey: "termMesh.debug.newProjectStep") as? Int,
           let step = NewProjectStep(rawValue: raw) {
            return step
        }
        #endif
        return .project
    }
    @State private var showsAdvancedOptions = false
    @FocusState private var focusedField: Field?

    private enum Field {
        case repositoryURL
        case repositoryBranch
        case name
        case directory
    }
    /// Whether each agent gets its own checkout.
    ///
    /// On by default because agents sharing one directory collide in every way
    /// that matters — one branch between them, one set of files, one
    /// dependency tree with several writers — and the collision is quiet until
    /// it is expensive.
    @State private var isolateAgents = true
    /// What the existing folder is to Git, keyed by host and path so a result
    /// never outlives its folder. nil while unread.
    @State private var existingFolderGit: (id: String, state: RemoteDirectoryLookup.GitFolderState)?
    /// What each remote machine answered about its agent CLIs, by host key.
    /// Kept per machine, so switching back to one does not ask it again.
    /// Keyed by `RemoteCLICheck.cacheKey`, so a reconnect that reports other bin
    /// dirs is asked again.
    @State private var remoteCLIAvailability: [String: TeamOrchestrator.RemoteCLIAvailability] = [:]
    /// What is at the clone or empty-project destination, read on the
    /// machine that will hold it. nil while unread or when the read failed.
    @State private var folderInspection: ProjectFolderInspection?
    @State private var isInspectingFolder = false
    /// Bumped by "Check again" so the same folder is read once more.
    @State private var folderInspectionRound = 0
    /// The folder "Open as Existing folder" carries across the source switch,
    /// which otherwise clears the path.
    @State private var pendingExistingFolderPath: String?
    /// Who runs the project.
    ///
    /// An agent CLI, not the manual console. A project's leader is the thing
    /// that reads the work and decides who does what — that is the job of a
    /// model, and the REPL is a keyboard shortcut list for a person driving by
    /// hand. It stays on the menu for anyone who wants it and it is not what
    /// starting a project means.
    @State private var leaderCli = "claude"
    @State private var leaderModel = "opus"
    @State private var leaderEffort = ""
    @State private var selectedTeamPresetId: TemplateID?
    @State private var appliedTeamSignature: TeamSignature?
    @State private var showingSavePreset = false
    @State private var showingManagePresets = false
    @State private var savePresetName = ""
    @State private var presetSaveConfirmation: String?
    @State private var presetError: String?
    @State private var creationError: String?
    @State private var showsCreationProgress = false
    @State private var creationStartedAt: Date?
    @State private var bootSteps: [ProjectBootStep] = []
    /// Whether the in-sheet activity log is open. Opened automatically the
    /// first time something fails, because that is when its contents stop
    /// being noise and start being the answer.
    @State private var showsActivityLog = false
    @ObservedObject private var workLog = RemoteWorkLogBuffer.shared
    @State private var showsBootCommands = true
    @State private var showsFailureDetail = false
    @State private var isDiscarding = false
    @State private var isResolvingConflict = false
    @State private var pendingConflictDiscardTeamName: String?
    @State private var pendingOwnedRecordRemoval: TeamOrchestrator.ProjectConflictRecord?
    @State private var pendingStaleRecordRepair: TeamOrchestrator.ProjectConflictRecord?
    /// A conflict discovered after Create began (for example another window's
    /// reservation) is not necessarily visible in the advisory snapshot yet.
    /// Keep that typed result until the user changes the Project identity.
    @State private var submissionConflict: TeamOrchestrator.ProjectNameConflict?
    @State private var pendingLeaderWork: ProjectCreationFlow.LeaderWorkAtRisk?
    @State private var agentPlacementMode: AgentPlacementMode = .sameAsLeader
    @State private var allAgentsHostKey: String?
    @State private var peerHostEditorContext: PeerHostEditorContext?

    enum AgentPlacementMode: String, CaseIterable {
        case sameAsLeader
        case allOnOneMachine
        case perAgent

        var label: String {
            switch self {
            case .sameAsLeader: "Same as leader"
            case .allOnOneMachine: "All on one machine"
            case .perAgent: "Choose per agent"
            }
        }
    }

    @ObservedObject private var presetManager = AgentRolePresetManager.shared
    @ObservedObject private var teamTemplateManager = TeamTemplateManager.shared
    @ObservedObject private var providerDetector = ProviderDetector.shared
    @ObservedObject private var hostStore = RemoteHostStore.shared

    private struct TeamSignature: Equatable {
        struct Agent: Equatable {
            let role: String
            let cli: String
            let model: String
            let effort: String
            let instructions: String
        }

        let leaderCli: String
        let leaderModel: String?
        let leaderEffort: String?
        let agents: [Agent]
    }

    private var trimmedDirectory: String {
        directory.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var effectiveName: String {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        // Empty in, empty out. `URL(fileURLWithPath: "")` resolves against the
        // process directory and hands back "/" as its last component, which
        // then appends to a project root as nothing at all — the predicted
        // folder came out as the root itself, the name was read back off it,
        // and every agent checkout landed as a sibling of the root rather than
        // inside the project.
        guard !trimmedDirectory.isEmpty else { return "" }
        return URL(fileURLWithPath: trimmedDirectory).lastPathComponent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if showsCreationProgress {
                bootProgressView
            } else {
                stepHeader
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch currentStep {
                        case .project:
                            projectFields
                            remoteCollisionDetails
                        case .team:
                            remoteCLINotices
                            teamPresetRow
                            teamRuntimeRow
                            TeamAgentComposer(
                                agents: $agents,
                                workingDirectory: trimmedDirectory,
                                onComposionChanged: {},
                                defaultModel: AgentRolePreset.defaultModel(for: "claude"),
                                usesCompactRows: true,
                                requiresDurableRemoteMembers: true,
                                supportsDefaultPlacement: true,
                                defaultHostKey: defaultAgentHostKey,
                                defaultHostDirectory: defaultAgentHostDirectory,
                                inheritedAgentIDs: inheritedAgentIDs,
                                showsPlacementControls: agentPlacementMode == .perAgent,
                                showsBulkPlacementControls: false,
                                onAgentPlacementChanged: { id, inheritsDefault in
                                    if inheritsDefault {
                                        inheritedAgentIDs.insert(id)
                                    } else {
                                        inheritedAgentIDs.remove(id)
                                    }
                                }
                            )
                        case .review:
                            reviewStep
                        }
                    }
                    .padding(20)
                }
            }
            Divider()
            activityLogSection
            Divider()
            footer
        }
        // Tall enough that the collision card's decisive rows — its leader
        // state, who owns the record, and how old the roster is — are not the
        // part that falls below the fold.
        .frame(width: 1060, height: 680)
        // Attached here rather than to the Project step's fields: those
        // leave the hierarchy on the other steps, and their reactions with
        // them.
        .onChange(of: gitURL) { _, value in
            branchEdited = false
            gitBranch = ""
            repositoryBranches = []
            defaultRepositoryBranch = nil
            repositoryBranchError = nil
            // SwiftUI may call the TextField binding setter while installing
            // the control, which marks an untouched empty Name as edited.
            // An empty field still means "infer it"; only preserve a
            // non-empty name the user actually supplied.
            guard sourceKind == .clone,
                  Self.shouldInferProjectName(
                    currentName: name,
                    nameWasEdited: nameEdited
                  ),
                  let inferred = Self.projectName(fromRepositoryURL: value) else { return }
            name = inferred
            applyDerivedDestination()
        }
        .onChange(of: sourceKind) { _, kind in
            nameEdited = false
            folderEdited = false
            customDestinationParent = nil
            if kind == .empty {
                gitURL = ""
                gitBranch = ""
                name = ""
                focusedField = .name
            } else if kind == .clone {
                focusedField = .repositoryURL
            } else {
                gitURL = ""
                gitBranch = ""
                directory = pendingExistingFolderPath ?? ""
                pendingExistingFolderPath = nil
                focusedField = .directory
            }
            applyDerivedDestination()
        }
        .onChange(of: name) { _, _ in
            applyDerivedDestination()
        }
        .onChange(of: directory) { _, newValue in
            guard sourceKind == .existingFolder, !nameEdited else { return }
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            name = URL(fileURLWithPath: trimmed).lastPathComponent
        }
        .onChange(of: runsOnHostKey) { _, newHost in
            applyRunsOn(newHost)
            applyDerivedDestination()
        }
        // A name conflict found on submit is shown with the name field; a
        // Review page that still offers Create would hide it.
        .onChange(of: projectNameConflict.blocksCreate, initial: true) { _, blocks in
            currentStep = currentStep.afterNameConflictChange(blocks: blocks)
        }
        .onAppear {
            applyInitialTeamPreset()
            adoptProjectMachineForNewRows()
            applyDerivedDestination()
            focusedField = .repositoryURL
            #if DEBUG
            applyDebugPrefillIfAsked()
            showDebugProgressPreviewIfAsked()
            #endif
        }
        .task(id: repositoryDiscoveryID) {
            let directories = repositoryDirectories
            let roots = repositorySearchRoots
            isLoadingRepositorySuggestions = true
            let local = await Task.detached(priority: .utility) {
                RepositoryURLAutocomplete.loadOriginURLs(
                    from: directories,
                    searching: roots
                )
            }.value
            guard !Task.isCancelled else { return }
            // Show what is on disk immediately; the account catalog needs the
            // network and must not hold up a list that is already usable.
            repositoryURLSuggestions = local
            localRepositoryCount = local.count
            remoteRepositoryCount = 0
            repositoryScanTruncated = RepositoryURLAutocomplete.truncatedRepositoryScan
            isLoadingRepositorySuggestions = false

            let remote = await GitHubRepositoryCatalog.load()
            guard !Task.isCancelled, !remote.isEmpty else { return }
            // Anything already cloned stays under its local entry — the same
            // repository listed twice would be two identical rows.
            var seen = Set(local)
            let fresh = remote.filter { seen.insert($0).inserted }
            guard !fresh.isEmpty else { return }
            repositoryURLSuggestions = local + fresh
            remoteRepositoryCount = fresh.count
        }
        .task(id: branchLookupID) {
            await loadRepositoryBranches()
        }
        .task(id: remoteDirectoryAutocompleteID) {
            await loadRemoteDirectorySuggestions()
        }
        .task(id: existingFolderGitLookupID) {
            await detectExistingFolderGitWorkTree()
        }
        .task(id: remoteCLILookupID) {
            await loadRemoteCLIAvailability()
        }
        .task(id: folderInspectionID) {
            await inspectDestinationFolder()
        }
        .task(id: selectedHostAgentEnvironmentID) {
            await loadSelectedHostAgentEnvironment()
        }
        .onChange(of: agents.map(\.id)) { _, _ in
            adoptProjectMachineForNewRows()
        }
        .onChange(of: projectConflictInputID) { _, _ in
            submissionConflict = nil
        }
        .onChange(of: creationError != nil) { _, failed in
            // The lines that explain a failure are already in the buffer by
            // the time the message appears. Open onto them rather than
            // printing a file path and asking the user to go find them.
            if failed { showsActivityLog = true }
        }
        .sheet(isPresented: $showingSavePreset) {
            savePresetSheet
        }
        .sheet(isPresented: $showingManagePresets) {
            TeamPresetManagerSheet(
                manager: teamTemplateManager,
                selectedId: $selectedTeamPresetId,
                onDeleteSelected: {
                    appliedTeamSignature = nil
                }
            )
        }
        .sheet(item: $peerHostEditorContext) { context in
            PeerHostEditorView(
                context: context,
                onSave: { profile in
                    PeerHostProfileStore.shared.upsert(profile)
                    peerHostEditorContext = nil
                },
                onRepair: { profile in
                    await hostStore.repairConnection(using: profile)
                },
                onCancel: { peerHostEditorContext = nil }
            )
        }
        .alert("Preset could not be saved", isPresented: Binding(
            get: { presetError != nil },
            set: { if !$0 { presetError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(presetError ?? "")
        }
        .confirmationDialog(
            "Discard incomplete Project?",
            isPresented: Binding(
                get: { pendingConflictDiscardTeamName != nil },
                set: { if !$0 { pendingConflictDiscardTeamName = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Discard Project", role: .destructive) {
                guard let teamName = pendingConflictDiscardTeamName else { return }
                pendingConflictDiscardTeamName = nil
                performConflictDiscard(teamName: teamName)
            }
            Button("Keep Project", role: .cancel) {
                pendingConflictDiscardTeamName = nil
            }
        } message: {
            Text(
                "This stops the Project and removes its workspace plus any "
                    + "checkouts term-mesh created. Existing user-owned folders are kept."
            )
        }
        .confirmationDialog(
            "The leader's folder has work that is not on origin",
            isPresented: Binding(
                get: { pendingLeaderWork != nil },
                set: { if !$0 { pendingLeaderWork = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingLeaderWork
        ) { _ in
            Button("Back Up and Reset") {
                pendingLeaderWork = nil
                startCreation(leaderPrimaryPolicy: .alignAfterBackup)
            }
            .keyboardShortcut(.defaultAction)
            Button("Start As Is") {
                pendingLeaderWork = nil
                startCreation(leaderPrimaryPolicy: .keep)
            }
            Button("Cancel", role: .cancel) {
                pendingLeaderWork = nil
            }
        } message: { work in
            Text(Self.leaderWorkMessage(work, isolatesAgents: effectiveIsolation))
        }
        .confirmationDialog(
            "Delete remote Project record?",
            isPresented: Binding(
                get: { pendingOwnedRecordRemoval != nil },
                set: { if !$0 { pendingOwnedRecordRemoval = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Project record", role: .destructive) {
                guard let record = pendingOwnedRecordRemoval else { return }
                pendingOwnedRecordRemoval = nil
                removeOwnedProjectRecord(record)
            }
            Button("Keep record", role: .cancel) {
                pendingOwnedRecordRemoval = nil
            }
        } message: {
            if let record = pendingOwnedRecordRemoval,
               case let .remote(_, hostName) = record.location {
                Text(
                    "This removes the Project record \(record.identity.projectID ?? "unknown") "
                        + "at \(record.identity.workingDirectory ?? "an unrecorded path") on \(hostName) "
                        + "and stops the panes only it referenced: its leader shell and any agent panes. "
                        + "The Project can no longer be opened from this record. The daemon workspace, "
                        + "its own shell and all files stay in place."
                )
            }
        }
        .confirmationDialog(
            "Reclaim this Project name?",
            isPresented: Binding(
                get: { pendingStaleRecordRepair != nil },
                set: { if !$0 { pendingStaleRecordRepair = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Reclaim Name", role: .destructive) {
                guard let record = pendingStaleRecordRepair else { return }
                pendingStaleRecordRepair = nil
                repairStaleProjectRecord(record)
            }
            Button("Keep record", role: .cancel) {
                pendingStaleRecordRepair = nil
            }
        } message: {
            if let record = pendingStaleRecordRepair,
               case let .remote(_, hostName) = record.location {
                Text(
                    "Another installation published the Project record "
                        + "\(record.identity.projectID ?? "unknown") at "
                        + "\(record.identity.workingDirectory ?? "an unrecorded path") on \(hostName). "
                        + "The host checks it twice before removing it and refuses while anything "
                        + "behind it is still running, so this takes a few seconds. It keeps a backup, "
                        + "and the workspace, its shell, every other Project and all files stay in place."
                )
            }
        }
        .accessibilityIdentifier("newProject.sheet")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder.badge.plus")
                .foregroundStyle(.tint)
            Text("New Project")
                .font(.system(size: 15, weight: .semibold))
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var bootProgressView: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(creationError == nil ? "Starting \(effectiveName)" : "Could not start \(effectiveName)")
                        .font(.title3.weight(.semibold))
                    Text(bootProgressSummary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if creationError == nil, let creationStartedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(Self.elapsedText(from: creationStartedAt, to: context.date))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .padding(.bottom, 10)

            ProgressView(value: ProjectBootStep.progressFraction(bootSteps))
                .progressViewStyle(.linear)
                .tint(creationError == nil ? Color.accentColor : Color.red)
                .padding(.horizontal, 24)
                .padding(.bottom, 14)
                .accessibilityIdentifier("newProject.bootProgress.bar")

            Divider()

            ScrollView {
                bootStepList(bootSteps)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 8)
            }

            Divider()
            if creationError != nil, showsFailureDetail {
                bootFailureDetail
            }
            Toggle("Show launch commands", isOn: $showsBootCommands)
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.caption)
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
        }
        .accessibilityIdentifier("newProject.bootProgress")
    }

    /// What is known about the failure, opened by Troubleshoot.
    ///
    /// The actions themselves live in the sheet's one footer — a second row of
    /// buttons here meant two Retries and two default-action shortcuts.
    private var bootFailureDetail: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(failedStepMessages, id: \.self) { message in
                Text(message)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Text("Full log: \(RemoteWorkLog.path)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text("A machine that cannot be reached at all shows up in Settings → Peer Hosts → Test.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal, 24)
        .padding(.bottom, 12)
        .accessibilityIdentifier("newProject.failure.detail")
    }

    private var failedStepMessages: [String] {
        var messages = bootSteps
            .sorted(by: { $0.order < $1.order })
            .compactMap { step -> String? in
                guard case let .failed(message) = step.status else { return nil }
                return "\(step.title): \(message)"
            }
        // A failure with no step to pin it on still has to be readable.
        if messages.isEmpty, let creationError {
            messages = [creationError]
        }
        return messages
    }

    /// The run's steps grouped by phase, as Review shows them before Start and
    /// the progress view shows them after.
    private func bootStepList(_ steps: [ProjectBootStep]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(ProjectBootStep.sections(steps), id: \.phase) { section in
                HStack(alignment: .firstTextBaseline) {
                    Text(section.phase.title.uppercased())
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    // Before the run every count is "0 of N", which says nothing.
                    if section.steps.contains(where: { $0.status != .pending }) {
                        // Verbatim: as a localized key, "%lld of %lld" picks up
                        // an unrelated Korean translation ("N줄 중 N줄").
                        Text(verbatim: "\(section.completedCount) of \(section.steps.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.top, section.phase == ProjectBootStep.sections(steps).first?.phase ? 4 : 14)
                .padding(.bottom, 2)
                .accessibilityIdentifier("newProject.bootSection.\(section.phase)")
                ForEach(section.steps) { step in
                    bootStepRow(step)
                        .padding(.leading, step.isSubstep ? 26 : 0)
                    if step.id != section.steps.last?.id {
                        Divider()
                            .padding(.leading, step.isSubstep ? 56 : 30)
                    }
                }
            }
        }
    }

    private func bootStepRow(_ step: ProjectBootStep) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                switch (step.status, step.attention) {
                case (.pending, .blocked?):
                    Image(systemName: "xmark.octagon.fill")
                        .foregroundStyle(.orange)
                case (.pending, .warning?):
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                case (.pending, .note?), (.pending, nil):
                    Image(systemName: "circle")
                        .foregroundStyle(.tertiary)
                case (.running, _):
                    ProgressView()
                        .controlSize(.small)
                case (.completed, _):
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                case (.failed, _):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
            .frame(width: 18, height: 18)

            VStack(alignment: .leading, spacing: 5) {
                Text(step.title)
                    .font(.subheadline.weight(step.status == .running ? .semibold : .regular))
                Text(stepDetail(step))
                    .font(.caption)
                    .foregroundStyle(stepFailure(step) == nil ? Color.secondary : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
                if step.status == .pending, let attention = step.attention {
                    Text(Self.attentionText(attention))
                        .font(.caption)
                        .foregroundStyle({
                            if case .note = attention { return Color.secondary }
                            return Color.orange
                        }())
                        .fixedSize(horizontal: false, vertical: true)
                }
                if showsBootCommands, let command = step.command, !command.isEmpty {
                    Text("› \(command)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(command)
                }
            }
            Spacer()
        }
        .padding(.vertical, 11)
    }

    private static func attentionText(_ attention: ProjectBootStep.Attention) -> String {
        switch attention {
        case .note(let text), .warning(let text), .blocked(let text): text
        }
    }

    private func stepDetail(_ step: ProjectBootStep) -> String {
        if let failure = stepFailure(step) { return failure }
        return step.detail
    }

    private func stepFailure(_ step: ProjectBootStep) -> String? {
        guard case .failed(let message) = step.status else { return nil }
        return message
    }

    private var bootProgressSummary: String {
        let completed = bootSteps.filter { $0.status == .completed }.count
        if creationError != nil {
            return "\(completed) of \(bootSteps.count) steps complete · Check the failed step below"
        }
        return "\(completed) of \(bootSteps.count) steps complete"
    }

    private static func elapsedText(from start: Date, to end: Date) -> String {
        let seconds = max(0, Int(end.timeIntervalSince(start)))
        return "\(seconds)s"
    }

    private var stepHeader: some View {
        let flagged = CreationBlocker.flaggedSteps(creationBlockers)
        return HStack(spacing: 4) {
            ForEach(NewProjectStep.allCases) { step in
                Button {
                    currentStep = step
                } label: {
                    HStack(spacing: 6) {
                        Text("\(step.rawValue + 1)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(step.title)
                            .font(.subheadline.weight(currentStep == step ? .semibold : .regular))
                        if flagged.contains(step) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .accessibilityLabel("needs attention")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        currentStep == step ? Color.secondary.opacity(0.12) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("newProject.step.\(step.title.lowercased())")
                .accessibilityAddTraits(currentStep == step ? .isSelected : [])
            }
            Spacer()
            Text(teamSummaryTitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    /// Said where the CLI is chosen: a warning only marks the Team step, and
    /// the mark alone does not say which agent or machine.
    @ViewBuilder
    private var remoteCLINotices: some View {
        let missing = missingRemoteCLIs
        if !missing.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(missing.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.circle")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text(item.message)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityIdentifier("newProject.team.remoteCLIs")
        }
    }

    /// Everything the run will do, and everything still in its way, on one
    /// page: the last look before Create.
    private var reviewStep: some View {
        let blockers = creationBlockers.filter { $0.kind != .incomplete }
        return VStack(alignment: .leading, spacing: 16) {
            if !blockers.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(blockers.enumerated()), id: \.offset) { _, blocker in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: blocker.blocksCreate
                                  ? "exclamationmark.triangle.fill" : "exclamationmark.circle")
                                .foregroundStyle(.orange)
                                .accessibilityHidden(true)
                            Text(blocker.message)
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button("Go to \(blocker.step.title)") {
                                currentStep = blocker.step
                            }
                            .buttonStyle(.link)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityIdentifier("newProject.review.blockers")
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                reviewRow("Source", reviewSourceText, step: .project)
                reviewRow("Team", teamSummaryTitle, step: .team)
            }
            .accessibilityIdentifier("newProject.review.summary")
            reviewPlanList
            let unfilled = creationBlockers.filter { $0.kind == .incomplete }
            if !unfilled.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "circle.dashed")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(unfilled.map(\.message).joined(separator: " "))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("Go to Project") { currentStep = .project }
                        .buttonStyle(.link)
                }
                .accessibilityIdentifier("newProject.review.unfilled")
            }
            preflightSection
        }
    }

    @ViewBuilder
    private var reviewPlanList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("What will happen")
                .font(.subheadline.bold())
                .padding(.bottom, 2)
            switch reviewPlan {
            case .success(let steps):
                bootStepList(steps)
            case .failure(let error):
                Text(error.localizedDescription)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            }
        }
        .accessibilityIdentifier("newProject.review.plan")
    }

    private func reviewRow(_ title: String, _ value: String, step: NewProjectStep) -> some View {
        GridRow {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .font(.callout)
                .lineLimit(2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Edit") { currentStep = step }
                .buttonStyle(.link)
                .font(.caption)
        }
    }

    private var reviewSourceText: String {
        switch sourceKind {
        case .clone:
            let url = gitURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = url.isEmpty ? "Clone a repository (no URL yet)" : "Clone \(url)"
            return gitBranch.isEmpty ? base : "\(base) · \(gitBranch)"
        case .existingFolder: return "Use an existing folder"
        case .empty: return "Create an empty Git project"
        }
    }

    private var teamSummaryTitle: String {
        let leader = leaderCli == "repl"
            ? "Manual REPL"
            : "\(leaderCli.capitalized) \(AgentRolePreset.modelDisplayLabel(leaderModel, for: leaderCli))"
        let members = agents.count == 1
            ? "1 \(agents[0].preset.displayName)"
            : "\(agents.count) agents"
        return "\(teamPresetDisplayName) · \(leader) + \(members)"
    }

    private var teamPresetRow: some View {
        Grid(alignment: .leading, horizontalSpacing: 12) {
            GridRow {
                Text("Team preset")
                    .font(.subheadline.bold())
                HStack(spacing: 8) {
                    Menu {
                        Button("Default · 1 Executor") {
                            applyDefaultTeam()
                        }
                        if !customSmartTemplates.isEmpty {
                            Section("My Presets") {
                                ForEach(customSmartTemplates) { template in
                                    Button(template.name) { applyTemplate(template) }
                                }
                            }
                        }
                        if !builtInSmartTemplates.isEmpty {
                            Section("Built-in") {
                                ForEach(builtInSmartTemplates) { template in
                                    Button(template.name) { applyTemplate(template) }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isTeamCustomized ? "slider.horizontal.3" : "person.3")
                            Text(teamPresetDisplayName)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .frame(minWidth: 190, alignment: .leading)
                    }
                    .menuStyle(.borderlessButton)
                    .accessibilityIdentifier("newProject.teamPreset")

                    if isTeamCustomized {
                        if selectedTeamPresetId != nil {
                            Button("Save changes") {
                                saveChangesToSelectedPreset()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .help("Update \(teamPresetDisplayName) with the current team")
                            .accessibilityIdentifier("newProject.savePresetChanges")
                        } else {
                            Button("Save as new…") {
                                presentSavePresetSheet()
                            }
                            .accessibilityIdentifier("newProject.savePresetAsNew")
                        }

                        Label("Unsaved", systemImage: "circle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .labelStyle(.titleAndIcon)
                    } else if let presetSaveConfirmation {
                        Label(presetSaveConfirmation, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }

                    Menu {
                        Button("Save as new…") {
                            presentSavePresetSheet()
                        }
                        Button("Revert changes") {
                            revertCurrentTeamChanges()
                        }
                        .disabled(!isTeamCustomized)
                        Divider()
                        Button(selectedPresetIsPinned ? "Unpin preset" : "Use as default") {
                            toggleSelectedPresetPin()
                        }
                        .disabled(selectedTeamPresetId == nil)
                        Button("Manage presets…") {
                            showingManagePresets = true
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .buttonStyle(.borderless)
                    .help("More preset actions")
                }
            }
        }
    }

    private var savePresetSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Save Team Preset")
                .font(.headline)
            TextField("Preset name", text: $savePresetName)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("newProject.savePreset.name")
            Text("Saves the leader and ordered agent roles, CLIs, models, and instructions. Machine and folder choices stay project-specific.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { showingSavePreset = false }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { saveCurrentTeamPreset() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(savePresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var customSmartTemplates: [TeamTemplate] {
        teamTemplateManager.customTemplates.filter {
            if case .smart = $0.payload { return true }
            return false
        }
    }

    private var builtInSmartTemplates: [TeamTemplate] {
        teamTemplateManager.templates.filter {
            guard $0.origin == .builtIn else { return false }
            if case .smart = $0.payload { return true }
            return false
        }
    }

    private var currentTeamSignature: TeamSignature {
        TeamSignature(
            leaderCli: leaderCli,
            leaderModel: leaderCli == "repl"
                ? nil
                : AgentRolePreset.normalizeModel(leaderModel, for: leaderCli, separateEffort: true),
            leaderEffort: leaderCli == "repl"
                ? nil
                : AgentRolePreset.normalizeEffort(leaderEffort, for: leaderCli),
            agents: agents.map {
                TeamSignature.Agent(
                    role: $0.preset.name,
                    cli: $0.preset.cli,
                    model: AgentRolePreset.normalizeModel($0.preset.model, for: $0.preset.cli, separateEffort: true),
                    effort: AgentRolePreset.normalizeEffort($0.preset.effort, for: $0.preset.cli),
                    instructions: $0.customInstructions
                )
            }
        )
    }

    private var isTeamCustomized: Bool {
        guard let appliedTeamSignature else { return !agents.isEmpty }
        return appliedTeamSignature != currentTeamSignature
    }

    private var teamPresetDisplayName: String {
        if let selectedTeamPresetId,
           let name = teamTemplateManager.template(for: selectedTeamPresetId)?.name {
            return name
        }
        return isTeamCustomized ? "Customized" : "Default · 1 Executor"
    }

    private var suggestedPresetName: String {
        let roles = agents.map(\.preset.displayName)
        if let first = roles.first, roles.allSatisfy({ $0 == first }) {
            return "\(first) \(roles.count)"
        }
        return "My Team \(agents.count)"
    }

    private var selectedPresetIsPinned: Bool {
        selectedTeamPresetId != nil && selectedTeamPresetId == teamTemplateManager.pinnedId
    }

    /// Leader and member placement are one runtime decision. Keeping them in a
    /// single row makes the relationship explicit and puts placement beside
    /// the agent list it controls instead of leaving it as a detached form
    /// section.
    private var teamRuntimeRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                Text("Leader")
                    .font(.subheadline.bold())
                    .frame(width: 80, alignment: .leading)

                Picker("", selection: Binding(
                    get: { leaderCli },
                    set: { newCli in
                        let old = leaderCli
                        leaderCli = newCli
                        if AgentRolePreset.models(for: old, separateEffort: true) != AgentRolePreset.models(for: newCli, separateEffort: true) {
                            leaderModel = Self.defaultLeaderModel(for: newCli)
                        }
                        // A value valid for the old CLI (e.g. "high" on claude) may
                        // not be for the new one — collapse it to "" rather than
                        // carrying it forward unchecked. The submit path already
                        // re-normalizes, but the picker's own binding should never
                        // display a value the current CLI cannot run.
                        leaderEffort = AgentRolePreset.normalizeEffort(leaderEffort, for: newCli)
                    }
                )) {
                    ForEach(AgentRolePreset.supportedCLIs, id: \.self) { cli in
                        Text(cli.capitalized).tag(cli)
                    }
                    Text("REPL (manual)").tag("repl")
                }
                .labelsHidden()
                .frame(width: 118)

                if leaderCli != "repl" {
                    Picker("", selection: Binding(
                        get: {
                            let options = AgentRolePreset.models(for: leaderCli, separateEffort: true)
                            let normalized = AgentRolePreset.normalizeModel(leaderModel, for: leaderCli, separateEffort: true)
                            guard options.contains(normalized) else {
                                let fallback = Self.defaultLeaderModel(for: leaderCli)
                                DispatchQueue.main.async { leaderModel = fallback }
                                return fallback
                            }
                            if normalized != leaderModel {
                                DispatchQueue.main.async { leaderModel = normalized }
                            }
                            return normalized
                        },
                        set: { leaderModel = $0 }
                    )) {
                        ForEach(AgentRolePreset.models(for: leaderCli, separateEffort: true), id: \.self) { model in
                            Text(AgentRolePreset.modelDisplayLabel(model, for: leaderCli)).tag(model)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 132)

                    if AgentRolePreset.supportsEffort(cli: leaderCli) {
                        Picker("", selection: Binding(
                            get: { AgentRolePreset.normalizeEffort(leaderEffort, for: leaderCli) },
                            set: { leaderEffort = $0 }
                        )) {
                            Text("Default").tag("")
                            ForEach(AgentRolePreset.efforts(for: leaderCli), id: \.self) { e in
                                Text(e.capitalized).tag(e)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 84)
                    }
                } else {
                    Text("Manual console")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 132, alignment: .leading)
                }

                Divider()
                    .frame(height: 24)
                    .padding(.horizontal, 2)

                Text("Delegation")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)

                Picker("Delegation", selection: $delegationLevel) {
                    ForEach(ProjectDelegationLevel.allCases, id: \.self) { level in
                        Text(level.displayName).tag(level)
                    }
                }
                .labelsHidden()
                .frame(width: 106)
                .help(delegationLevel.detail)
                .accessibilityIdentifier("newProject.delegationLevel")

                Divider()
                    .frame(height: 24)
                    .padding(.horizontal, 2)

                Text("Agents run")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)

                Picker("", selection: Binding(
                    get: { agentPlacementMode },
                    set: { mode in
                        agentPlacementMode = mode
                        if mode == .allOnOneMachine {
                            allAgentsHostKey = runsOnHostKey
                        }
                        applyAgentPlacementMode()
                    }
                )) {
                    ForEach(AgentPlacementMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(width: 152)
                .accessibilityIdentifier("newProject.agentPlacementMode")

                if agentPlacementMode == .allOnOneMachine {
                    Picker("", selection: $allAgentsHostKey) {
                        Text("This Mac").tag(String?.none)
                        ForEach(placeableHosts, id: \.id) { host in
                            Text(host.isConnected ? host.versionedDisplayName : "\(host.displayName) — offline")
                                .tag(String?.some(host.id))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 132)
                    .accessibilityIdentifier("newProject.allAgentsHost")
                    .onChange(of: allAgentsHostKey) { _, hostKey in
                        connectHostIfNeeded(hostKey)
                        applyAgentPlacementMode()
                    }
                }

                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                Color.clear.frame(width: 87, height: 1)
                Text(agentPlacementDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
    }

    private var projectFields: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Project source", selection: $sourceKind) {
                Text("Clone repository").tag(ProjectSourceKind.clone)
                Text("Existing folder").tag(ProjectSourceKind.existingFolder)
                Text("Empty project").tag(ProjectSourceKind.empty)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Project source")

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                if sourceKind == .clone {
                    GridRow(alignment: .top) {
                        Text("Repository URL")
                            .padding(.top, 5)
                        VStack(alignment: .leading, spacing: 4) {
                            TextField(
                                "git@github.com:org/repo.git",
                                text: Binding(
                                    get: { gitURL },
                                    set: {
                                        gitURL = RepositoryURLAutocomplete.singleLine($0)
                                    }
                                )
                            )
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(1)
                            .focused($focusedField, equals: .repositoryURL)
                            .accessibilityLabel("Repository URL")

                            if focusedField == .repositoryURL {
                                if isLoadingRepositorySuggestions {
                                    repositoryURLSuggestionLoading
                                } else if !matchingRepositoryURLSuggestions.isEmpty {
                                    repositoryURLSuggestionList
                                } else if shouldShowNoRepositoryMatches {
                                    Text("No saved repositories match “\(gitURL)”")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                }
                            }
                        }
                    }

                    GridRow(alignment: .top) {
                        Text("Branch")
                            .padding(.top, 5)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                TextField(
                                    defaultRepositoryBranch ?? "Default branch",
                                    text: Binding(
                                        get: { gitBranch },
                                        set: {
                                            let value = RepositoryBranchLookup.singleLine($0)
                                            guard value != gitBranch else { return }
                                            gitBranch = value
                                            branchEdited = true
                                        }
                                    )
                                )
                                .textFieldStyle(.roundedBorder)
                                .lineLimit(1)
                                .focused($focusedField, equals: .repositoryBranch)
                                .accessibilityLabel("Repository branch")
                                // Only swallow Tab when it has something to
                                // complete; otherwise it stays the key that
                                // moves to the next field.
                                .backport.onKeyPress(.tab) { _ in
                                    guard let completed = RepositoryBranchLookup.completion(
                                        for: gitBranch, in: repositoryBranches
                                    ) else { return .ignored }
                                    gitBranch = completed
                                    branchEdited = true
                                    return .handled
                                }

                                Menu {
                                    ForEach(repositoryBranches, id: \.self) { branch in
                                        Button {
                                            selectRepositoryBranch(branch)
                                        } label: {
                                            if branch == gitBranch {
                                                Label(branch, systemImage: "checkmark")
                                            } else {
                                                Text(branch)
                                            }
                                        }
                                    }
                                } label: {
                                    Image(systemName: "chevron.up.chevron.down")
                                        .frame(width: 18, height: 18)
                                }
                                .menuStyle(.borderlessButton)
                                .fixedSize()
                                .disabled(repositoryBranches.isEmpty)
                                .accessibilityLabel("Choose repository branch")
                            }

                            if isLoadingRepositoryBranches {
                                HStack(spacing: 6) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("Loading branches…")
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            } else if focusedField == .repositoryBranch,
                                      !matchingRepositoryBranches.isEmpty {
                                repositoryBranchSuggestionList
                            } else if let repositoryBranchError {
                                Text(repositoryBranchError)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if !repositoryBranches.isEmpty {
                                branchPresenceCaption
                            }
                        }
                    }
                }

                GridRow(alignment: .top) {
                    Text("Project name")
                        .padding(.top, 5)
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("project-name", text: Binding(
                            get: { name },
                            // Returning to this step reinstalls the field, and SwiftUI
                            // may call the setter with the value it already has.
                            set: { if $0 != name { name = $0; nameEdited = true } }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedField, equals: .name)
                        .accessibilityIdentifier("newProject.name")
                        if sourceKind == .clone {
                            Text("Derived from the repository URL. Change it to use a different Project name.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if sourceKind == .existingFolder {
                            Text(Self.existingFolderNameHelp())
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                GridRow {
                    Text("Leader runs on")
                    HStack(spacing: 8) {
                        Picker("", selection: $runsOnHostKey) {
                            Text("This Mac").tag(String?.none)
                            ForEach(placeableHosts, id: \.id) { host in
                                Text(host.isConnected ? host.versionedDisplayName : "\(host.displayName) — offline")
                                    .tag(String?.some(host.id))
                            }
                        }
                        .labelsHidden()
                        .frame(width: 220)
                        if let runsOnHostKey,
                           let host = placeableHosts.first(where: { $0.id == runsOnHostKey }),
                           !host.isConnected {
                            Label("connecting…", systemImage: "arrow.triangle.2.circlepath")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if runsOnHostKey != nil {
                    GridRow {
                        Text("Agent environment")
                        selectedHostAgentEnvironmentSummary
                    }
                }

                if sourceKind == .existingFolder {
                    GridRow(alignment: .top) {
                        Text("Project folder")
                            .padding(.top, 5)
                        directoryFieldControl
                    }
                } else {
                    GridRow(alignment: .top) {
                        Text("Destination")
                            .padding(.top, 5)
                        directoryFieldControl
                    }
                }
            }

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    showsAdvancedOptions.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(showsAdvancedOptions ? 90 : 0))
                    Text("Advanced options")
                        .font(.caption)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showsAdvancedOptions ? "Hide advanced options" : "Show advanced options")

            if showsAdvancedOptions {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        Text("Agent checkouts")
                        if agentsMustShareFolder {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Shared folder")
                                    .foregroundStyle(.secondary)
                                if let sharedFolderReason {
                                    Text(sharedFolderReason)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        } else {
                            Picker("", selection: $isolateAgents) {
                                Text("Git worktree per agent").tag(true)
                                Text("Shared primary checkout").tag(false)
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                }
                .padding(.top, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var directoryFieldControl: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                TextField(folderPlaceholder, text: Binding(
                    get: { directory },
                    set: {
                        let value = RemoteDirectoryLookup.singleLine($0)
                        guard value != directory else { return }
                        directory = value
                        customDestinationParent = nil
                        folderEdited = true
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .lineLimit(1)
                .focused($focusedField, equals: .directory)
                .accessibilityLabel(sourceKind == .existingFolder ? "Project folder" : "Project destination")

                if runsOnHostKey == nil {
                    Button("Choose…", action: chooseFolder)
                } else {
                    Button("Browse…", action: presentRemoteDirectoryBrowser)
                        .popover(isPresented: $showsRemoteDirectoryBrowser, arrowEdge: .bottom) {
                            remoteDirectoryBrowser
                        }
                        .accessibilityIdentifier("newProject.remoteDirectoryBrowse")
                        .accessibilityLabel("Browse folders on \(machineLabel(runsOnHostKey))")
                }

                if sourceKind != .existingFolder, folderEdited {
                    Button("Use default") {
                        customDestinationParent = nil
                        folderEdited = false
                        applyDerivedDestination()
                    }
                }
            }

            if let runsOnHostKey, focusedField == .directory {
                remoteDirectoryAutocomplete(hostKey: runsOnHostKey)
            } else if sourceKind != .existingFolder, !folderEdited {
                Text(automaticDestinationDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(automaticDestinationHelp)
            }
            if sourceKind != .existingFolder {
                destinationVerdictView
            }
        }
    }

    @ViewBuilder
    private func remoteDirectoryAutocomplete(hostKey: String) -> some View {
        if isLoadingRemoteDirectorySuggestions {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(0..<2, id: \.self) { _ in
                    Label("Remote folder", systemImage: "folder")
                        .font(.caption)
                        .redacted(reason: .placeholder)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .accessibilityLabel("Loading folders on \(machineLabel(hostKey))")
        } else if !remoteDirectorySuggestions.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("Folders on \(machineLabel(hostKey))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)

                ForEach(remoteDirectorySuggestions, id: \.self) { path in
                    Button {
                        selectRemoteDirectorySuggestion(path)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "folder")
                                .foregroundStyle(.secondary)
                            Text(path)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.plain)
                    .help(path)
                }
            }
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.7), lineWidth: 1)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Folder suggestions on \(machineLabel(hostKey))")
        } else if let remoteDirectorySuggestionError {
            Text(remoteDirectorySuggestionError)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
        }
    }

    private var remoteDirectoryBrowser: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if let parent = remoteDirectoryListing?.parentPath {
                        remoteDirectoryBrowserPath = parent
                    }
                } label: {
                    Image(systemName: "arrow.up")
                }
                .buttonStyle(.borderless)
                .disabled(remoteDirectoryListing?.parentPath == nil)
                .help("Parent folder")

                Text(remoteDirectoryListing?.path ?? remoteDirectoryBrowserPath)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(remoteDirectoryListing?.path ?? remoteDirectoryBrowserPath)
                Spacer(minLength: 0)
                Button {
                    Task { await loadRemoteDirectoryBrowser() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Reload folders")
            }
            .padding(12)

            Divider()

            Group {
                if isLoadingRemoteDirectoryBrowser {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(0..<5, id: \.self) { _ in
                            Label("Remote folder name", systemImage: "folder")
                                .redacted(reason: .placeholder)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Loading remote folders")
                } else if let remoteDirectoryBrowserError {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(remoteDirectoryBrowserError)
                            .foregroundStyle(.secondary)
                        Button("Retry folder list") {
                            Task { await loadRemoteDirectoryBrowser() }
                        }
                    }
                    .font(.caption)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else if let listing = remoteDirectoryListing, listing.directories.isEmpty {
                    ContentUnavailableView(
                        "No subfolders",
                        systemImage: "folder",
                        description: Text("Use this folder or go to its parent.")
                    )
                } else if let listing = remoteDirectoryListing {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(listing.directories, id: \.self) { path in
                                Button {
                                    remoteDirectoryBrowserPath = path
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "folder")
                                            .foregroundStyle(.secondary)
                                        Text((path as NSString).lastPathComponent)
                                            .lineLimit(1)
                                        Spacer(minLength: 0)
                                        Image(systemName: "chevron.right")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                    .contentShape(Rectangle())
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                }
                                .buttonStyle(.plain)
                                .help(path)
                            }
                        }
                    }
                }
            }
            .frame(height: 230)

            Divider()

            HStack {
                Text(sourceKind == .existingFolder
                    ? "Select the folder that already contains the project."
                    : "The project folder will be created inside this folder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 12)
                Button("Cancel") {
                    showsRemoteDirectoryBrowser = false
                }
                Button(sourceKind == .existingFolder ? "Use folder" : "Create project here") {
                    guard let path = remoteDirectoryListing?.path else { return }
                    useRemoteBrowserPath(path)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(remoteDirectoryListing == nil || isLoadingRemoteDirectoryBrowser)
                .accessibilityIdentifier("newProject.remoteDirectoryUse")
            }
            .padding(12)
        }
        .frame(width: 440)
        .task(id: remoteDirectoryBrowserLookupID) {
            await loadRemoteDirectoryBrowser()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Folders on \(machineLabel(runsOnHostKey))")
    }

    private var matchingRepositoryURLSuggestions: [String] {
        RepositoryURLAutocomplete.matches(
            repositoryURLSuggestions,
            query: gitURL,
            limit: 6
        )
    }

    private var repositoryDiscoveryID: String {
        (repositoryDirectories + ["|"] + repositorySearchRoots).joined(separator: "\n")
    }

    private var branchLookupID: String {
        sourceKind == .clone
            ? gitURL.trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
    }

    private var remoteDirectoryAutocompleteID: String {
        guard let hostKey = runsOnHostKey,
              focusedField == .directory,
              !showsRemoteDirectoryBrowser else { return "" }
        return "\(hostKey)\u{0}\(directory)"
    }

    private var folderInspectionID: String {
        guard sourceKind != .existingFolder, !trimmedDirectory.isEmpty else { return "" }
        return "\(runsOnHostKey ?? "")\u{0}\(trimmedDirectory)\u{0}\(folderInspectionRound)"
    }

    private var folderVerdict: ProjectFolderInspection.Verdict? {
        folderInspection?.verdict(sourceKind: sourceKind, gitURL: gitURL, gitBranch: gitBranch)
    }

    private var folderBlockerMessage: String? {
        guard case let .blocked(reason, _, _)? = folderVerdict else { return nil }
        return reason
    }

    private func inspectDestinationFolder() async {
        let requestID = folderInspectionID
        folderInspection = nil
        isInspectingFolder = false
        guard !requestID.isEmpty else { return }
        let path = trimmedDirectory
        let host = runsOnHostKey.flatMap { hostKey in
            placeableHosts.first(where: { $0.id == hostKey })
        }
        if runsOnHostKey != nil, host == nil { return }
        do {
            try await Task.sleep(for: .milliseconds(300))
        } catch {
            return
        }
        guard folderInspectionID == requestID else { return }
        isInspectingFolder = true
        let result = await ProjectFolderInspection.load(path: path, host: host)
        guard !Task.isCancelled, folderInspectionID == requestID else { return }
        isInspectingFolder = false
        folderInspection = result
        if result == nil {
            RemoteWorkLog.error("Could not read \(path) before setup; setup checks it when it runs.")
        }
    }

    private func useFreeSiblingFolder(_ path: String) {
        directory = path
        customDestinationParent = nil
        folderEdited = true
    }

    private func openDestinationAsExistingFolder() {
        pendingExistingFolderPath = trimmedDirectory
        sourceKind = .existingFolder
    }

    @ViewBuilder
    private var destinationVerdictView: some View {
        if isInspectingFolder {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking folder…")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else if let verdict = folderVerdict {
            switch verdict {
            case .willCreate:
                EmptyView()
            case let .reuse(branch, hasChanges, requestedBranch):
                Label(
                    Self.reuseDescription(
                        sourceKind: sourceKind,
                        branch: branch,
                        hasChanges: hasChanges,
                        requestedBranch: requestedBranch,
                        use: folderUse
                    ),
                    systemImage: reuseNeedsAttention(hasChanges: hasChanges)
                        ? "exclamationmark.circle" : "checkmark.circle"
                )
                .font(.caption)
                .foregroundStyle(reuseNeedsAttention(hasChanges: hasChanges) ? Color.orange : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("newProject.folderVerdict.reuse")
            case let .blocked(reason, freeSibling, canOpenAsExisting):
                VStack(alignment: .leading, spacing: 6) {
                    Label(reason, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Setup does not change this folder.")
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        if let freeSibling {
                            Button("Use \((freeSibling as NSString).lastPathComponent)") {
                                useFreeSiblingFolder(freeSibling)
                            }
                            .help(freeSibling)
                            .accessibilityIdentifier("newProject.folderVerdict.useFree")
                        }
                        if canOpenAsExisting {
                            Button("Open as Existing folder") {
                                openDestinationAsExistingFolder()
                            }
                            .accessibilityIdentifier("newProject.folderVerdict.openExisting")
                        }
                        Button("Check again") {
                            folderInspectionRound += 1
                        }
                        .accessibilityIdentifier("newProject.folderVerdict.recheck")
                    }
                    .controlSize(.small)
                }
                .font(.caption)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.orange.opacity(0.35)))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("newProject.folderVerdict.blocked")
            }
        }
    }

    /// What setup does with a clone that is already in the source folder.
    enum FolderUse {
        /// The leader works in it: moved to origin.
        case leader
        /// The leader is on another machine, and agents here get worktrees.
        case worktreeSource
        /// The leader is on another machine, and agents here work in it.
        case sharedByAgents
    }

    private var folderUse: FolderUse {
        if currentSource.hostKey == currentLeader.endpoint.hostKey { return .leader }
        return effectiveIsolation ? .worktreeSource : .sharedByAgents
    }

    /// Setup may stop on this folder, or ask about it.
    private func reuseNeedsAttention(hasChanges: Bool) -> Bool {
        guard sourceKind == .clone else { return false }
        switch folderUse {
        case .leader: return hasChanges
        case .worktreeSource: return false
        case .sharedByAgents: return true
        }
    }

    static func reuseDescription(
        sourceKind: ProjectSourceKind,
        branch: String?,
        hasChanges: Bool,
        requestedBranch: String? = nil,
        use: FolderUse
    ) -> String {
        var text = sourceKind == .clone
            ? "Already a clone of this repository"
            : "Already a Git repository"
        if let branch { text += " on \(branch)" }
        guard sourceKind == .clone else {
            return text + ". It is used as it is." + (hasChanges ? " It has uncommitted changes." : "")
        }
        switch use {
        case .leader: break
        case .worktreeSource:
            return text + ". The leader is on another machine, so this folder is fetched but not moved. "
                + "Agents here get their own worktrees at the leader's commit."
                + (hasChanges ? " Its uncommitted changes stay here and are not in those worktrees." : "")
        case .sharedByAgents:
            return text + ". The leader is on another machine, so this folder is fetched but not moved. "
                + "Agents here work directly in it, so setup stops unless it is already on the leader's commit."
                + (hasChanges ? " Its uncommitted changes stay here." : "")
        }
        text += requestedBranch.map {
            ". It is switched to \($0) and moved to the latest commit of \($0) on origin."
        } ?? ". It is moved to the latest commit of its branch on origin."
        if hasChanges { text += " It has uncommitted changes; you are asked before anything is reset." }
        return text
    }

    static func leaderWorkMessage(
        _ work: ProjectCreationFlow.LeaderWorkAtRisk,
        isolatesAgents: Bool
    ) -> String {
        "\(work.path) on \(work.host) has \(work.reason). "
            + "Moving that folder to the latest commit on origin would lose this work.\n\n"
            + "Back Up and Reset saves it in that repository first, and the backup is kept there. "
            + "Its names are listed in Diagnostics › Live › Remote-work log.\n\n"
            + "Start As Is changes nothing in the folder. Agents start from the leader's current commit, "
            + (isolatesAgents
                ? "and uncommitted changes are not in their copies."
                : "and only agents that work in this folder see its uncommitted changes.")
    }

    private var existingFolderGitLookupID: String {
        guard sourceKind == .existingFolder, !trimmedDirectory.isEmpty else { return "" }
        return "\(runsOnHostKey ?? "")\u{0}\(trimmedDirectory)"
    }

    private var remoteCLIHosts: [HostEntry] {
        RemoteCLICheck.hostsToAsk(leaderHostKey: runsOnHostKey, rows: agents, hosts: placeableHosts)
    }

    private var remoteCLILookupID: String {
        remoteCLIHosts.map(RemoteCLICheck.cacheKey).sorted().joined(separator: "\u{1}")
    }

    private func loadRemoteCLIAvailability() async {
        for host in remoteCLIHosts {
            let key = RemoteCLICheck.cacheKey(host)
            guard remoteCLIAvailability[key] == nil,
                  let answer = await TeamOrchestrator.remoteCLIAvailability(host: host)
            else { continue }
            // Kept even if the lookup moved on: it is this host's answer.
            remoteCLIAvailability[key] = answer
        }
    }

    private var missingRemoteCLIs: [RemoteCLICheck.Missing] {
        var byHost: [String: TeamOrchestrator.RemoteCLIAvailability] = [:]
        for host in remoteCLIHosts {
            byHost[host.id] = remoteCLIAvailability[RemoteCLICheck.cacheKey(host)]
        }
        return RemoteCLICheck.missing(
            leaderCLI: leaderCli,
            leaderHostKey: runsOnHostKey,
            rows: agents,
            availability: byHost,
            hostName: { machineLabel($0) }
        )
    }

    private var selectedHostAgentEnvironmentID: String {
        guard let hostKey = runsOnHostKey,
              let host = placeableHosts.first(where: { $0.id == hostKey }),
              let sshTarget = host.sshTarget,
              !sshTarget.isEmpty else { return "" }
        return [hostKey, sshTarget, host.sshPort.map(String.init) ?? "",
                host.identityFile ?? ""].joined(separator: "\u{0}")
    }

    @ViewBuilder
    private var selectedHostAgentEnvironmentSummary: some View {
        if isLoadingAgentEnvironment {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking shell and agent-env…")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else if let inventory = agentEnvironmentInventory {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: "terminal")
                    Text(inventory.agentShell.map { "Agent shell: \($0)" }
                         ?? "Agent shell: account login shell")
                    Text("·")
                        .foregroundStyle(.tertiary)
                    if inventory.agentEnvironmentFileExists == true {
                        Label("agent-env ready", systemImage: "checkmark.circle")
                            .foregroundStyle(.green)
                    } else {
                        Label("agent-env missing", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }
                .font(.caption)
                let path = inventory.agentEnvironmentPath
                    ?? "~/.config/term-mesh/agent-env"
                Text("Put API keys in \(path). Change the shell with chsh; new Claude, Codex, Kiro, Cursor, and Agy agents use it.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        } else {
            VStack(alignment: .leading, spacing: 3) {
                Text(agentEnvironmentProbeFailed
                     ? "Couldn’t inspect this host’s agent environment."
                     : "Remote agents use the account login shell.")
                    .font(.caption)
                    .foregroundStyle(agentEnvironmentProbeFailed ? Color.orange : Color.secondary)
                Text("Put API keys in ~/.config/term-mesh/agent-env. Change the shell with chsh; restart existing agents after changes.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private func loadSelectedHostAgentEnvironment() async {
        agentEnvironmentInventory = nil
        agentEnvironmentProbeFailed = false
        isLoadingAgentEnvironment = false
        let requestID = selectedHostAgentEnvironmentID
        guard !requestID.isEmpty,
              let hostKey = runsOnHostKey,
              let host = placeableHosts.first(where: { $0.id == hostKey }),
              let sshTarget = host.sshTarget else { return }
        isLoadingAgentEnvironment = true
        let inventory = await PeerHostDoctor.binaryInventory(
            sshTarget: sshTarget,
            port: host.sshPort,
            identityFile: host.identityFile
        )
        guard !Task.isCancelled, selectedHostAgentEnvironmentID == requestID else { return }
        agentEnvironmentInventory = inventory
        agentEnvironmentProbeFailed = inventory == nil
        isLoadingAgentEnvironment = false
    }

    private var remoteDirectoryBrowserLookupID: String {
        guard showsRemoteDirectoryBrowser, let hostKey = runsOnHostKey else { return "" }
        return "\(hostKey)\u{0}\(remoteDirectoryBrowserPath)"
    }

    private var matchingRepositoryBranches: [String] {
        RepositoryBranchLookup.matches(
            repositoryBranches,
            query: gitBranch,
            limit: 8
        )
    }

    private var repositoryBranchSuggestionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(matchingRepositoryBranches, id: \.self) { branch in
                Button {
                    selectRepositoryBranch(branch)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: branch.caseInsensitiveCompare(gitBranch) == .orderedSame
                            ? "checkmark" : "arrow.triangle.branch")
                            .foregroundStyle(.secondary)
                        Text(branch)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                }
                .buttonStyle(.plain)
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(nsColor: .separatorColor).opacity(0.7), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Repository branch suggestions")
    }

    private func selectRepositoryBranch(_ branch: String) {
        gitBranch = branch
        branchEdited = true
        focusedField = nil
    }

    private func loadRepositoryBranches() async {
        let repositoryURL = branchLookupID
        repositoryBranches = []
        defaultRepositoryBranch = nil
        repositoryBranchError = nil
        isLoadingRepositoryBranches = false

        guard sourceKind == .clone,
              PeerProjectBootstrap.repositoryURLProblem(repositoryURL) == nil else {
            return
        }

        do {
            try await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            isLoadingRepositoryBranches = true
            let result = try await RepositoryBranchLookup.load(from: repositoryURL)
            guard !Task.isCancelled, branchLookupID == repositoryURL else { return }
            repositoryBranches = result.branches
            defaultRepositoryBranch = result.defaultBranch
            if !branchEdited {
                gitBranch = result.defaultBranch ?? result.branches.first ?? ""
            }
        } catch is CancellationError {
            return
        } catch {
            guard branchLookupID == repositoryURL else { return }
            repositoryBranchError = "Couldn’t load branches. You can enter one manually."
        }
        isLoadingRepositoryBranches = false
    }

    private func loadRemoteDirectorySuggestions() async {
        remoteDirectorySuggestions = []
        remoteDirectorySuggestionError = nil
        isLoadingRemoteDirectorySuggestions = false

        let requestID = remoteDirectoryAutocompleteID
        guard !requestID.isEmpty,
              let hostKey = runsOnHostKey,
              let host = placeableHosts.first(where: { $0.id == hostKey }) else { return }

        do {
            try await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, remoteDirectoryAutocompleteID == requestID else { return }
            isLoadingRemoteDirectorySuggestions = true
            let query = RemoteDirectoryLookup.completionQuery(for: directory)
            let listing = try await RemoteDirectoryLookup.load(host: host, path: query.parentPath)
            guard !Task.isCancelled, remoteDirectoryAutocompleteID == requestID else { return }
            remoteDirectorySuggestions = RemoteDirectoryLookup.matches(
                listing.directories,
                prefix: query.prefix,
                limit: 7
            )
        } catch is CancellationError {
            return
        } catch {
            guard remoteDirectoryAutocompleteID == requestID else { return }
            remoteDirectorySuggestionError = "Couldn’t load folders from \(host.displayName)."
        }
        isLoadingRemoteDirectorySuggestions = false
    }

    private func detectExistingFolderGitWorkTree() async {
        let requestID = existingFolderGitLookupID
        guard !requestID.isEmpty else { return }
        let path = trimmedDirectory
        let host = runsOnHostKey.flatMap { hostKey in
            placeableHosts.first(where: { $0.id == hostKey })
        }
        if runsOnHostKey != nil, host == nil {
            existingFolderGit = nil
            return
        }

        do {
            try await Task.sleep(for: .milliseconds(300))
        } catch {
            return
        }
        guard existingFolderGitLookupID == requestID else { return }
        // nil when the folder could not be read; agents then share it, with
        // no reason shown rather than a wrong one.
        let state: RemoteDirectoryLookup.GitFolderState?
        if let host {
            state = await RemoteDirectoryLookup.gitFolderState(host: host, path: path)
        } else {
            state = await RemoteDirectoryLookup.localGitFolderState(at: path)
        }
        guard !Task.isCancelled, existingFolderGitLookupID == requestID else { return }
        existingFolderGit = state.map { (requestID, $0) }
    }

    private func presentRemoteDirectoryBrowser() {
        guard runsOnHostKey != nil else { return }
        let query = RemoteDirectoryLookup.completionQuery(for: directory)
        let configuredRoot = runsOnHostKey.flatMap { hostKey in
            PeerHostProfileStore.shared.profiles
                .first(where: { $0.stableKey == hostKey })?
                .projectRootPath?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        remoteDirectoryBrowserPath = customDestinationParent
            ?? (query.parentPath.isEmpty ? nil : query.parentPath)
            ?? configuredRoot
            ?? "~"
        remoteDirectoryListing = nil
        remoteDirectoryBrowserError = nil
        showsRemoteDirectoryBrowser = true
    }

    private func loadRemoteDirectoryBrowser() async {
        let requestID = remoteDirectoryBrowserLookupID
        guard !requestID.isEmpty,
              let hostKey = runsOnHostKey,
              let host = placeableHosts.first(where: { $0.id == hostKey }) else { return }
        isLoadingRemoteDirectoryBrowser = true
        remoteDirectoryBrowserError = nil
        do {
            let listing = try await RemoteDirectoryLookup.load(
                host: host,
                path: remoteDirectoryBrowserPath
            )
            guard !Task.isCancelled, remoteDirectoryBrowserLookupID == requestID else { return }
            remoteDirectoryListing = listing
            remoteDirectoryBrowserPath = listing.path
        } catch is CancellationError {
            return
        } catch {
            guard remoteDirectoryBrowserLookupID == requestID else { return }
            remoteDirectoryListing = nil
            remoteDirectoryBrowserError = "Couldn’t read this folder. Check the host connection and permissions."
        }
        isLoadingRemoteDirectoryBrowser = false
    }

    private func selectRemoteDirectorySuggestion(_ path: String) {
        if sourceKind == .existingFolder {
            useRemoteFolder(path)
        } else {
            useRemoteDestinationParent(path)
        }
        focusedField = nil
    }

    private func useRemoteBrowserPath(_ path: String) {
        if sourceKind == .existingFolder {
            useRemoteFolder(path)
        } else {
            useRemoteDestinationParent(path)
        }
        showsRemoteDirectoryBrowser = false
        focusedField = nil
    }

    private func useRemoteFolder(_ path: String) {
        customDestinationParent = nil
        directory = RemoteDirectoryLookup.selectedPath(
            sourceKind: .existingFolder,
            folder: path,
            projectName: effectiveName
        )
        folderEdited = true
        if !nameEdited {
            name = (path as NSString).lastPathComponent
        }
    }

    private func useRemoteDestinationParent(_ path: String) {
        customDestinationParent = path
        folderEdited = true
        applyDerivedDestination()
    }

    private var repositoryURLMatchCount: Int {
        RepositoryURLAutocomplete.matchingCount(
            repositoryURLSuggestions,
            query: gitURL
        )
    }

    private var shouldShowNoRepositoryMatches: Bool {
        !gitURL.isEmpty
            && repositoryURLSuggestions.count > 0
            && repositoryURLMatchCount == 0
            && PeerProjectBootstrap.repositoryURLProblem(gitURL) != nil
    }

    private var repositoryURLSuggestionLoading: some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.small)
            Text("Finding repositories…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    private var repositoryURLSuggestionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(repositoryURLSuggestionHeader)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)

            ForEach(matchingRepositoryURLSuggestions, id: \.self) { suggestion in
                Button {
                    gitURL = suggestion
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.triangle.branch")
                            .foregroundStyle(.secondary)
                        Text(suggestion)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                }
                .buttonStyle(.plain)
                .help(suggestion)
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(nsColor: .separatorColor).opacity(0.7), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Repository URL suggestions")
    }

    private var repositoryURLSuggestionHeader: String {
        if gitURL.isEmpty {
            // Say where the entries came from. Calling them "repositories"
            // read as the account's whole list, when what was on offer was
            // whatever this machine had already cloned.
            var parts = ["\(localRepositoryCount) found locally"]
            if repositoryScanTruncated { parts[0] += " (scan limit reached)" }
            if remoteRepositoryCount > 0 {
                parts.append("\(remoteRepositoryCount) remote")
            }
            return "Recent · " + parts.joined(separator: ", ") + " · Type to search"
        }
        return "\(repositoryURLMatchCount) matching repositories"
    }

    static func projectName(fromRepositoryURL raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return nil }
        let tail: String
        if let url = URL(string: trimmed), url.scheme != nil {
            guard let component = url.pathComponents.last,
                  component != "/" else { return nil }
            tail = component
        } else if let slash = trimmed.lastIndex(of: "/") {
            tail = String(trimmed[trimmed.index(after: slash)...])
        } else if let colon = trimmed.lastIndex(of: ":") {
            tail = String(trimmed[trimmed.index(after: colon)...])
        } else {
            return nil
        }
        let decoded = tail.removingPercentEncoding ?? tail
        let name = decoded.hasSuffix(".git") ? String(decoded.dropLast(4)) : decoded
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : clean
    }

    static func shouldInferProjectName(
        currentName: String,
        nameWasEdited: Bool
    ) -> Bool {
        !nameWasEdited
            || currentName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func separateProjectButtonTitle() -> String {
        "Choose Another Project Name…"
    }

    static func existingFolderNameHelp() -> String {
        "This is the name shown in term-mesh. The selected folder is used as-is and is not created or renamed."
    }

    private func applyDerivedDestination() {
        guard sourceKind != .existingFolder else { return }
        let projectName = effectiveName.isEmpty ? Self.placeholderProjectName : effectiveName
        if let customDestinationParent {
            directory = RemoteDirectoryLookup.selectedPath(
                sourceKind: sourceKind,
                folder: customDestinationParent,
                projectName: projectName
            )
            syncInheritedAgentPlacements()
            return
        }
        guard !folderEdited else { return }
        let root: String
        if let hostKey = runsOnHostKey,
           let configured = PeerHostProfileStore.shared.profiles
            .first(where: { $0.stableKey == hostKey })?
            .projectRootPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty {
            root = configured
        } else if runsOnHostKey == nil {
            root = ProjectLocationSettings.expandedLocalProjectsRoot()
        } else {
            root = ""
        }
        directory = root.isEmpty
            ? ""
            : (root as NSString).appendingPathComponent(projectName)
        syncInheritedAgentPlacements()
    }

    private var automaticDestinationDescription: String {
        if runsOnHostKey == nil {
            return "Automatic · \(ProjectLocationSettings.localProjectsRoot)"
        }
        if let hostKey = runsOnHostKey,
           let configured = PeerHostProfileStore.shared.profiles
            .first(where: { $0.stableKey == hostKey })?
            .projectRootPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty {
            return "Automatic · \(configured)"
        }
        return "Automatic · Set a project root for this host"
    }

    private var automaticDestinationHelp: String {
        runsOnHostKey == nil
            ? "Change the default in Settings → Agent Teams → Projects Under."
            : "Change the default in this host's Projects Under setting."
    }

    /// Stands in for a project name that has not been given yet, so the
    /// predicted folder is a real path rather than the bare root.
    static let placeholderProjectName = "new-project"

    /// Peers whose current connection has finished authenticating the CLI
    /// metadata used by project and agent launch. Connected-but-pending rows
    /// stay out of the picker instead of exposing a choice creation rejects.
    private var selectablePeers: [HostEntry] {
        RemoteHostStore.selectableLaunchHosts(in: hostStore.sortedHosts)
    }

    /// Every saved machine the pickers offer — connected or not.
    ///
    /// Picking one starts its connection (`applyRunsOn`,
    /// `connectHostIfNeeded`), which is what the "— offline" row labels and
    /// the "connecting…" badge beside the leader picker are for. Feeding the
    /// pickers `selectablePeers` instead made all of that unreachable: a host
    /// had to be connected *already* to even appear, so placing work on an
    /// idle machine meant leaving the sheet, connecting it in the sidebar,
    /// and starting over. Readiness is still judged by `selectablePeers` —
    /// this widens what you may ask for, not what may launch.
    private var placeableHosts: [HostEntry] {
        hostStore.sortedHosts.filter { !($0.sshTarget ?? "").isEmpty }
    }

    private var defaultAgentHostKey: String? {
        switch agentPlacementMode {
        case .sameAsLeader, .perAgent:
            runsOnHostKey
        case .allOnOneMachine:
            allAgentsHostKey
        }
    }

    private var defaultAgentHostDirectory: String {
        projectDirectory(for: defaultAgentHostKey)
    }

    private func machineLabel(_ hostKey: String?) -> String {
        guard let hostKey else { return "This Mac" }
        return placeableHosts.first(where: { $0.id == hostKey })?.displayName ?? hostKey
    }

    private var agentPlacementCompactSummary: String {
        switch agentPlacementMode {
        case .sameAsLeader:
            return "agents follow leader"
        case .allOnOneMachine:
            return "all agents on \(machineLabel(allAgentsHostKey))"
        case .perAgent:
            let hosts = Set(agents.map(\.hostKey))
            if hosts.count == 1, let only = hosts.first {
                return "all agents on \(machineLabel(only))"
            }
            return "agents across \(hosts.count) machines"
        }
    }

    private var agentPlacementDetail: String {
        switch agentPlacementMode {
        case .sameAsLeader:
            return "Every agent follows the leader to \(machineLabel(runsOnHostKey))."
        case .allOnOneMachine:
            return "Every agent runs on \(machineLabel(allAgentsHostKey)); the leader stays on \(machineLabel(runsOnHostKey))."
        case .perAgent:
            return "Choose a machine in each agent row. Default follows the leader."
        }
    }

    static func resolvedAgentHostKey(
        mode: AgentPlacementMode,
        leaderHostKey: String?,
        allAgentsHostKey: String?,
        explicitHostKey: String?,
        inheritsDefault: Bool
    ) -> String? {
        switch mode {
        case .sameAsLeader:
            return leaderHostKey
        case .allOnOneMachine:
            return allAgentsHostKey
        case .perAgent:
            return inheritsDefault ? leaderHostKey : explicitHostKey
        }
    }

    private func projectDirectory(for hostKey: String?) -> String {
        guard let hostKey else { return "" }
        if hostKey == runsOnHostKey { return trimmedDirectory }
        let projectName = effectiveName.isEmpty ? Self.placeholderProjectName : effectiveName
        if let predicted = PeerHostProfileStore.shared.profiles
            .first(where: { $0.stableKey == hostKey })?
            .predictedProjectPath(forProjectNamed: projectName) {
            return predicted
        }
        if let remembered = RemoteProjectPaths.shared.path(
            host: hostKey,
            localRoot: trimmedDirectory
        ) {
            return remembered
        }
        return RemoteProjectPaths.shared.anyPath(host: hostKey) ?? ""
    }

    private func connectHostIfNeeded(_ hostKey: String?) {
        guard let hostKey,
              let host = placeableHosts.first(where: { $0.id == hostKey }),
              !host.isConnected else { return }
        hostStore.connectSavedHost(host)
    }

    private func applyAgentPlacementMode() {
        if agentPlacementMode != .perAgent {
            inheritedAgentIDs = Set(agents.map(\.id))
        }
        syncInheritedAgentPlacements()
    }

    private func syncInheritedAgentPlacements() {
        for index in agents.indices {
            let inheritsDefault = inheritedAgentIDs.contains(agents[index].id)
            if agentPlacementMode == .perAgent && !inheritsDefault { continue }
            let hostKey = Self.resolvedAgentHostKey(
                mode: agentPlacementMode,
                leaderHostKey: runsOnHostKey,
                allAgentsHostKey: allAgentsHostKey,
                explicitHostKey: agents[index].hostKey,
                inheritsDefault: inheritsDefault
            )
            agents[index].hostKey = hostKey
            agents[index].hostDirectory = projectDirectory(for: hostKey)
        }
    }

    private func parentOf(_ path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    private var folderPlaceholder: String {
        guard let runsOnHostKey,
              let profile = PeerHostProfileStore.shared.profiles
                .first(where: { $0.stableKey == runsOnHostKey }),
              let root = profile.projectRootPath, !root.isEmpty
        else { return runsOnHostKey == nil ? "~/work/project" : "/path/on/that/machine" }
        return (root as NSString).appendingPathComponent("project")
    }

    /// A member added after the machine was chosen belongs to the same
    /// machine.
    ///
    /// Adding one produced a row set to "Here" with no folder field at all —
    /// on a form whose every other answer said the project lives on a peer.
    /// The member was then created locally while its teammates worked on the
    /// far machine, which is a team that cannot see each other's files.
    ///
    /// Only rows that have just appeared, so someone who deliberately moves a
    /// member back to this Mac is not overruled on the next redraw. Nothing is
    /// counted as new when the list shrinks.
    private func adoptProjectMachineForNewRows() {
        let currentIDs = Set(agents.map(\.id))
        let newIDs = currentIDs.subtracting(knownAgentIDs)
        inheritedAgentIDs.formIntersection(currentIDs)
        for i in agents.indices where newIDs.contains(agents[i].id) {
            inheritedAgentIDs.insert(agents[i].id)
            let hostKey = defaultAgentHostKey
            agents[i].hostKey = hostKey
            agents[i].hostDirectory = projectDirectory(for: hostKey)
        }
        knownAgentIDs = currentIDs
    }

    /// Move the whole form to the chosen machine.
    ///
    /// The folder starts from that machine's own convention rather than being
    /// cleared: a path someone can correct beats an empty field they have to
    /// go and look up. The agents follow, because a project running over there
    /// with its members here is not what anyone picked this for — and each row
    /// can still be moved back individually.
    private func applyRunsOn(_ hostKey: String?) {
        folderEdited = false
        customDestinationParent = nil
        guard let hostKey else {
            directory = ""
            syncInheritedAgentPlacements()
            return
        }
        // Picking a machine is as good as saying "use that one", so the
        // connection is started here rather than left as a step to discover
        // at Create time when the agents fail to attach.
        if let host = placeableHosts.first(where: { $0.id == hostKey }), !host.isConnected {
            hostStore.connectSavedHost(host)
        }
        // The folder is a machine's project root plus this project's name, and
        // at this moment there is no name yet — nobody types one before saying
        // where the project goes. So a placeholder stands in and the folder
        // follows the name as it is typed, below.
        let leaf = effectiveName.isEmpty ? Self.placeholderProjectName : effectiveName
        let predicted = PeerHostProfileStore.shared.profiles
            .first { $0.stableKey == hostKey }?
            .predictedProjectPath(forProjectNamed: leaf)
        directory = predicted ?? RemoteProjectPaths.shared.anyPath(host: hostKey) ?? ""
        syncInheritedAgentPlacements()
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if showsCreationProgress {
                Text(creationError == nil
                    ? "Keep this window open while the project starts."
                    : "Review the failed step, then retry or change the settings.")
                    .font(.caption)
                    .foregroundStyle(creationError == nil ? Color.secondary : Color.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(0)
            } else {
                // A disabled button with no stated reason reads as a bug. When
                // placement is what blocks it, say so here rather than leaving
                // the summary to describe a run that cannot start.
                let blocker = CreationBlocker.footerMessage(
                    error: creationError, blockers: creationBlockers
                )
                HStack(spacing: 6) {
                    if projectNameConflict.blocksCreate {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    }
                    Text(blocker ?? creationSummary)
                        .font(.caption)
                        .foregroundStyle(
                            creationError != nil
                                ? Color.red
                                : (blocker != nil ? Color.orange : Color.secondary)
                        )
                        .lineLimit(blocker == nil ? 1 : 2)
                        .fixedSize(horizontal: false, vertical: blocker != nil)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(0)
                .help(blocker ?? creationSummary)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(blocker ?? creationSummary)
                .accessibilityIdentifier("newProject.conflict.summary")
            }
            HStack(spacing: 10) {
                if showsCreationProgress {
                    if creationError != nil {
                        Button(showsFailureDetail ? "Hide details" : "Troubleshoot") {
                            showsFailureDetail.toggle()
                        }
                        .accessibilityIdentifier("newProject.failure.troubleshoot")
                        Button("Back to settings") {
                            showsCreationProgress = false
                            creationError = nil
                            showsFailureDetail = false
                        }
                        .keyboardShortcut(.cancelAction)
                        if peerHostRecoveryContext != nil {
                            Button("Check Host…") { openPeerHostRecovery() }
                                .accessibilityIdentifier("newProject.failure.checkHost")
                        }
                        // Closing onto a project whose leader never arrived is
                        // what left checkouts on peers that nothing would use,
                        // so it is a deliberate choice rather than the way out.
                        Button("Keep as is", action: onClose)
                            .accessibilityIdentifier("newProject.failure.keep")
                        Button("Retry project") {
                            startCreation()
                        }
                        .accessibilityIdentifier("newProject.failure.retry")
                        Button("Discard and close") {
                            Task { @MainActor in
                                isDiscarding = true
                                await onDiscard(effectiveName)
                                isDiscarding = false
                                onClose()
                            }
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(isDiscarding)
                        .accessibilityIdentifier("newProject.failure.discard")
                    } else {
                        Button("Starting…") {}
                            .disabled(true)
                    }
                } else {
                    // Offered only while the machine is what blocks the run,
                    // and next to the sentence that says so.
                    if let retryTitle = placementRetryTitle {
                        Button(retryTitle) { runPlacementRetry() }
                            .accessibilityIdentifier("newProject.placementRetry")
                    }
                    if placementBlockerMessage != nil,
                       peerHostRecoveryContext != nil {
                        Button("Check Host…") { openPeerHostRecovery() }
                            .accessibilityIdentifier("newProject.placementCheckHost")
                    }
                    Button("Cancel", action: onClose)
                        .keyboardShortcut(.cancelAction)
                    if let next = NewProjectStep(rawValue: currentStep.rawValue + 1) {
                        Button("Next: \(next.title)") { currentStep = next }
                            .accessibilityIdentifier("newProject.step.next")
                    }
                    projectConflictAction
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(2)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private var projectConflictAction: some View {
        switch projectNameConflict {
        case .none:
            createButton
                .keyboardShortcut(.defaultAction)
        case .exactLive(let record), .exactDetached(let record):
            // A conflict the host never confirmed must not be the thing that
            // decides. Offer the existing Project first, but leave a way past
            // a record that may describe a machine as it no longer is.
            if !projectNameConflict.blocksCreate {
                createButton
            }
            // A remote Project whose leader has exited cannot be adopted, so
            // offering Open Existing here would be a button guaranteed to
            // fail. Repair is the move that actually reaches the Project.
            if record.canRepairRemoteLeaderProcess {
                Button("Repair collaboration") { repairRemoteLeaderProcess(record) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isResolvingConflict)
                    .accessibilityIdentifier("newProject.conflict.repairLeader")
            } else {
                Button("Open Existing") { openExistingProject(record) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isResolvingConflict)
                    .accessibilityIdentifier("newProject.conflict.openExisting")
            }
        case .incomplete(let record):
            Button("Resume Setup") { resumeExistingProject(record) }
                .keyboardShortcut(.defaultAction)
                .disabled(isResolvingConflict)
                .accessibilityIdentifier("newProject.conflict.resume")
            Button("Discard Existing", role: .destructive) {
                discardExistingProject(record)
            }
                .disabled(isResolvingConflict)
                .accessibilityIdentifier("newProject.conflict.discard")
        case .remoteNameCollision(let record):
            // Same shape as `.exactLive` above: the existing Project keeps the
            // default action, because two buttons carrying it leave Return
            // undefined between them.
            if !projectNameConflict.blocksCreate {
                createButton
            }
            if record.canOpenRemoteProject {
                Button("Open Existing") { openExistingProject(record) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isResolvingConflict)
                    .accessibilityIdentifier("newProject.conflict.openExisting")
            }
            if record.canRepairRemoteLeaderProcess {
                Button("Repair collaboration") { repairRemoteLeaderProcess(record) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isResolvingConflict)
                    .accessibilityIdentifier("newProject.conflict.repairLeader")
            }
            if record.canDeleteOwnedRemoteRecord {
                Button("Delete Project record…", role: .destructive) {
                    pendingOwnedRecordRemoval = record
                }
                .disabled(isResolvingConflict)
                .accessibilityIdentifier("newProject.conflict.deleteOwnedRecord")
            }
            if record.canRepairStaleRemoteRecord {
                Button("Reclaim Name…", role: .destructive) {
                    pendingStaleRecordRepair = record
                }
                .disabled(isResolvingConflict)
                .accessibilityIdentifier("newProject.conflict.repairStaleRecord")
            }
            Button(Self.separateProjectButtonTitle()) {
                chooseSeparateProjectName()
            }
                .keyboardShortcut(
                    remoteConflictHasDefaultAction(record) ? nil : .defaultAction
                )
                .disabled(isResolvingConflict)
                .accessibilityIdentifier("newProject.conflict.rename")
        case .localNameCollision, .reservedByAnotherRequest:
            Button(Self.separateProjectButtonTitle()) {
                chooseSeparateProjectName()
            }
                .keyboardShortcut(.defaultAction)
                .disabled(isResolvingConflict)
                .accessibilityIdentifier("newProject.conflict.rename")
        }
    }

    @ViewBuilder
    private var createButton: some View {
        Button(createActionLabel) {
            startCreation()
        }
        .disabled(creationBlockers.contains(where: \.blocksCreate))
        .accessibilityIdentifier("newProject.create")
    }

    /// Whether some button other than Choose Another Name already owns the
    /// default action, so two of them never claim Return at once.
    private func remoteConflictHasDefaultAction(
        _ record: TeamOrchestrator.ProjectConflictRecord
    ) -> Bool {
        !projectNameConflict.blocksCreate
            || record.canOpenRemoteProject
            || record.canRepairRemoteLeaderProcess
    }

    /// What owns the colliding name on the remote host, so the user can tell
    /// a live Project from a leftover record and act on the right one.
    @ViewBuilder
    private var remoteCollisionDetails: some View {
        if case let .remoteNameCollision(record) = projectNameConflict,
           case let .remote(_, hostName) = record.location {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Label(
                        "Existing remote Project",
                        systemImage: record.canOpenRemoteProject
                            ? "folder.fill" : "exclamationmark.triangle.fill"
                    )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(
                            record.canOpenRemoteProject ? Color.accentColor : Color.orange
                        )
                    Spacer(minLength: 8)
                    if conflictHost(record)?.isRefreshing == true {
                        ProgressView().controlSize(.small)
                    } else {
                        Button {
                            refreshConflictHost(record)
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .controlSize(.small)
                        .disabled(isResolvingConflict || conflictHost(record) == nil)
                        .help("Re-read this machine's Projects, ignoring what is cached here.")
                        .accessibilityIdentifier("newProject.conflict.refreshHost")
                    }
                }
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                    conflictDetailRow("Host", hostName)
                    conflictDetailRow("Directory", record.identity.workingDirectory ?? "Not recorded")
                    conflictDetailRow("Project ID", record.identity.projectID ?? "Not recorded")
                    conflictDetailRow(
                        "Leader",
                        record.leaderProcessActiveKnown
                            ? (record.leaderReady ? "Active" : "Idle shell")
                            : (record.leaderReady ? "Surface present" : "No surface")
                    )
                    conflictDetailRow(
                        "Ownership",
                        record.presentationOwnedByRequester
                            ? "This installation"
                            : "Another installation"
                    )
                    if let host = conflictHost(record) {
                        conflictDetailRow(
                            "Roster",
                            Self.rosterFreshnessText(host),
                            tint: record.rosterVerified ? nil : .orange
                        )
                    }
                }
                Text(Self.remoteCollisionGuidance(record))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                (record.canOpenRemoteProject ? Color.accentColor : Color.orange).opacity(0.08),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("newProject.conflict.remoteDetails")
        }
    }

    /// What this record is, and the one action that fits the state it is in.
    ///
    /// Every branch of this used to open with "Open Existing to reuse this
    /// Project" — including the state where that button is not offered at all,
    /// because adoption refuses a manifest whose leader process is gone. The
    /// leaderless case leads now, since it is both the most common and the one
    /// with a real repair.
    static func remoteCollisionGuidance(
        _ record: TeamOrchestrator.ProjectConflictRecord
    ) -> String {
        if record.canRepairRemoteLeaderProcess {
            return "This Project is intact on the machine; only its leader process has "
                + "exited. Repair collaboration starts a new leader and reattaches the "
                + "agents that are still running. Delete the record only if the Project is "
                + "gone; files and the workspace stay."
        }
        if record.remoteLeaderProcessIsInactive {
            return record.presentationOwnedByRequester
                ? "This Project's leader process has exited, and the record carries no exact "
                    + "team identity to repair against. Delete the record and create the "
                    + "Project again; files and the workspace stay."
                : "This Project's leader process has exited and another installation owns "
                    + "this record, so only that installation can repair it. Reclaim Name "
                    + "frees the name here."
        }
        if record.canDeleteOwnedRemoteRecord {
            return "Open Existing to reuse this Project. Delete the record only if this "
                + "Project is gone; files and the workspace stay."
        }
        if record.presentationOwnedByRequester {
            return "Open Existing to reuse this Project. Its leader is running, so the "
                + "record cannot be deleted."
        }
        if record.canRepairStaleRemoteRecord {
            return "Open Existing to reuse this Project. Another installation owns this "
                + "record, so only Reclaim Name can free it — and only while nothing behind "
                + "it is running."
        }
        return "Open Existing to reuse this Project. Another installation owns this record "
            + "and its leader is running."
    }

    // MARK: - Preflight

    /// One thing the sheet already knows, before Create is pressed.
    struct PreflightRow: Identifiable, Equatable {
        enum State: Equatable {
            case ok
            /// Being determined right now.
            case working
            /// Worth knowing, but it does not stop the run.
            case warning
            /// This will stop the run.
            case failed
        }

        let id: String
        let title: String
        let detail: String
        let state: State
    }

    /// What can be checked without starting anything.
    ///
    /// All of it used to be invisible until creation ran, so every failure
    /// rooted in the machine, its Project roster, or the branch arrived as a
    /// disabled button with one sentence beneath it. The roster line matters
    /// most: it is the only place the app can say that what it knows about a
    /// machine's Projects is older than the machine.
    private var preflightRows: [PreflightRow] {
        var rows: [PreflightRow] = []

        let connected = hostStore.sortedHosts.filter(\.isConnected)
        if let stale = connected.first(where: { !$0.teamRosterIsVerified }) {
            rows.append(.init(
                id: "roster", title: "Project roster",
                detail: "\(stale.displayName): \(Self.rosterFreshnessText(stale))",
                state: .warning
            ))
        } else if !connected.isEmpty {
            rows.append(.init(
                id: "roster", title: "Project roster",
                detail: connected.count == 1
                    ? "confirmed on \(connected[0].displayName)"
                    : "confirmed on \(connected.count) machines",
                state: .ok
            ))
        }

        let conflict = projectNameConflict
        if case .none = conflict {
            if !effectiveName.isEmpty {
                rows.append(.init(
                    id: "name", title: "Project name",
                    detail: "\(effectiveName) is available", state: .ok
                ))
            }
        } else {
            rows.append(.init(
                id: "name", title: "Project name",
                detail: Self.preflightNameDetail(conflict),
                state: conflict.blocksCreate ? .failed : .warning
            ))
        }
        return rows
    }

    /// The name row's status in one short line.
    ///
    /// Deliberately not `projectConflictMessage`: the footer already prints
    /// that whole sentence whenever it blocks, and repeating it here wrapped
    /// to two lines and pushed the collision card — the part carrying the
    /// host, the Project ID and the roster's age — off the bottom of a sheet
    /// with a fixed height.
    static func preflightNameDetail(
        _ conflict: TeamOrchestrator.ProjectNameConflict
    ) -> String {
        let host: String? = {
            guard case let .remote(_, hostName)? = conflict.record?.location else { return nil }
            return hostName
        }()
        if !conflict.blocksCreate {
            return host.map { "held by an unconfirmed record on \($0); it cannot block creation" }
                ?? "held by an unconfirmed record; it cannot block creation"
        }
        switch conflict {
        case .reservedByAnotherRequest:
            return "another window is creating this name"
        case .incomplete:
            return "an unfinished setup holds this name"
        default:
            return host.map { "already used by a Project on \($0)" }
                ?? "already used by another Project"
        }
    }

    @ViewBuilder
    private var preflightSection: some View {
        let rows = preflightRows
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(rows) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        preflightSymbol(row.state)
                            .frame(width: 14)
                        Text(row.title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 96, alignment: .leading)
                        Text(row.detail)
                            .font(.caption)
                            .foregroundStyle(Self.preflightColor(row.state))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("newProject.preflight.\(row.id)")
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityIdentifier("newProject.preflight")
        }
    }

    @ViewBuilder
    private func preflightSymbol(_ state: PreflightRow.State) -> some View {
        switch state {
        case .ok:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .working:
            ProgressView().controlSize(.small)
        case .warning:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }

    static func preflightColor(_ state: PreflightRow.State) -> Color {
        switch state {
        case .ok, .working: .secondary
        case .warning: .orange
        case .failed: .red
        }
    }

    // MARK: - Roster freshness

    static let rosterStampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    /// How current this machine's Project list is, in one line.
    ///
    /// A failed read keeps the previous roster on purpose, so without this the
    /// UI showed a frozen list and a connected machine with nothing to
    /// separate them — and a Project deleted on its host went on owning its
    /// name with no visible reason.
    static func rosterFreshnessText(_ host: HostEntry, now: Date = Date()) -> String {
        guard let confirmed = host.teamsConfirmedAt else {
            guard let failure = host.lastRosterFailure else { return "not read yet" }
            return "never confirmed · \(failure)"
        }
        let stamp = rosterStampFormatter.string(from: confirmed)
        guard let failure = host.lastRosterFailure else { return "confirmed \(stamp)" }
        return "last confirmed \(stamp) (\(elapsedText(from: confirmed, to: now)) ago) · \(failure)"
    }

    private func conflictHost(
        _ record: TeamOrchestrator.ProjectConflictRecord
    ) -> HostEntry? {
        guard case let .remote(hostKey, _) = record.location else { return nil }
        return hostStore.sortedHosts.first { $0.id == hostKey }
    }

    /// Re-read this Project's machine, ignoring what is already cached.
    ///
    /// `resyncConnectedHost` has existed for the sidebar since a host could
    /// read `connected` with a dead roster behind it. New Project — the one
    /// place where that roster actually stops the user — had no way to ask.
    private func refreshConflictHost(_ record: TeamOrchestrator.ProjectConflictRecord) {
        guard let host = conflictHost(record) else { return }
        creationError = nil
        submissionConflict = nil
        showsActivityLog = true
        guard hostStore.resyncConnectedHost(host) else {
            creationError = "\(host.displayName) is not connected, so its Projects "
                + "cannot be re-read. Reconnect it in Settings → Peer Hosts."
            return
        }
    }

    // MARK: - Activity log

    static let activityStampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    /// Newest first, bounded. Reversing is what lets this drop the scroll
    /// plumbing entirely: the line that matters is the one already at the top.
    private var visibleActivityEntries: [RemoteWorkLogEntry] {
        workLog.entries.suffix(400).reversed()
    }

    static func activityColor(_ severity: RemoteWorkLogSeverity) -> Color {
        switch severity {
        case .info: .secondary
        case .warning: .orange
        case .error: .red
        }
    }

    /// What the app has been doing, inside the sheet that needs it.
    ///
    /// The failure detail used to print the path of a log file and leave the
    /// user to open a terminal. Worse, the lines that explain a creation
    /// failure are usually written *before* this sheet was opened, so a panel
    /// that only streamed from subscription time would show none of them.
    /// `RemoteWorkLogBuffer` keeps that history, so this opens onto it.
    @ViewBuilder
    private var activityLogSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    showsActivityLog.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showsActivityLog ? "chevron.down" : "chevron.right")
                            .font(.caption2)
                        Text("Activity")
                            .font(.caption.weight(.medium))
                        if !showsActivityLog, let latest = workLog.entries.last {
                            Text(latest.message)
                                .font(.caption)
                                .foregroundStyle(Self.activityColor(latest.severity))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("newProject.activity.toggle")
                Spacer(minLength: 8)
                if showsActivityLog {
                    Button("Copy") { copyActivityLog() }
                        .controlSize(.small)
                        .accessibilityIdentifier("newProject.activity.copy")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 7)

            if showsActivityLog {
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(visibleActivityEntries) { entry in
                            activityRow(entry)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                }
                .frame(height: 148)
                .accessibilityIdentifier("newProject.activity.list")
                Text("Full log: \(RemoteWorkLog.path)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 7)
            }
        }
        .background(Color.secondary.opacity(0.05))
    }

    private func activityRow(_ entry: RemoteWorkLogEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Self.activityStampFormatter.string(from: entry.date))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
            Text(Self.activityLine(entry))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Self.activityColor(entry.severity))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    /// A folded run says how many times, so "still happening" stays readable.
    static func activityLine(_ entry: RemoteWorkLogEntry) -> String {
        entry.repeatCount > 1 ? "\(entry.message)  ×\(entry.repeatCount)" : entry.message
    }

    private func copyActivityLog() {
        let text = workLog.entries.suffix(400).map {
            "\(Self.activityStampFormatter.string(from: $0.date))  \(Self.activityLine($0))"
        }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func conflictDetailRow(
        _ label: String, _ value: String, tint: Color? = nil
    ) -> some View {
        GridRow {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            Text(value)
                .font(.caption.monospaced())
                .foregroundStyle(tint ?? Color.primary)
                .textSelection(.enabled)
                .lineLimit(2)
                .truncationMode(.middle)
        }
    }

    private func removeOwnedProjectRecord(_ record: TeamOrchestrator.ProjectConflictRecord) {
        guard case let .remote(hostKey, _) = record.location,
              let projectID = record.identity.projectID else { return }
        isResolvingConflict = true
        Task { @MainActor in
            defer { isResolvingConflict = false }
            do {
                try await hostStore.deleteOwnedProjectRecord(hostKey: hostKey, projectID: projectID)
                submissionConflict = nil
                creationError = nil
                RemoteWorkLog.info("Deleted remote Project record \(projectID) from New Project")
            } catch {
                creationError = "Could not delete the Project record: \(error.localizedDescription)"
            }
        }
    }

    private func repairStaleProjectRecord(_ record: TeamOrchestrator.ProjectConflictRecord) {
        guard case let .remote(hostKey, _) = record.location,
              let projectID = record.identity.projectID else { return }
        isResolvingConflict = true
        Task { @MainActor in
            defer { isResolvingConflict = false }
            do {
                try await hostStore.repairStaleProjectRecord(hostKey: hostKey, projectID: projectID)
                submissionConflict = nil
                creationError = nil
                RemoteWorkLog.info("Reclaimed Project name from \(projectID) in New Project")
            } catch {
                creationError = "Could not reclaim the name: \(error.localizedDescription)"
            }
        }
    }

    private var effectiveIsolation: Bool {
        isolateAgents && !agentsMustShareFolder
    }

    private var agentsMustShareFolder: Bool {
        Self.agentsMustShareFolder(
            sourceKind: sourceKind,
            gitURL: gitURL,
            folderIsGitWorkTree: existingFolderGitState == .repository
        )
    }

    private var existingFolderGitState: RemoteDirectoryLookup.GitFolderState? {
        guard let existingFolderGit, !existingFolderGitLookupID.isEmpty,
              existingFolderGit.id == existingFolderGitLookupID else { return nil }
        return existingFolderGit.state
    }

    /// Why agents share an existing folder although worktrees were asked for.
    private var sharedFolderReason: String? {
        guard sourceKind == .existingFolder, isolateAgents, agentsMustShareFolder,
              let state = existingFolderGitState else { return nil }
        return state.sharedFolderReason
    }

    /// An existing folder gets agent worktrees only once it is known to be a
    /// Git work tree. Until the lookup answers, agents share it: isolated team
    /// creation refuses a folder that is not a repository.
    static func agentsMustShareFolder(
        sourceKind: ProjectSourceKind,
        gitURL: String,
        folderIsGitWorkTree: Bool
    ) -> Bool {
        sourceKind == .existingFolder && gitURL.isEmpty && !folderIsGitWorkTree
    }

    private var currentProjectSource: ProjectSource {
        ProjectSource(
            hostKey: runsOnHostKey,
            projectPath: trimmedDirectory,
            gitURL: gitURL.trimmingCharacters(in: .whitespacesAndNewlines),
            gitBranch: gitBranch.trimmingCharacters(in: .whitespacesAndNewlines),
            isolateAgents: effectiveIsolation,
            kind: sourceKind
        )
    }

    private var currentProjectLeader: ProjectLeader {
        ProjectLeader(
            mode: leaderCli,
            model: leaderModel,
            effort: leaderCli == "repl" ? "" : AgentRolePreset.normalizeEffort(leaderEffort, for: leaderCli),
            endpoint: runsOnHostKey.map { .peer(hostKey: $0) } ?? .local,
            delegationLevel: delegationLevel
        )
    }

    private var projectNameConflict: TeamOrchestrator.ProjectNameConflict {
        if let submissionConflict { return submissionConflict }
        guard !effectiveName.isEmpty, !trimmedDirectory.isEmpty else { return .none }
        return TeamOrchestrator.shared.projectNameConflict(
            name: effectiveName,
            identity: ProjectCreationFlow.projectIdentity(
                source: currentProjectSource, leader: currentProjectLeader
            ),
            currentTabManager: tabManager
        )
    }

    private var projectConflictInputID: String {
        [
            effectiveName, trimmedDirectory, runsOnHostKey ?? "local",
            sourceKind.rawValue, gitURL, gitBranch, leaderCli, leaderModel,
        ].joined(separator: "\u{1f}")
    }

    private var projectConflictMessage: String? {
        let conflict = projectNameConflict
        guard conflict.blocksCreate else { return nil }
        return ProjectCreationFlow.conflictDescription(conflict)
    }

    private func chooseSeparateProjectName() {
        creationError = nil
        submissionConflict = nil
        if currentStep == .project {
            focusedField = .name
        } else {
            currentStep = .project
            // The name field exists only once the Project step is drawn.
            DispatchQueue.main.async { focusedField = .name }
        }
    }

    private func openExistingProject(
        _ record: TeamOrchestrator.ProjectConflictRecord
    ) {
        isResolvingConflict = true
        Task { @MainActor in
            defer { isResolvingConflict = false }
            let outcome = await TeamOrchestrator.shared.openExistingProjectOutcome(
                record, from: tabManager
            )
            guard outcome == .opened else {
                creationError = Self.openExistingFailureMessage(outcome, record: record)
                return
            }
            onClose()
        }
    }

    /// Name the step that actually declined, and the one move that answers it.
    ///
    /// The single sentence this replaced — "It may no longer be available" —
    /// was wrong in the case users hit most: the Project was still on its host,
    /// still listed, still holding the name, and only its leader process had
    /// exited. Saying "gone" there sends people to delete a record and rebuild
    /// a Project that needed a leader restarted.
    static func openExistingFailureMessage(
        _ outcome: TeamOrchestrator.OpenExistingProjectOutcome,
        record: TeamOrchestrator.ProjectConflictRecord
    ) -> String {
        let hostName: String? = {
            if case let .remote(_, name) = record.location { return name }
            return nil
        }()
        switch outcome {
        case .opened:
            return ""
        case .noProjectRecord:
            return "This record carries no exact Project ID, so there is nothing specific to open."
        case .workspaceGone:
            return "That Project's window is no longer open. Close this sheet and reopen it to refresh."
        case .hostDisconnected:
            return "\(hostName ?? "The Project's machine") is not connected right now. "
                + "Reconnect it, then try again."
        case .manifestGone:
            return "\(hostName ?? "That machine") no longer lists this Project. It was removed "
                + "elsewhere; close this sheet and reopen it to refresh."
        case .leaderProcessInactive:
            let where_ = hostName ?? "its machine"
            return record.canRepairRemoteLeaderProcess
                ? "This Project is still on \(where_), but its leader process has exited. "
                    + "Choose Repair collaboration to start a new leader on it."
                : "This Project is still on \(where_), but its leader process has exited and "
                    + "another installation owns the record, so only that installation can "
                    + "repair it."
        case .attachFailed:
            return "Could not attach this Project's panes. Check the machine's connection, "
                + "then try again."
        }
    }

    /// The Project is intact on its host and only the leader has exited, so
    /// recover it in place rather than making the user rename around it.
    /// `repairCollaboration` owns the whole sequence: it rebuilds the owner's
    /// repair state from the exact durable identity, boots a replacement
    /// leader, and reattaches the workers that are still running.
    private func repairRemoteLeaderProcess(
        _ record: TeamOrchestrator.ProjectConflictRecord
    ) {
        guard case let .remote(hostKey, _) = record.location,
              let projectID = record.identity.projectID,
              let teamName = record.teamName else { return }
        isResolvingConflict = true
        Task { @MainActor in
            defer { isResolvingConflict = false }
            let report = await TeamOrchestrator.shared.repairCollaboration(
                teamName: teamName,
                exactIdentity: .init(
                    hostKey: hostKey,
                    teamUUID: record.remoteTeamUUID,
                    projectID: projectID
                )
            )
            guard report.succeeded else {
                creationError = "Could not repair this Project. \(report.message)"
                return
            }
            // Repair materializes its workspace unselected so recovery never
            // steals focus. The user asked for this one, so select it.
            if let workspaceID = TeamOrchestrator.shared.teams[teamName]?.workspaceId,
               let manager = AppDelegate.shared?.tabManagerFor(tabId: workspaceID),
               let workspace = manager.tabs.first(where: { $0.id == workspaceID }) {
                manager.selectWorkspace(workspace)
            }
            submissionConflict = nil
            creationError = nil
            RemoteWorkLog.info(
                "Repaired remote Project leader \(projectID) from New Project"
            )
            onClose()
        }
    }

    private func resumeExistingProject(
        _ record: TeamOrchestrator.ProjectConflictRecord
    ) {
        guard let teamName = record.teamName else { return }
        isResolvingConflict = true
        Task { @MainActor in
            defer { isResolvingConflict = false }
            let outcome = await TeamOrchestrator.shared.openExistingProjectOutcome(
                record, from: tabManager
            )
            guard outcome == .opened else {
                creationError = Self.openExistingFailureMessage(outcome, record: record)
                return
            }
            let repaired = await TeamOrchestrator.shared.resumeIncompleteProjectSetup(
                teamName: teamName
            )
            if repaired {
                onClose()
            } else {
                creationError = TeamOrchestrator.shared.teams[teamName]?.leaderFailureDescription
                    ?? "Could not resume the Project setup."
            }
        }
    }

    private func discardExistingProject(
        _ record: TeamOrchestrator.ProjectConflictRecord
    ) {
        guard let teamName = record.teamName else { return }
        pendingConflictDiscardTeamName = teamName
    }

    private func performConflictDiscard(teamName: String) {
        isResolvingConflict = true
        Task { @MainActor in
            defer { isResolvingConflict = false }
            do {
                try await TeamOrchestrator.shared.deleteProject(
                    teamName: teamName, tabManager: tabManager
                )
                creationError = nil
            } catch {
                creationError = "Could not discard the incomplete Project: \(error.localizedDescription)"
            }
        }
    }

    /// `leaderPrimaryPolicy` is the answer to the leader-work dialog. It is a
    /// parameter, not state, so it covers this attempt and no later one.
    private func startCreation(
        leaderPrimaryPolicy: PeerProjectBootstrap.PrimaryPolicy = .align
    ) {
        let creationName = effectiveName
        if let problem = PeerProjectBootstrap.repositoryURLProblem(gitURL) {
            creationError = problem
            RemoteWorkLog.error("Could not create \(creationName): \(problem)")
            return
        }
        let localDirectory = runsOnHostKey == nil
            ? trimmedDirectory
            : FileManager.default.homeDirectoryForCurrentUser.path
        let source = currentSource
        let leader = currentLeader

        showsCreationProgress = true
        creationStartedAt = Date()
        creationError = nil
        // Retry runs through here again, so the previous attempt's red rows and
        // opened detail have to go with it — otherwise the second run reads as
        // the first one still failing.
        showsFailureDetail = false
        // The same list Review showed. A plan that cannot be made fails the
        // same way inside `create`, which then names the reason.
        bootSteps = (try? ProjectCreationFlow.plannedRun(
            directory: localDirectory, rows: agents, source: source, leader: leader
        ).steps) ?? []

        Task { @MainActor in
            do {
                let result = try await onCreate(
                    creationName,
                    localDirectory,
                    agents,
                    source,
                    leader,
                    leaderPrimaryPolicy,
                    handleCreationEvent
                )
                if case .created = result {
                    onClose()
                }
            } catch let error as ProjectCreationFlow.CreationError {
                if case .nameConflict(let conflict) = error {
                    // A collision is not a failed partial creation. Returning
                    // to settings removes the destructive failure actions that
                    // could otherwise delete the existing Project we rejected.
                    submissionConflict = conflict
                    showsCreationProgress = false
                    creationError = nil
                    showsFailureDetail = false
                    bootSteps = []
                    RemoteWorkLog.error(
                        "Could not create \(creationName): \(error.localizedDescription)"
                    )
                    return
                }
                if case .leaderWorkAtRisk(let work) = error {
                    showsCreationProgress = false
                    creationError = nil
                    showsFailureDetail = false
                    bootSteps = []
                    pendingLeaderWork = work
                    RemoteWorkLog.warning("\(creationName) waits for a decision: \(error.localizedDescription)")
                    return
                }
                let message = error.localizedDescription
                creationError = message
                failRunningBootStep(message: message)
                RemoteWorkLog.error("Could not create \(creationName): \(message)")
            } catch {
                let message = error.localizedDescription
                creationError = message
                failRunningBootStep(message: message)
                RemoteWorkLog.error("Could not create \(creationName): \(message)")
            }
        }
    }

    #if DEBUG
    /// Opens the progress view on a run partway through, so a screenshot can
    /// show it without pressing Create (which no socket command can do).
    /// Lets a socket test open the sheet with a source already chosen, so the
    /// folder verdict and the shared-folder warning can be captured without
    /// typing into the sheet. Keys: `source` (clone/existingFolder/empty),
    /// `url`, `directory`, `isolate`, `advanced`.
    private func applyDebugPrefillIfAsked() {
        guard let prefill = UserDefaults.standard.dictionary(forKey: "termMesh.debug.newProjectPrefill")
        else { return }
        // Switching to an existing folder clears the field and then takes the
        // pending path, as "Open as Existing folder" does.
        if let value = prefill["directory"] as? String { pendingExistingFolderPath = value }
        if let raw = prefill["source"] as? String, let kind = ProjectSourceKind(rawValue: raw) {
            sourceKind = kind
        }
        if let value = prefill["url"] as? String { gitURL = value }
        if let value = prefill["isolate"] as? Bool { isolateAgents = value }
        if let value = prefill["advanced"] as? Bool { showsAdvancedOptions = value }
    }

    private func showDebugProgressPreviewIfAsked() {
        guard UserDefaults.standard.bool(forKey: "termMesh.debug.newProjectProgressPreview"),
              var steps = try? ProjectCreationFlow.plannedRun(
                  directory: trimmedDirectory, rows: agents,
                  source: currentSource, leader: currentLeader
              ).steps
        else { return }
        for index in steps.indices {
            switch steps[index].phase {
            case .folders, .cleanup:
                steps[index].status = .completed
            case .team where steps[index].id == ProjectBootStep.leaderID:
                steps[index].status = .completed
            case .team:
                steps[index].status = steps[..<index].contains { $0.status == .running } ? .pending : .running
            }
        }
        bootSteps = steps
        creationStartedAt = Date().addingTimeInterval(-12)
        showsCreationProgress = true
    }
    #endif

    private var currentSource: ProjectSource {
        ProjectSource(
            hostKey: runsOnHostKey,
            projectPath: trimmedDirectory,
            gitURL: gitURL.trimmingCharacters(in: .whitespacesAndNewlines),
            gitBranch: gitBranch.trimmingCharacters(in: .whitespacesAndNewlines),
            isolateAgents: effectiveIsolation,
            kind: sourceKind
        )
    }

    private var currentLeader: ProjectLeader {
        ProjectLeader(
            mode: leaderCli,
            model: leaderModel,
            effort: leaderCli == "repl" ? "" : AgentRolePreset.normalizeEffort(leaderEffort, for: leaderCli),
            endpoint: runsOnHostKey.map { .peer(hostKey: $0) } ?? .local,
            delegationLevel: delegationLevel
        )
    }

    /// The run as Review shows it: the steps `create` will report, marked
    /// with what the form already knows about each.
    private var reviewPlan: Result<[ProjectBootStep], Error> {
        let localDirectory = runsOnHostKey == nil
            ? trimmedDirectory
            : FileManager.default.homeDirectoryForCurrentUser.path
        do {
            let run = try ProjectCreationFlow.plannedRun(
                directory: localDirectory, rows: agents, source: currentSource, leader: currentLeader
            )
            return .success(Self.annotated(run, notes: planNotes(for: run)))
        } catch {
            return .failure(error)
        }
    }

    private func planNotes(
        for run: ProjectCreationFlow.PlannedRun
    ) -> [String: ProjectBootStep.Attention] {
        var notes: [String: ProjectBootStep.Attention] = [:]
        for (hostKey, stepID) in run.checkoutStepIDsByHost {
            guard let hostKey else { continue }
            let host = hostStore.sortedHosts.first { $0.id == hostKey }
            guard host?.isLaunchable != true else { continue }
            notes[stepID] = .blocked(
                host?.isConnected == true
                    ? "\(host?.displayName ?? machineLabel(hostKey)) is still preparing remote tools."
                    : "\(host?.displayName ?? machineLabel(hostKey)) is not connected."
            )
        }
        for missing in missingRemoteCLIs where notes[missing.stepID] == nil {
            notes[missing.stepID] = .warning(missing.message)
        }
        guard let sourceID = run.sourceCheckoutStepID, notes[sourceID] == nil else { return notes }
        switch folderVerdict {
        case let .blocked(reason, _, _)?:
            notes[sourceID] = .blocked(reason)
        case let .reuse(branch, hasChanges, requestedBranch)?:
            let text = Self.reuseDescription(
                sourceKind: sourceKind, branch: branch,
                hasChanges: hasChanges, requestedBranch: requestedBranch, use: folderUse
            )
            notes[sourceID] = reuseNeedsAttention(hasChanges: hasChanges) ? .warning(text) : .note(text)
        case .willCreate?, nil:
            break
        }
        if notes[sourceID].isNilOrNote, sourceKind == .clone, branchPresence == .missing {
            notes[sourceID] = .warning(
                "\(RepositoryBranchLookup.singleLine(gitBranch)) is not a branch of this repository."
            )
        }
        if notes[sourceID] == nil, folderInspection == nil, !folderInspectionID.isEmpty, !isInspectingFolder {
            notes[sourceID] = .warning("The folder could not be read; setup checks it.")
        }
        return notes
    }

    static func annotated(
        _ run: ProjectCreationFlow.PlannedRun,
        notes: [String: ProjectBootStep.Attention]
    ) -> [ProjectBootStep] {
        run.steps.map { step in
            var step = step
            step.attention = notes[step.id]
            return step
        }
    }

    private func handleCreationEvent(_ event: ProjectCreationEvent) {
        bootSteps = Self.applying(event, to: bootSteps)
    }

    static func applying(
        _ event: ProjectCreationEvent,
        to steps: [ProjectBootStep]
    ) -> [ProjectBootStep] {
        var result = steps
        switch event {
        case .planned(let step):
            upsert(step, in: &result)
        case .started(var step):
            step.status = .running
            upsert(step, in: &result)
        case .completed(let id, let detail):
            if let index = result.firstIndex(where: { $0.id == id }) {
                result[index].status = .completed
                if let detail { result[index].detail = detail }
            }
        case .failed(let id, let message):
            if let index = result.firstIndex(where: { $0.id == id }) {
                result[index].status = .failed(message)
            }
        }
        return result.sorted(by: { $0.order < $1.order })
    }

    private static func upsert(_ step: ProjectBootStep, in steps: inout [ProjectBootStep]) {
        if let index = steps.firstIndex(where: { $0.id == step.id }) {
            steps[index] = step
        } else {
            steps.append(step)
        }
    }

    private func failRunningBootStep(message: String) {
        if let index = bootSteps.firstIndex(where: { $0.status == .running }) {
            bootSteps[index].status = .failed(message)
        }
    }

    /// Every reason Create is off, in the order the footer names them. The
    /// footer, the Create button and the step marks all read this one list,
    /// so none of them can disagree about whether the run can start.
    private var creationBlockers: [CreationBlocker] {
        CreationBlocker.collect(.init(
            projectConflict: projectConflictMessage,
            placement: placementBlockerMessage.map { (placementBlockerStep, $0) },
            folder: folderBlockerMessage,
            remoteMemberCannotStayRunning: TeamAgentComposer.blocksRemoteTeamCreation(
                agents: agents, hosts: hostStore.sortedHosts, requiresDurableProject: true
            ),
            missingRemoteCLIs: missingRemoteCLIs,
            sharedFolderReason: sharedFolderReason,
            folderState: existingFolderGitState,
            sourceKind: sourceKind,
            branch: gitBranch,
            branchPresence: branchPresence,
            gitURL: gitURL,
            directory: trimmedDirectory,
            projectName: effectiveName
        ))
    }

    /// Where a placement problem is fixed: the leader's machine is chosen on
    /// the Project step, every agent's on the Team step.
    private var placementBlockerStep: NewProjectStep {
        if agentsOutsideRemoteLeaderHost.isEmpty, agentsMissingHostDirectory.isEmpty,
           let leaderHost = runsOnHostKey,
           selectablePeers.first(where: { $0.id == leaderHost })?.isLaunchable != true {
            return .project
        }
        return .team
    }

    private var createActionLabel: String {
        switch sourceKind {
        case .clone: "Clone Repository"
        case .existingFolder: "Open Project"
        case .empty: "Create Empty Project"
        }
    }

    private var creationSummary: String {
        var action: String
        switch sourceKind {
        case .clone:
            action = "Clone \(gitURL.isEmpty ? "repository" : gitURL)"
            if !gitBranch.isEmpty {
                action += " · \(gitBranch)"
            }
        case .existingFolder: action = "Use existing folder"
        case .empty: action = "Create empty Git project"
        }
        let machine = runsOnHostKey.flatMap { hostKey in
            placeableHosts.first(where: { $0.id == hostKey })?.displayName
        } ?? "This Mac"
        let checkout = effectiveIsolation
            ? "\(agents.count) agent worktree\(agents.count == 1 ? "" : "s")"
            : "shared checkout"
        return "\(action) → \(trimmedDirectory) · Leader: \(machine) · \(agentPlacementCompactSummary) · \(checkout)"
    }

    /// Why the create button is off, when placement is the reason.
    private var placementBlockerMessage: String? {
        let outsideLeaderHost = agentsOutsideRemoteLeaderHost
        if !outsideLeaderHost.isEmpty {
            let names = outsideLeaderHost.map(\.preset.displayName).joined(separator: ", ")
            return "A remote Project can reopen on another client only when every agent "
                + "runs with its leader on \(machineLabel(runsOnHostKey)). Move these agents there: \(names)."
        }
        let missing = agentsMissingHostDirectory
        if !missing.isEmpty {
            let names = missing.map(\.preset.displayName).joined(separator: ", ")
            return missing.count == 1
                ? "\(names) runs on another machine but has no project folder yet."
                : "These agents run on another machine but have no project folder yet: \(names)."
        }
        let offline = Set([runsOnHostKey].compactMap { $0 } + agents.compactMap(\.hostKey))
            .filter { hostKey in
                selectablePeers.first(where: { $0.id == hostKey })?.isLaunchable != true
            }
        guard !offline.isEmpty else { return nil }
        let labels = offline.map { machineLabel($0) }.sorted().joined(separator: ", ")
        // Picking a machine starts connecting it, so while that is in flight
        // the honest answer is "wait a moment", not "this cannot launch" —
        // the latter reads as a dead end and sends people out of the sheet.
        let allStillConnecting = offline.allSatisfy { hostKey in
            placeableHosts.first(where: { $0.id == hostKey })?.connectionState == .connecting
        }
        if allStillConnecting {
            return "Connecting to \(labels)…"
        }
        // "Not ready" covers three different situations, and the button beside
        // it does a different thing in each. Saying which one it is turns a
        // verdict into something the person can act on.
        if offline.count == 1,
           let hostKey = offline.first,
           let host = placeableHosts.first(where: { $0.id == hostKey }) {
            switch host.connectionState {
            case .failed(let reason):
                return "\(labels) could not be reached — \(reason)"
            case .saved:
                return "\(labels) is not connected yet."
            case .connected:
                // Connected but not launchable: the PATH a remote CLI needs is
                // still unresolved, so starting now would launch with the
                // wrong search path (see `HostEntry.isLaunchable`).
                return "\(labels) is connected but still resolving where its tools live."
            case .connecting:
                break
            }
        }
        return offline.count == 1
            ? "\(labels) is not ready to launch remote tools."
            : "These machines are not ready to launch remote tools: \(labels)."
    }

    /// Whether the branch typed here is one the remote actually has.
    ///
    private var branchPresence: RepositoryBranchLookup.Presence {
        RepositoryBranchLookup.presence(
            of: gitBranch, in: repositoryBranches, loading: isLoadingRepositoryBranches
        )
    }

    @ViewBuilder
    private var branchPresenceCaption: some View {
        switch branchPresence {
        case .exists:
            Label(
                "\(RepositoryBranchLookup.singleLine(gitBranch)) exists in this repository",
                systemImage: "checkmark.circle.fill"
            )
            .font(.caption)
            .foregroundStyle(.green)
        case .missing:
            Label(
                defaultRepositoryBranch.map {
                    "No branch named \(RepositoryBranchLookup.singleLine(gitBranch)) here — the clone will fail. Default: \($0)"
                } ?? "No branch named \(RepositoryBranchLookup.singleLine(gitBranch)) in this repository — the clone will fail",
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.caption)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
        case .unknown:
            if let defaultRepositoryBranch {
                Text("\(repositoryBranches.count) branches · Default: \(defaultRepositoryBranch)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The machines this sheet is waiting on, and cannot start without.
    ///
    /// Excludes the ones already connecting: those need patience, not another
    /// attempt. A connected-but-not-launchable host is included on purpose —
    /// it is still resolving the PATH a remote CLI needs, and reconnecting is
    /// what settles it if that stalled.
    private var placementRetryHosts: [HostEntry] {
        let keys = Set([runsOnHostKey].compactMap { $0 } + agents.compactMap(\.hostKey))
        return keys.compactMap { key in placeableHosts.first(where: { $0.id == key }) }
            .filter { !$0.isLaunchable && $0.connectionState != .connecting }
            .sorted { $0.displayName < $1.displayName }
    }

    /// Saying a machine is not ready and offering nothing to do about it is a
    /// dead end: this sheet has no other place to connect from, and leaving it
    /// to use the sidebar discards the form. The action is the same one the
    /// sidebar offers — reconnect — placed where the reason is stated.
    private var placementRetryTitle: String? {
        let hosts = placementRetryHosts
        guard let first = hosts.first else { return nil }
        if hosts.count > 1 { return "Reconnect machines" }
        if case .failed = first.connectionState { return "Retry \(first.displayName)" }
        return "Connect \(first.displayName)"
    }

    private func runPlacementRetry() {
        let store = RemoteHostStore.shared
        for host in placementRetryHosts {
            switch host.connectionState {
            case .connected:
                // The tunnel is up and only the authenticated CLI directory
                // handshake is outstanding. Re-read it; a retry here would
                // replace the transport every open pane on the host rides.
                _ = store.resyncConnectedHost(host)
            case .failed, .saved:
                _ = store.retryConnectingHost(host)
            case .connecting:
                break
            }
        }
    }

    /// The same host editor the sidebar uses, opened without throwing away the
    /// Project form. Retry handles a stale route automatically; this action is
    /// the deeper lane for daemon cleanup, binary drift, install/update and
    /// project-root repair when reconnect alone is not enough.
    private var peerHostRecoveryContext: PeerHostEditorContext? {
        let selectedKeys = Set(
            [runsOnHostKey].compactMap { $0 } + agents.compactMap(\.hostKey)
        )
        let candidates = selectedKeys.compactMap { key in
            placeableHosts.first(where: { $0.id == key })
        }
        let host = placementRetryHosts.first ?? candidates.first
        guard let profileID = host?.profileID,
              let profile = PeerHostProfileStore.shared.profile(id: profileID)
        else { return nil }
        return PeerHostEditorContext(profile: profile, isNew: false)
    }

    private func openPeerHostRecovery() {
        peerHostEditorContext = peerHostRecoveryContext
    }

    /// Peer-bound agents whose project folder is still blank.
    ///
    /// A remote agent without a directory fails at creation — the host, not
    /// this app, decides where a checkout lives, and there is no local path to
    /// borrow. Refusing here turns that into a disabled button with a reason
    /// instead of a run that dies partway.
    private var agentsMissingHostDirectory: [TeamAgentRow] {
        agents.filter { agent in
            let hostKey = Self.resolvedAgentHostKey(
                mode: agentPlacementMode,
                leaderHostKey: runsOnHostKey,
                allAgentsHostKey: allAgentsHostKey,
                explicitHostKey: agent.hostKey,
                inheritsDefault: inheritedAgentIDs.contains(agent.id)
            )
            guard hostKey != nil else { return false }
            let resolved = agent.hostDirectory.isEmpty
                ? defaultAgentHostDirectory
                : agent.hostDirectory
            return resolved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// v1 manifests contain daemon-local surface ids, so a remote Project is
    /// portable between viewers only when leader and members share one host.
    private var agentsOutsideRemoteLeaderHost: [TeamAgentRow] {
        guard let leaderHostKey = runsOnHostKey else { return [] }
        return agents.filter { agent in
            Self.resolvedAgentHostKey(
                mode: agentPlacementMode,
                leaderHostKey: leaderHostKey,
                allAgentsHostKey: allAgentsHostKey,
                explicitHostKey: agent.hostKey,
                inheritsDefault: inheritedAgentIDs.contains(agent.id)
            ) != leaderHostKey
        }
    }

    private func applyInitialTeamPreset() {
        guard agents.isEmpty else { return }
        if let pinnedId = teamTemplateManager.pinnedId,
           pinnedId.category == .smart,
           let template = teamTemplateManager.template(for: pinnedId) {
            applyTemplate(template)
        }
        if agents.isEmpty { applyDefaultTeam() }
    }

    private func applyDefaultTeam() {
        guard var preset = presetManager.presets.first(where: { $0.name == "executor" })
            ?? presetManager.presets.first else { return }
        preset.cli = "claude"
        preset.model = AgentRolePreset.defaultModel(for: "claude")
        leaderCli = "claude"
        leaderModel = Self.defaultLeaderModel(for: "claude")
        leaderEffort = ""
        selectedTeamPresetId = nil
        installPresetAgents([
            TeamAgentRow(preset: preset, customInstructions: "")
        ])
        appliedTeamSignature = currentTeamSignature
    }

    private func applyTemplate(_ template: TeamTemplate) {
        let payload = template.origin == .builtIn
            ? (teamTemplateManager.effectivePayload(for: template.id) ?? template.payload)
            : template.payload
        guard case .smart(let preset) = payload else { return }

        leaderCli = preset.leaderMode
        let leaderSelection = AgentRolePreset.separateModelAndEffort(
            model: preset.leaderModel ?? Self.defaultLeaderModel(for: leaderCli),
            effort: preset.leaderEffort,
            for: leaderCli
        )
        leaderEffort = leaderSelection.effort
        if leaderCli != "repl" {
            let candidate = leaderSelection.model
            leaderModel = AgentRolePreset.models(for: leaderCli, separateEffort: true).contains(candidate)
                ? candidate
                : Self.defaultLeaderModel(for: leaderCli)
        }

        let resolvedAgents = preset.usesExactResolution
            ? preset.resolveExactly()
            : preset.resolve(with: providerDetector)
        let rows = resolvedAgents.compactMap { resolved -> TeamAgentRow? in
            guard var role = presetManager.presets.first(where: { $0.name == resolved.role })
                    ?? presetManager.presets.first(where: { $0.name == "executor" })
                    ?? presetManager.presets.first else { return nil }
            role.cli = resolved.cli
            let selection = AgentRolePreset.separateModelAndEffort(
                model: resolved.model,
                effort: resolved.effort ?? (role.effort.isEmpty ? nil : role.effort),
                for: resolved.cli
            )
            role.model = selection.model
            role.effort = selection.effort
            let badge: TeamAgentRow.ProviderBadge
            switch resolved.status {
            case .normal:
                badge = .none
            case .best:
                badge = .best(reason: resolved.reason)
            case .fallback(let wanted):
                badge = .fallback(wanted: wanted)
            }
            return TeamAgentRow(
                preset: role,
                customInstructions: resolved.customInstructions,
                providerBadge: badge
            )
        }
        guard !rows.isEmpty else { return }
        selectedTeamPresetId = template.id
        try? teamTemplateManager.setLastSelected(id: template.id)
        installPresetAgents(rows)
        appliedTeamSignature = currentTeamSignature
    }

    private func installPresetAgents(_ rows: [TeamAgentRow]) {
        agents = rows.map { row in
            var resolved = row
            resolved.hostKey = defaultAgentHostKey
            resolved.hostDirectory = defaultAgentHostDirectory
            return resolved
        }
        let ids = Set(agents.map(\.id))
        inheritedAgentIDs = ids
        knownAgentIDs = ids
    }

    private func saveCurrentTeamPreset() {
        let name = savePresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let id = teamTemplateManager.createSmartPreset(
            name: name,
            leaderMode: leaderCli,
            leaderModel: leaderCli == "repl" ? nil : leaderModel,
            leaderEffort: leaderCli == "repl" ? nil : AgentRolePreset.normalizeEffort(leaderEffort, for: leaderCli),
            agents: currentProviderPreferences
        )
        selectedTeamPresetId = id
        appliedTeamSignature = currentTeamSignature
        showingSavePreset = false
        showPresetSavedConfirmation("Saved")
    }

    private var currentProviderPreferences: [ProviderPreference] {
        agents.map { row in
            ProviderPreference(
                role: row.preset.name,
                primaryCli: row.preset.cli,
                primaryModel: row.preset.model,
                fallbackCli: row.preset.cli,
                fallbackModel: row.preset.model,
                reason: "",
                customInstructions: row.customInstructions.isEmpty ? nil : row.customInstructions,
                effort: AgentRolePreset.normalizeEffort(row.preset.effort, for: row.preset.cli)
            )
        }
    }

    private func presentSavePresetSheet() {
        savePresetName = suggestedPresetName
        showingSavePreset = true
    }

    private func saveChangesToSelectedPreset() {
        guard let selectedTeamPresetId,
              var template = teamTemplateManager.template(for: selectedTeamPresetId) else { return }
        let sourcePayload = template.origin == .builtIn
            ? (teamTemplateManager.effectivePayload(for: selectedTeamPresetId) ?? template.payload)
            : template.payload
        guard case .smart(var preset) = sourcePayload else { return }
        preset.leaderMode = leaderCli
        preset.leaderModel = leaderCli == "repl" ? nil : leaderModel
        preset.leaderEffort = leaderCli == "repl" ? nil : AgentRolePreset.normalizeEffort(leaderEffort, for: leaderCli)
        preset.agents = currentProviderPreferences
        preset.description = "\(agents.count) agent\(agents.count == 1 ? "" : "s")"
        let updatedPayload = TeamTemplatePayload.smart(preset)

        switch template.origin {
        case .custom:
            template.payload = updatedPayload
            do {
                try teamTemplateManager.updateCustom(template)
            } catch {
                presetError = error.localizedDescription
                return
            }
        case .builtIn:
            teamTemplateManager.saveOverride(
                for: selectedTeamPresetId,
                payload: updatedPayload
            )
        }

        appliedTeamSignature = currentTeamSignature
        showPresetSavedConfirmation("Saved to \(template.name)")
    }

    private func revertCurrentTeamChanges() {
        if let selectedTeamPresetId,
           let template = teamTemplateManager.template(for: selectedTeamPresetId) {
            applyTemplate(template)
        } else {
            applyDefaultTeam()
        }
    }

    private func showPresetSavedConfirmation(_ message: String) {
        presetSaveConfirmation = message
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if !isTeamCustomized {
                presetSaveConfirmation = nil
            }
        }
    }

    static func defaultLeaderModel(for cli: String) -> String {
        cli == "claude" ? "opus" : AgentRolePreset.defaultModel(for: cli)
    }

    private func toggleSelectedPresetPin() {
        guard let id = selectedTeamPresetId else { return }
        if teamTemplateManager.pinnedId == id {
            teamTemplateManager.unpin()
        } else {
            do {
                try teamTemplateManager.pin(id: id)
            } catch {
                presetError = error.localizedDescription
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose a folder for this project"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        customDestinationParent = nil
        directory = url.path
        folderEdited = true
        if sourceKind == .existingFolder {
            name = url.lastPathComponent
            Task {
                if let origin = await Self.localGitOrigin(at: url.path) {
                    gitURL = origin
                }
            }
        }
    }

    private static func localGitOrigin(at path: String) async -> String? {
        await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", path, "remote", "get-url", "origin"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                return nil
            }
            guard process.terminationStatus == 0 else { return nil }
            let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
            let value = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : value
        }.value
    }
}

struct RemoteDirectoryListing: Equatable {
    let path: String
    let parentPath: String?
    let directories: [String]
}

enum RemoteDirectoryLookup {
    struct CompletionQuery: Equatable {
        let parentPath: String
        let prefix: String
    }

    enum LookupError: LocalizedError {
        case missingSSHRoute
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .missingSSHRoute: "The selected host has no SSH route."
            case .invalidResponse: "The host returned an invalid folder list."
            }
        }
    }

    static func singleLine(_ raw: String) -> String {
        String(raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).first ?? "")
    }

    static func completionQuery(for rawPath: String) -> CompletionQuery {
        var path = singleLine(rawPath).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return CompletionQuery(parentPath: "~", prefix: "") }
        if path != "/", path.hasSuffix("/") {
            while path.count > 1, path.hasSuffix("/") { path.removeLast() }
            return CompletionQuery(parentPath: path, prefix: "")
        }
        if path == "/" || path == "~" {
            return CompletionQuery(parentPath: path, prefix: "")
        }
        let parent = (path as NSString).deletingLastPathComponent
        let prefix = (path as NSString).lastPathComponent
        return CompletionQuery(
            parentPath: parent.isEmpty ? (path.hasPrefix("/") ? "/" : "~") : parent,
            prefix: prefix
        )
    }

    static func matches(_ directories: [String], prefix: String, limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        let filtered = directories.lazy.filter { path in
            prefix.isEmpty
                || (path as NSString).lastPathComponent.range(
                    of: prefix,
                    options: [.anchored, .caseInsensitive]
                ) != nil
        }
        return Array(filtered.prefix(limit))
    }

    static func selectedPath(
        sourceKind: ProjectSourceKind,
        folder: String,
        projectName: String
    ) -> String {
        switch sourceKind {
        case .existingFolder:
            return folder
        case .clone, .empty:
            return (folder as NSString).appendingPathComponent(projectName)
        }
    }

    static func script(for rawPath: String) -> String {
        let path = singleLine(rawPath).trimmingCharacters(in: .whitespacesAndNewlines)
        let quoted = shellQuote(path.isEmpty ? "~" : path)
        return "p=\(quoted); "
            + "case \"$p\" in '~') p=\"$HOME\" ;; '~/'*) p=\"$HOME/${p#??}\" ;; esac; "
            + "cd \"$p\" || exit 44; "
            + "printf '%s\\0' \"$(pwd -P)\"; "
            // -L so a symlinked folder is listed as the folder it points at.
            // Hosts routinely reach a checkout through a link (/srv/app ->
            // /mnt/data/app), and without this the browser shows an empty
            // parent while `cd` into the same path works. Depth is still 1, so
            // there is no link cycle to walk; a dangling link fails the -type
            // test and drops out, which is what should happen to a path that
            // cannot be entered.
            + "find -L . -mindepth 1 -maxdepth 1 -type d ! -name '.*' -print0"
    }

    static func parse(_ output: String) throws -> RemoteDirectoryListing {
        let fields = output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        guard let rawBase = fields.first else { throw LookupError.invalidResponse }
        let base = (rawBase as NSString).standardizingPath
        guard base.hasPrefix("/"), !base.contains("\n") else { throw LookupError.invalidResponse }

        var seen = Set<String>()
        let directories = fields.dropFirst().compactMap { raw -> String? in
            let relative = raw.hasPrefix("./") ? String(raw.dropFirst(2)) : raw
            guard !relative.isEmpty,
                  !relative.hasPrefix("."),
                  !relative.contains("/"),
                  !relative.contains("\n") else { return nil }
            let full = (base as NSString).appendingPathComponent(relative)
            return seen.insert(full).inserted ? full : nil
        }.sorted { lhs, rhs in
            (lhs as NSString).lastPathComponent.localizedStandardCompare(
                (rhs as NSString).lastPathComponent
            ) == .orderedAscending
        }
        let parent = base == "/" ? nil : (base as NSString).deletingLastPathComponent
        return RemoteDirectoryListing(path: base, parentPath: parent, directories: directories)
    }

    static func load(host: HostEntry, path: String) async throws -> RemoteDirectoryListing {
        guard let sshTarget = host.sshTarget, !sshTarget.isEmpty else {
            throw LookupError.missingSSHRoute
        }
        let output = try await PeerHostReadinessChecker.runScript(
            sshTarget: sshTarget,
            port: host.sshPort,
            identityFile: host.identityFile,
            script: script(for: path),
            timeoutSeconds: 15
        )
        return try parse(output)
    }

    /// What an existing folder is to Git. Agent worktrees are cut from the
    /// folder's own repository at HEAD, so only `.repository` can give them:
    /// a repository with no commit has no HEAD to cut from, and a folder
    /// inside another repository would hand agents that whole repository with
    /// its root, not this folder, as their working directory.
    enum GitFolderState: Equatable {
        case repository
        case noCommits
        case insideRepository(root: String)
        case notRepository

        /// Why local agent worktrees must not be cut for this folder, or nil.
        /// `createTeam` walks up to the nearest repository; from a folder
        /// inside another one that is the outer repository, and every agent
        /// would work at its root instead of in this folder.
        func localWorktreeRefusal(for path: String) -> String? {
            guard case .insideRepository(let root) = self else { return nil }
            return "\(path) is inside the repository at \(root), so agents cannot get their own worktrees there. Choose that folder, or let the agents share this one."
        }

        var sharedFolderReason: String? {
            switch self {
            case .repository:
                nil
            case .noCommits:
                "Agents share this folder: its repository has no commit yet, so there is nothing to make worktrees from. Commit once to give each agent its own."
            case .insideRepository(let root):
                "Agents share this folder: it is inside the repository at \(root). Choose that folder to give each agent its own worktree."
            case .notRepository:
                "Agents share this folder: it is not a Git repository."
            }
        }
    }

    /// Prints `top=`, `here=` and `head=` lines for a folder inside a Git work
    /// tree, linked worktrees included, and nothing for any other path.
    static func localGitFolderState(at path: String) async -> GitFolderState? {
        guard let output = try? await ProcessRun.capture(
            executable: "/bin/sh",
            arguments: ["-c", gitFolderStateScript(for: path)],
            timeout: 10
        ), !output.timedOut, output.status == 0 else { return nil }
        return gitFolderState(output.stdoutText)
    }

    static func gitFolderStateScript(for rawPath: String) -> String {
        let path = singleLine(rawPath).trimmingCharacters(in: .whitespacesAndNewlines)
        return "p=\(shellQuote(path)); "
            + "case \"$p\" in '~') p=\"$HOME\" ;; '~/'*) p=\"$HOME/${p#??}\" ;; esac; "
            + "cd \"$p\" 2>/dev/null || exit 0; "
            + "top=$(git rev-parse --show-toplevel 2>/dev/null) || exit 0; "
            + "head=no; git rev-parse --verify -q HEAD >/dev/null 2>&1 && head=yes; "
            + "here=$(pwd -P); shown=$top; "
            // The outer repository in the spelling the user typed (`/tmp/a`
            // for `/tmp/a/b`, not git's `/private/tmp/a`), kept only when
            // that spelling leads to the same repository: a typed path whose
            // last folder is a link elsewhere ends the same way but is not it.
            + "q=$p; while [ \"$q\" != / ] && [ \"${q%/}\" != \"$q\" ]; do q=${q%/}; done; "
            + "rel=${here#\"$top\"}; c=${q%\"$rel\"}; "
            + "case \"$c\" in /?*) [ \"$c\" != \"$q\" ] && [ \"$(cd \"$c\" 2>/dev/null && pwd -P)\" = \"$top\" ] && shown=$c ;; esac; "
            + "printf 'top=%s\\nhere=%s\\nhead=%s\\nshown=%s\\n' \"$top\" \"$here\" \"$head\" \"$shown\""
    }

    static func gitFolderState(_ scriptOutput: String) -> GitFolderState {
        var fields: [String: String] = [:]
        for line in scriptOutput.split(separator: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            fields[String(line[..<equals])] = String(line[line.index(after: equals)...])
        }
        guard let top = fields["top"], !top.isEmpty, let here = fields["here"] else {
            return .notRepository
        }
        // `--show-toplevel` and `pwd -P` both resolve symlinks (/tmp is
        // /private/tmp on macOS), so the two compare as written.
        guard top == here else {
            let shown = fields["shown"] ?? ""
            return .insideRepository(root: shown.isEmpty ? top : shown)
        }
        return fields["head"] == "yes" ? .repository : .noCommits
    }

    static func gitFolderState(host: HostEntry, path: String) async -> GitFolderState? {
        guard let sshTarget = host.sshTarget, !sshTarget.isEmpty,
              let output = try? await PeerHostReadinessChecker.runScript(
                sshTarget: sshTarget,
                port: host.sshPort,
                identityFile: host.identityFile,
                script: gitFolderStateScript(for: path),
                timeoutSeconds: 15
              )
        else { return nil }
        return gitFolderState(output)
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

enum RepositoryURLAutocomplete {
    private static let skippedDirectoryNames: Set<String> = [
        ".build", ".cache", ".swiftpm", "DerivedData", "Library",
        "node_modules", "Pods", "vendor"
    ]

    static func singleLine(_ raw: String) -> String {
        guard raw.contains(where: \.isWhitespace) else { return raw }
        let parts = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count > 1 else { return parts.first ?? "" }
        return parts.first(where: {
            PeerProjectBootstrap.repositoryURLProblem($0) == nil
        }) ?? parts.first ?? ""
    }

    static func matches(_ suggestions: [String], query rawQuery: String, limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return Array(suggestions.lazy.filter { suggestion in
            guard suggestion.caseInsensitiveCompare(query) != .orderedSame else { return false }
            return query.isEmpty || suggestion.localizedCaseInsensitiveContains(query)
        }.prefix(limit))
    }

    static func matchingCount(_ suggestions: [String], query rawQuery: String) -> Int {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return suggestions.reduce(into: 0) { count, suggestion in
            if query.isEmpty || suggestion.localizedCaseInsensitiveContains(query) {
                count += 1
            }
        }
    }

    /// The ceiling exists so a root pointed at a home directory cannot turn
    /// opening the sheet into an unbounded walk. It was 250, which a single
    /// ordinary work folder already exceeds — and it stopped silently, so the
    /// list simply ended with no sign that anything had been left out.
    /// `truncatedRepositoryScan` records when it bites.
    static private(set) var truncatedRepositoryScan = false

    static func discoverRepositories(
        under roots: [String],
        maximumDepth: Int = 4,
        maximumRepositories: Int = 2000
    ) -> [String] {
        truncatedRepositoryScan = false
        guard maximumDepth >= 0, maximumRepositories > 0 else { return [] }
        let fileManager = FileManager.default
        var queue = roots.map {
            (TeamCreationRecentDirs.normalize($0), 0)
        }
        var nextIndex = 0
        var visited = Set<String>()
        var repositories: [String] = []

        while nextIndex < queue.count {
            guard repositories.count < maximumRepositories else {
                truncatedRepositoryScan = true
                break
            }
            let (directory, depth) = queue[nextIndex]
            nextIndex += 1
            guard !directory.isEmpty, visited.insert(directory).inserted else { continue }

            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: directory, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }

            let gitMetadata = (directory as NSString).appendingPathComponent(".git")
            if fileManager.fileExists(atPath: gitMetadata) {
                repositories.append(directory)
                continue
            }
            guard depth < maximumDepth else { continue }

            let children: [URL]
            do {
                children = try fileManager.contentsOfDirectory(
                    at: URL(fileURLWithPath: directory),
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: []
                )
            } catch {
                continue
            }

            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = child.lastPathComponent
                guard !name.hasPrefix("."), !skippedDirectoryNames.contains(name) else { continue }
                guard let values = try? child.resourceValues(
                    forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
                ), values.isDirectory == true, values.isSymbolicLink != true else { continue }
                queue.append((child.standardizedFileURL.path, depth + 1))
            }
        }
        return repositories
    }

    static func loadOriginURLs(
        from directories: [String],
        searching roots: [String] = []
    ) -> [String] {
        var seenDirectories = Set<String>()
        var seenURLs = Set<String>()
        var result: [String] = []

        let discoveredDirectories = discoverRepositories(under: roots)
        for rawDirectory in directories + discoveredDirectories {
            let directory = TeamCreationRecentDirs.normalize(rawDirectory)
            guard !directory.isEmpty, seenDirectories.insert(directory).inserted else { continue }

            if let repositoryURL = originURLFromConfig(in: directory),
               seenURLs.insert(repositoryURL).inserted {
                result.append(repositoryURL)
            }
        }
        return result
    }

    static func originURLFromConfig(in repository: String) -> String? {
        let fileManager = FileManager.default
        let gitMetadata = URL(fileURLWithPath: repository).appendingPathComponent(".git")
        let configURL: URL

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: gitMetadata.path, isDirectory: &isDirectory) else {
            return nil
        }
        if isDirectory.boolValue {
            configURL = gitMetadata.appendingPathComponent("config")
        } else {
            guard let pointer = try? String(contentsOf: gitMetadata, encoding: .utf8),
                  let firstLine = pointer.split(whereSeparator: \.isNewline).first,
                  firstLine.lowercased().hasPrefix("gitdir:") else { return nil }
            let rawPath = firstLine.dropFirst("gitdir:".count)
                .trimmingCharacters(in: .whitespaces)
            let gitDirectory = URL(
                fileURLWithPath: rawPath,
                relativeTo: gitMetadata.deletingLastPathComponent()
            ).standardizedFileURL
            let commonDirectory: URL
            let commonPointer = gitDirectory.appendingPathComponent("commondir")
            if let rawCommon = try? String(contentsOf: commonPointer, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !rawCommon.isEmpty {
                commonDirectory = URL(
                    fileURLWithPath: rawCommon,
                    relativeTo: gitDirectory
                ).standardizedFileURL
            } else {
                commonDirectory = gitDirectory
            }
            configURL = commonDirectory.appendingPathComponent("config")
        }

        guard let config = try? String(contentsOf: configURL, encoding: .utf8) else {
            return nil
        }
        var isOriginSection = false
        for rawLine in config.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                let normalized = line.lowercased()
                    .replacingOccurrences(of: " ", with: "")
                    .replacingOccurrences(of: "'", with: "\"")
                isOriginSection = normalized == "[remote\"origin\"]"
                continue
            }
            guard isOriginSection, let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == "url" else { continue }
            let value = line[line.index(after: equals)...]
                .trimmingCharacters(in: .whitespaces)
            let sanitized = sanitizedURL(value)
            return sanitized.isEmpty ? nil : sanitized
        }
        return nil
    }

    private static func sanitizedURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              components.scheme != nil else { return trimmed }
        components.user = nil
        components.password = nil
        return components.string ?? trimmed
    }
}

/// Repositories the account can reach but this machine has not cloned.
///
/// The local scan can only offer what is already on disk, which makes the
/// first clone of anything the one case it cannot help with. This fills that
/// gap from the GitHub API.
///
/// Authentication is borrowed from `gh` rather than stored: the token is read
/// at call time and never written anywhere, so there is no credential for this
/// app to keep, rotate, or leak. Without `gh` the catalog is simply empty and
/// the local list stands on its own.
enum GitHubRepositoryCatalog {
    /// Long enough that opening the sheet repeatedly costs one request, short
    /// enough that a repository created this morning shows up this afternoon.
    static let cacheLifetime: TimeInterval = 6 * 60 * 60

    struct Cache: Codable {
        var fetchedAt: Date
        var sshURLs: [String]
    }

    private static var cacheURL: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".term-mesh", isDirectory: true)
            .appendingPathComponent("github-repos.json")
    }

    /// Cached SSH URLs, or nil when there is no usable cache.
    static func cached() -> [String]? {
        guard let data = try? Data(contentsOf: cacheURL),
              let cache = try? JSONDecoder().decode(Cache.self, from: data),
              Date().timeIntervalSince(cache.fetchedAt) < cacheLifetime
        else { return nil }
        return cache.sshURLs
    }

    /// Every repository the token can see, newest first, as `git@` URLs so the
    /// list is directly comparable with what the local scan produces.
    ///
    /// Returns the cache when it is fresh. A failure of any kind — no `gh`, no
    /// network, a refused token — yields an empty list rather than an error:
    /// this is an additional convenience over the local scan, never a
    /// precondition for it.
    static func load(forceRefresh: Bool = false) async -> [String] {
        if !forceRefresh, let cached = cached() { return cached }
        guard let token = await ghToken() else { return [] }
        var urls: [String] = []
        var page = 1
        // A hard page ceiling: an account with thousands of repositories should
        // not turn opening this sheet into a dozen round trips.
        while page <= 10 {
            guard let batch = await fetchPage(page, token: token), !batch.isEmpty else { break }
            urls.append(contentsOf: batch)
            if batch.count < 100 { break }
            page += 1
        }
        guard !urls.isEmpty else { return [] }
        persist(urls)
        return urls
    }

    private static func persist(_ urls: [String]) {
        let cache = Cache(fetchedAt: Date(), sshURLs: urls)
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? FileManager.default.createDirectory(
            at: cacheURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: cacheURL, options: .atomic)
        // Owner-only: the list names private repositories. `.atomic` replaces
        // the file, so the mode is reapplied on every write rather than once
        // at creation.
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: cacheURL.path
        )
    }

    private static func fetchPage(_ page: Int, token: String) async -> [String]? {
        var components = URLComponents(string: "https://api.github.com/user/repos")
        components?.queryItems = [
            URLQueryItem(name: "affiliation", value: "owner,collaborator,organization_member"),
            URLQueryItem(name: "sort", value: "updated"),
            URLQueryItem(name: "per_page", value: "100"),
            URLQueryItem(name: "page", value: String(page)),
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return nil }
        return rows.compactMap { $0["ssh_url"] as? String }
    }

    /// `gh auth token`, or nil when gh is absent or logged out.
    private static func ghToken() async -> String? {
        guard let executable = ghExecutable() else { return nil }
        return await Task.detached(priority: .utility) { () -> String? in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["auth", "token"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let token = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (token?.isEmpty == false) ? token : nil
        }.value
    }

    /// A GUI app inherits a minimal PATH, so `gh` is looked for where its
    /// installers actually put it rather than trusted to be on the path.
    private static func ghExecutable() -> String? {
        let candidates = [
            "/opt/homebrew/bin/gh",
            "/usr/local/bin/gh",
            (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/gh"),
            "/usr/bin/gh",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

enum RepositoryBranchLookup {
    struct Result: Equatable {
        let defaultBranch: String?
        let branches: [String]
    }

    enum LookupError: Error {
        case failed
        case timedOut
    }

    static func singleLine(_ raw: String) -> String {
        raw.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
    }

    /// Tab completion, shell-style: extend only as far as every candidate
    /// agrees.
    ///
    /// Completing to the first match would silently pick one of several
    /// equally valid branches, and picking the wrong branch is not a typo the
    /// person sees — it is a clone of the wrong code. Stopping at the common
    /// prefix leaves the choosing keystroke theirs.
    ///
    /// Prefix-matched (unlike the suggestion list, which is substring-matched)
    /// because that is what a completion key means everywhere else. Matching
    /// ignores case but the result keeps the branch's own spelling, so `MAIN`
    /// completes to `main`.
    static func completion(for rawQuery: String, in branches: [String]) -> String? {
        let query = singleLine(rawQuery)
        let candidates = branches.filter {
            $0.lowercased().hasPrefix(query.lowercased())
        }
        guard let first = candidates.first else { return nil }
        guard candidates.count > 1 else { return first == query ? nil : first }
        var shared = first
        for candidate in candidates.dropFirst() {
            shared = String(zip(shared, candidate).prefix { $0 == $1 }.map(\.0))
            if shared.isEmpty { return nil }
        }
        return shared.count > query.count ? shared : nil
    }

    /// Worth saying before the run rather than after: a name with no branch
    /// behind it fails inside `git clone`, several seconds in, as a message
    /// from git, long after the sheet has closed on it.
    enum Presence { case unknown, exists, missing }

    static func presence(of rawBranch: String, in branches: [String], loading: Bool) -> Presence {
        let branch = singleLine(rawBranch)
        // An empty field means "the default branch", which is always fine, and
        // an unlisted repository is a question this cannot answer.
        guard !branch.isEmpty, !loading, !branches.isEmpty else { return .unknown }
        return contains(branch, in: branches) ? .exists : .missing
    }

    /// Whether a branch this repository actually has was named.
    static func contains(_ rawBranch: String, in branches: [String]) -> Bool {
        let branch = singleLine(rawBranch)
        guard !branch.isEmpty else { return false }
        return branches.contains { $0.caseInsensitiveCompare(branch) == .orderedSame }
    }

    /// A branch equal to the query stays listed and sorts first. Hiding it
    /// while sibling substring matches remain visible reads as "no branch
    /// named this" — the opposite of the truth. Pinning it first also keeps
    /// it visible when more than `limit` branches match.
    static func matches(
        _ branches: [String],
        query rawQuery: String,
        limit: Int
    ) -> [String] {
        guard limit > 0 else { return [] }
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var matched = branches.filter { branch in
            query.isEmpty || branch.localizedCaseInsensitiveContains(query)
        }
        if let exact = matched.firstIndex(where: {
            $0.caseInsensitiveCompare(query) == .orderedSame
        }), exact != matched.startIndex {
            matched.insert(matched.remove(at: exact), at: 0)
        }
        return Array(matched.prefix(limit))
    }

    static func parse(_ output: String) -> Result {
        var defaultBranch: String?
        var branches = Set<String>()

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if line.hasPrefix("ref: refs/heads/"),
               line.hasSuffix("\tHEAD") {
                defaultBranch = String(
                    line
                        .dropFirst("ref: refs/heads/".count)
                        .dropLast("\tHEAD".count)
                )
                continue
            }
            guard let range = line.range(of: "\trefs/heads/") else { continue }
            let branch = String(line[range.upperBound...])
            if !branch.isEmpty {
                branches.insert(branch)
            }
        }

        let sorted = branches.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        let ordered: [String]
        if let defaultBranch,
           let index = sorted.firstIndex(of: defaultBranch) {
            var copy = sorted
            copy.remove(at: index)
            ordered = [defaultBranch] + copy
        } else {
            ordered = sorted
        }
        return Result(defaultBranch: defaultBranch, branches: ordered)
    }

    static func load(
        from repositoryURL: String,
        timeoutSeconds: TimeInterval = 15
    ) async throws -> Result {
        try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = [
                "ls-remote", "--symref", repositoryURL,
                "HEAD", "refs/heads/*"
            ]
            var environment = ProcessInfo.processInfo.environment
            environment["GIT_TERMINAL_PROMPT"] = "0"
            environment["GIT_SSH_COMMAND"] =
                "ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new"
            process.environment = environment

            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let outputRead = Task.detached(priority: .utility) {
                output.fileHandleForReading.readDataToEndOfFile()
            }

            let deadline = Date().addingTimeInterval(timeoutSeconds)
            while process.isRunning, Date() < deadline {
                // A cancelled task stops waiting; the process is terminated below.
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { break }
            }
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
                _ = await outputRead.value
                throw LookupError.timedOut
            }
            guard process.terminationStatus == 0 else {
                _ = await outputRead.value
                throw LookupError.failed
            }
            let data = await outputRead.value
            let result = parse(String(data: data, encoding: .utf8) ?? "")
            guard !result.branches.isEmpty else {
                throw LookupError.failed
            }
            return result
        }.value
    }
}

private struct TeamPresetManagerSheet: View {
    @ObservedObject var manager: TeamTemplateManager
    @Binding var selectedId: TemplateID?
    let onDeleteSelected: () -> Void
    @Environment(\.dismiss) private var dismiss

    private var smartTemplates: [TeamTemplate] {
        manager.templates.filter {
            if case .smart = $0.payload { return true }
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Team Presets")
                    .font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            List {
                ForEach(smartTemplates) { template in
                    TeamPresetManagementRow(
                        template: template,
                        isPinned: manager.pinnedId == template.id,
                        onRename: { name in
                            try? manager.renameCustom(id: template.id, name: name)
                        },
                        onTogglePin: {
                            if manager.pinnedId == template.id {
                                manager.unpin()
                            } else {
                                try? manager.pin(id: template.id)
                            }
                        },
                        onDelete: template.origin == .custom ? {
                            if selectedId == template.id {
                                selectedId = nil
                                onDeleteSelected()
                            }
                            try? manager.deleteCustom(id: template.id)
                        } : nil
                    )
                }
            }
            .frame(minHeight: 280)
        }
        .padding(20)
        .frame(width: 520, height: 380)
    }
}

private struct TeamPresetManagementRow: View {
    let template: TeamTemplate
    let isPinned: Bool
    let onRename: (String) -> Void
    let onTogglePin: () -> Void
    let onDelete: (() -> Void)?
    @State private var name: String
    @FocusState private var isNameFocused: Bool

    init(
        template: TeamTemplate,
        isPinned: Bool,
        onRename: @escaping (String) -> Void,
        onTogglePin: @escaping () -> Void,
        onDelete: (() -> Void)?
    ) {
        self.template = template
        self.isPinned = isPinned
        self.onRename = onRename
        self.onTogglePin = onTogglePin
        self.onDelete = onDelete
        _name = State(initialValue: template.name)
    }

    var body: some View {
        HStack(spacing: 8) {
            if template.origin == .custom {
                TextField("Preset name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($isNameFocused)
                    .onSubmit { commitRename() }
                    .onChange(of: isNameFocused) { _, focused in
                        if !focused { commitRename() }
                    }
            } else {
                Text(template.name)
                Text("Built-in")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(action: onTogglePin) {
                Image(systemName: isPinned ? "pin.fill" : "pin")
            }
            .buttonStyle(.borderless)
            if let onDelete {
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
            }
        }
        .onDisappear { commitRename() }
    }

    private func commitRename() {
        guard template.origin == .custom else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            name = template.name
            return
        }
        name = trimmed
        if trimmed != template.name {
            onRename(trimmed)
        }
    }
}

/// Making the project the sheet describes.
///
/// This lived inside the sidebar's Projects header, which owned the sheet.
/// The titlebar's + opens the same sheet, and it is on screen exactly when the
/// sidebar is not — so the sheet moved to the app and the work it does had to
/// come with it, as something neither presenter owns.
enum ProjectCreationFlow {
    /// A Create submission has exactly one successful meaning: this
    /// transaction installed a new Project. Existing Projects are represented
    /// by `CreationError.nameConflict` and can only be opened or repaired by
    /// the sheet's separate explicit actions.
    enum CreationResult: Equatable {
        case created(teamName: String, workspaceID: UUID)
    }

    /// Every machine selected in the form, prepared before launching anyone.
    struct PreparedCheckouts {
        var rows: [TeamAgentRow]
        /// Every (host, path) this run actually created, reported by the setup
        /// script itself. Delete Project may remove these and nothing else: a
        /// checkout the user already had at the same location is theirs even
        /// when its path differs from the source project's path.
        var createdPaths: Set<PeerProjectBootstrap.CreatedPath> = []
        /// The primary checkout on each peer, for a project whose agents get
        /// their own worktrees.
        var remotePrimaries: [(hostKey: String, path: String)] = []
        /// Primary checkout on this Mac, when either the source, leader or a
        /// member runs here. The local team engine builds its own worktrees
        /// from this root.
        var localProjectPath: String?
        /// The commit `localProjectPath` is on.
        var localProjectCommit: String?
        /// Primary checkout on the leader's machine. nil tells a local leader
        /// to use `localProjectPath`; a remote leader always receives a path.
        var leaderProjectPath: String?
        /// The commit every member starts from, for the local team engine's
        /// worktrees. nil when the project has no repository URL.
        var baseCommit: String?
        /// The commit the leader's checkout is on. nil when it has none.
        var leaderStartCommit: String?
        /// Checkout preparation succeeds before team installation. If the
        /// commit-time namespace gate then rejects the request, only this
        /// transaction's tagged checkouts may be compensated.
        var rollBackIfUnclaimed: (@MainActor () async -> Void)?
    }

    /// The leader's checkout holds work that moving it to origin would lose,
    /// and that a backup can save. The user decides which.
    struct LeaderWorkAtRisk: Equatable {
        var hostKey: String?
        var host: String
        var path: String
        var kinds: [PeerProjectBootstrap.WorkAtRisk]

        var reason: String {
            kinds.map(\.description).joined(separator: " and ")
        }
    }

    enum CreationError: LocalizedError {
        case leaderWorkAtRisk(LeaderWorkAtRisk)
        case teamCreationFailed(reason: String?)
        case nameConflict(TeamOrchestrator.ProjectNameConflict)
        case remoteHostUnavailable
        case remotePathMissing
        case remoteSetupFailed(host: String, detail: String)
        case leaderCommitUnknown
        case invalidRepositoryURL(String)
        /// An existing folder cannot be put on a second machine without a
        /// repository to reproduce it from. See
        /// `PeerProjectBootstrap.requiresRepositoryURL`.
        case repositoryURLRequired(host: String, sourceHost: String)
        /// The team exists and some of it came up, but not all. Thrown so the
        /// sheet stays on screen with the per-step detail rather than closing
        /// onto a project whose leader never arrived.
        case attachIncomplete(failures: [String])
        /// Nothing reported back within the budget. Distinct from a failure —
        /// the work may still be in flight on the peer, which is why the sheet
        /// offers to retry rather than only to clean up.
        case attachTimedOut(seconds: Int, pending: [String])
        /// Retry found the team from a previous attempt and could not get its
        /// leader up either. Distinct from the first failure: the checkouts are
        /// already there, so the next step is not to build them again.
        case leaderRepairFailed(detail: String?)
        /// The project is there and some of its members are not. Retry cannot
        /// put them back on its own: a failed agent's checkout is reclaimed
        /// when it fails, so re-attaching needs one made again — which is
        /// creation, not repair.
        case membersMissing(names: [String])

        var errorDescription: String? {
            switch self {
            case .teamCreationFailed(let reason):
                reason ?? "Could not create the project team."
            case .nameConflict(let conflict):
                ProjectCreationFlow.conflictDescription(conflict)
            case .remoteHostUnavailable:
                "The selected remote machine is unavailable."
            case .remotePathMissing:
                "Enter a folder on the remote machine."
            case .leaderWorkAtRisk(let work):
                "\(work.path) on \(work.host) has \(work.reason). Back it up, or start from the leader's current commit."
            case .leaderCommitUnknown:
                "The leader's checkout has no commit yet, so the other machines have nothing to start from. Commit and push there first."
            case .remoteSetupFailed(let host, let detail):
                "Could not prepare \(host): \(detail)"
            case .invalidRepositoryURL(let problem):
                problem
            case .repositoryURLRequired(let host, let sourceHost):
                """
                \(host) has no copy of this project and there is no Repository \
                URL to make one from. term-mesh will not start agents in a \
                folder it cannot verify is this project. Add the repository's \
                URL, or keep every agent on \(sourceHost).
                """
            case .attachIncomplete(let failures):
                failures.count == 1
                    ? failures[0]
                    : "\(failures.count) parts of the project did not start:\n"
                        + failures.map { "• \($0)" }.joined(separator: "\n")
            case .attachTimedOut(let seconds, let pending):
                "Nothing reported back within \(seconds)s. Still waiting on: "
                    + pending.joined(separator: ", ")
            case .membersMissing(let names):
                "This project is missing " + names.joined(separator: ", ")
                    + ". Discard and create it again to bring them back."
            case .leaderRepairFailed(let detail):
                detail.map { "Could not start the leader on retry: \($0)" }
                    ?? "Could not start the leader on retry."
            }
        }
    }

    static func projectIdentity(
        source: ProjectSource, leader: ProjectLeader
    ) -> TeamOrchestrator.ProjectCreationIdentity {
        TeamOrchestrator.ProjectCreationIdentity(
            // Project identity follows the source checkout, not where its
            // leader happens to run. A local source with a remote leader and a
            // remote source with a local leader are both common topologies.
            hostKey: source.hostKey,
            workingDirectory: source.projectPath
        )
    }

    static func conflictDescription(_ conflict: TeamOrchestrator.ProjectNameConflict) -> String {
        switch conflict {
        case .none:
            ""
        case .exactLive(let record):
            switch record.location {
            case .otherWindow:
                "This Project is open in another window. Choose Open Existing to switch to it."
            case .currentWindow:
                "This Project is already open in this window. Choose Open Existing to select it."
            case .detached:
                "This Project is running without a window. Choose Open Existing to restore it."
            case .remote(_, let hostName):
                "This Project is available on \(hostName). Open it explicitly instead of creating it."
            }
        case .exactDetached:
            "This Project is running without a window. Choose Open Existing to restore it."
        case .incomplete(let record):
            record.failureDescription ?? "This Project setup is incomplete. Resume or discard it explicitly."
        case .localNameCollision:
            "A different local Project already uses this name. Choose another Project name; the selected folder will not be created or renamed."
        case .remoteNameCollision(let record):
            if case let .remote(_, hostName) = record.location {
                if record.canRepairRemoteLeaderProcess {
                    "A Project with this name already exists on \(hostName), and its leader process has exited. Choose Repair collaboration to bring it back, or choose another Project name; the selected folder stays unchanged."
                } else if record.canOpenRemoteProject {
                    "A Project with this name already exists on \(hostName). Choose Open Existing, or choose another Project name; the selected folder stays unchanged."
                } else {
                    "A different Project on \(hostName) already uses this name. Choose another Project name; the selected folder will not be created or renamed."
                }
            } else {
                "A different Project on a connected machine already uses this name. Choose another Project name; the selected folder will not be created or renamed."
            }
        case .reservedByAnotherRequest:
            "Another window is creating this Project name. Wait for it to finish, then refresh."
        }
    }

    /// How long the sheet waits for every peer attach to report.
    ///
    /// Above the leader's own attach deadline so a leader that times out is
    /// reported as *that*, with its host and reason, instead of being swallowed
    /// by a shorter outer budget that can only say "nothing came back".
    static let attachBudgetSeconds = 180

    /// Who has an attach to wait on, and what to call them if they never report.
    static func remoteParticipantLabels(
        leaderEndpoint: LeaderEndpoint,
        rows: [TeamAgentRow]
    ) -> [(stepID: String, label: String)] {
        var participants: [(stepID: String, label: String)] = []
        if case .peer = leaderEndpoint {
            participants.append((stepID: ProjectBootStep.leaderID, label: "leader"))
        }
        for row in rows where row.hostKey != nil {
            participants.append((
                stepID: ProjectBootStep.agentID(rowID: row.id),
                label: row.preset.displayName
            ))
        }
        return participants
    }

    /// Wait to be told the attaches settled, or give up after `seconds`.
    ///
    /// `register` receives the "settled" closure to hold onto; calling it ends
    /// the wait. A flag decides which of the two arrivals wins, because a
    /// continuation resumed twice traps.
    ///
    /// Returns true when the budget ran out.
    @MainActor
    static func waitForSettle(
        seconds: Int,
        register: @MainActor (@escaping @MainActor () -> Void) -> Void
    ) async -> Bool {
        var finished = false
        return await withCheckedContinuation { continuation in
            register {
                guard !finished else { return }
                finished = true
                continuation.resume(returning: false)
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
                guard !finished else { return }
                finished = true
                continuation.resume(returning: true)
            }
        }
    }

    /// The directory to record as this team's `workingDirectory` — which,
    /// for a peer leader, is also what gets published in its durable project
    /// manifest. `localProjectPath` keeps its existing priority: whenever a
    /// local checkout exists (local or mixed placement), it is what the
    /// local team engine actually uses, and must keep winning. A
    /// fully-remote placement produces no local checkout (`localProjectPath`
    /// stays nil), so falling straight back to the caller's
    /// `requestedDirectory` used to record whatever `startCreation` passed
    /// as `directory` — this Mac's own home directory for any remote-host
    /// request (`NewProjectView.startCreation`), not the folder the user
    /// actually typed. The leader's own resolved path is correct whenever
    /// one exists, so it is the fallback before `requestedDirectory`.
    /// The outcome callback names an agent; the sheet's rows are keyed by the
    /// row's id, so this is the way back to the row the plan showed.
    nonisolated static func agentStepIDsByName(_ rows: [TeamAgentRow]) -> [String: String] {
        var ids: [String: String] = [:]
        for row in rows {
            ids[row.preset.name] = ProjectBootStep.agentID(rowID: row.id)
        }
        return ids
    }

    nonisolated static func resolvedTeamWorkingDirectory(
        leaderProjectPath: String?,
        localProjectPath: String?,
        requestedDirectory: String
    ) -> String {
        localProjectPath ?? leaderProjectPath ?? requestedDirectory
    }

    /// The whole of what "Create" means: the checkouts, the team, the board.
    @MainActor
    static func create(
        name: String,
        directory: String,
        rows: [TeamAgentRow],
        source: ProjectSource,
        leader: ProjectLeader,
        leaderPrimaryPolicy: PeerProjectBootstrap.PrimaryPolicy = .align,
        progress: @escaping @MainActor (ProjectCreationEvent) -> Void = { _ in },
        tabManager: TabManager
    ) async throws -> CreationResult {
        let orchestrator = TeamOrchestrator.shared
        let identity = projectIdentity(source: source, leader: leader)
        let preflight = orchestrator.projectNameConflict(
            name: name, identity: identity, currentTabManager: tabManager
        )
        guard case .none = preflight else {
            throw CreationError.nameConflict(preflight)
        }
        guard let reservation = orchestrator.beginProjectCreationReservation(name: name) else {
            throw CreationError.nameConflict(.reservedByAnotherRequest(name: name))
        }
        defer { _ = orchestrator.releaseProjectCreationReservation(reservation) }
        // The checkouts have to exist before anyone is sent to work in them:
        // an agent whose directory is not there starts in a shell that failed
        // to `cd` and looks attached while being nothing of the kind.
        let prepared = try await prepareCheckouts(
            name: name,
            rows: rows,
            source: source,
            leaderHostKey: leader.endpoint.hostKey,
            leaderPrimaryPolicy: leaderPrimaryPolicy,
            progress: progress
        )
        let leaderPath = prepared.leaderProjectPath
            ?? prepared.localProjectPath
            ?? directory
        progress(.started(leaderBootStep(leader: leader, path: leaderPath, status: .running)))
        for (index, row) in prepared.rows.enumerated() {
            let path = row.hostDirectory.isEmpty
                ? localAgentPath(isolate: source.isolateAgents, localPath: prepared.localProjectPath ?? directory)
                : row.hostDirectory
            progress(.started(agentBootStep(row: row, index: index, path: path, status: .running)))
        }
        await Task.yield()

        let stepIDsByAgentName = agentStepIDsByName(prepared.rows)
        let remoteParticipants = Self.remoteParticipantLabels(
            leaderEndpoint: leader.endpoint,
            rows: prepared.rows
        )

        var settleResume: (@MainActor () -> Void)?
        var hasSettled = false
        var failures: [String] = []
        var reported = Set<String>()

        let onAttach: (TeamOrchestrator.RemoteAttachOutcome) -> Void = { outcome in
            switch outcome {
            case .leaderAttached(let host):
                reported.insert(ProjectBootStep.leaderID)
                progress(.completed(
                    id: ProjectBootStep.leaderID,
                    detail: "\(leader.mode.capitalized) started on \(hostDisplayName(host))"
                ))
            case .leaderFailed(_, let message):
                reported.insert(ProjectBootStep.leaderID)
                failures.append(message)
                progress(.failed(id: ProjectBootStep.leaderID, message: message))
            case .agentAttached(let agentName, let host):
                guard let id = stepIDsByAgentName[agentName] else { break }
                reported.insert(id)
                progress(.completed(
                    id: id,
                    detail: "\(agentName) started on \(hostDisplayName(host))"
                ))
            case .agentFailed(let agentName, _, let message):
                failures.append(message)
                guard let id = stepIDsByAgentName[agentName] else { break }
                reported.insert(id)
                progress(.failed(id: id, message: message))
            case .settled:
                hasSettled = true
                settleResume?()
                settleResume = nil
            }
        }

        let teamWorkingDirectory = Self.resolvedTeamWorkingDirectory(
            leaderProjectPath: prepared.leaderProjectPath,
            localProjectPath: prepared.localProjectPath,
            requestedDirectory: directory
        )
        let localWorktrees = source.isolateAgents && prepared.rows.contains(where: { $0.hostKey == nil })
        // The sheet already shares a folder inside another repository; a
        // request that reaches here another way (a socket call) must not cut
        // the agents' worktrees from that outer repository. A failed lookup
        // goes on, as in the sheet: createTeam still refuses with a reason.
        if localWorktrees,
           let refusal = await RemoteDirectoryLookup.localGitFolderState(at: teamWorkingDirectory)?
               .localWorktreeRefusal(for: teamWorkingDirectory) {
            await prepared.rollBackIfUnclaimed?()
            progress(.failed(id: ProjectBootStep.leaderID, message: refusal))
            throw CreationError.teamCreationFailed(reason: refusal)
        }

        guard let createdTeam = orchestrator.createTeam(
            named: name,
            rows: prepared.rows,
            workingDirectory: teamWorkingDirectory,
            leaderMode: leader.mode,
            leaderModel: leader.model,
            leaderEffort: leader.effort,
            leaderEndpoint: leader.endpoint,
            leaderWorkingDirectory: prepared.leaderProjectPath,
            worktreeMode: localWorktrees ? "isolated" : "off",
            worktreeBaseCommit: prepared.baseCommit,
            workingDirectoryCommit: teamWorkingDirectory == prepared.localProjectPath
                ? prepared.localProjectCommit : nil,
            // Only for a roster with peer members: `worktreeMode` above is
            // about LOCAL git worktrees and reads "off" for a peer roster the
            // bootstrap fully isolated. An all-local team is already described
            // by that flag, including the "off" its members really are in, so
            // recording a second answer for it would only loosen the rule.
            checkoutMode: prepared.rows.contains(where: { $0.hostKey != nil })
                ? (source.isolateAgents ? "isolated" : "shared")
                : "unknown",
            delegationLevel: leader.delegationLevel,
            projectSource: source,
            createdPaths: prepared.createdPaths,
            remotePrimaries: prepared.remotePrimaries,
            onRemoteAttach: onAttach,
            projectCreationReservation: reservation,
            projectCreationIdentity: identity,
            tabManager: tabManager
        ) else {
            // Read before the await: another creation entering createTeam
            // meanwhile would replace it.
            let reason = orchestrator.lastTeamCreationFailure
            await prepared.rollBackIfUnclaimed?()
            let conflict = orchestrator.projectNameConflict(
                name: name, identity: identity, currentTabManager: tabManager
            )
            guard conflict != .none else {
                progress(.failed(id: ProjectBootStep.leaderID, message: reason ?? "Could not create the project team."))
                throw CreationError.teamCreationFailed(reason: reason)
            }
            let message = conflictDescription(conflict)
            progress(.failed(id: ProjectBootStep.leaderID, message: message))
            throw CreationError.nameConflict(conflict)
        }
        // Synchronous with createTeam, so no status read sees the team without it.
        if let leaderStartCommit = prepared.leaderStartCommit {
            orchestrator.recordLeaderStartCommit(leaderStartCommit, teamName: name)
        }
        guard orchestrator.commitProjectCreationReservation(reservation, teamName: name) else {
            // This cannot occur while the MainActor-held reservation is owned
            // by this transaction. Keep it typed rather than turning an
            // unexpected CAS violation into a silent success.
            throw CreationError.nameConflict(.reservedByAnotherRequest(name: name))
        }

        // Local participants are running the moment the team exists; only the
        // peer ones have an attach to wait on, and `settled` covers those.
        if !remoteParticipants.isEmpty && !hasSettled {
            let timedOut = await Self.waitForSettle(seconds: attachBudgetSeconds) { resume in
                if hasSettled {
                    resume()
                } else {
                    settleResume = resume
                }
            }
            if timedOut {
                let pending = remoteParticipants.filter { !reported.contains($0.stepID) }
                for participant in pending {
                    progress(.failed(
                        id: participant.stepID,
                        message: "did not report back within \(attachBudgetSeconds)s"
                    ))
                }
                throw CreationError.attachTimedOut(
                    seconds: attachBudgetSeconds,
                    pending: pending.map(\.label)
                )
            }
        }

        // Anything that never reported is running locally, so it is up.
        if !reported.contains(ProjectBootStep.leaderID) {
            progress(.completed(
                id: ProjectBootStep.leaderID,
                detail: "\(leader.mode.capitalized) launched on \(hostDisplayName(leader.endpoint.hostKey)) · \(leaderPath)"
            ))
        }
        for row in prepared.rows {
            let id = ProjectBootStep.agentID(rowID: row.id)
            guard !reported.contains(id) else { continue }
            progress(.completed(
                id: id,
                detail: "\(row.preset.displayName) launch requested on \(hostDisplayName(row.hostKey))"
            ))
        }

        // The team is real either way — the sheet stays up so the failure can
        // be read and acted on, rather than closing onto a half-started project.
        guard failures.isEmpty else {
            throw CreationError.attachIncomplete(failures: failures)
        }
        // A project with agents in it is what the board is for, so making one
        // puts it up.
        ReviewBoardSettings.setVisible(true)
        return .created(teamName: createdTeam.id, workspaceID: createdTeam.workspaceId)
    }

    /// A machine this transaction has already finished with, and what it would
    /// take to undo it.
    ///
    /// The ssh coordinates are captured here rather than looked up again at
    /// rollback time: the host list can change while a creation is in flight,
    /// and an undo has to reach the machine the work was actually done on.
    struct CompletedPlacement {
        var hostKey: String?
        var sshTarget: String?
        var port: Int?
        var identityFile: String?
        var environment: [String: String]
        var plan: PeerProjectBootstrap.Plan
    }

    /// Undo the placements that succeeded, newest first.
    ///
    /// Returns whether every one of them was reclaimed. Best effort by design:
    /// the usual reason a placement failed is that a machine went away, and the
    /// machines before it may have gone with it — so a rollback that cannot
    /// reach a host says so instead of failing the failure.
    @MainActor
    private static func rollBack(
        _ completed: [CompletedPlacement],
        instanceTag: String,
        progress: @escaping @MainActor (ProjectCreationEvent) -> Void
    ) async -> Bool {
        let undoable = completed.filter {
            PeerProjectBootstrap.cleanupScript(for: $0.plan, instanceTag: instanceTag) != nil
        }
        guard !undoable.isEmpty else { return true }
        let stepID = "rollback:\(instanceTag)"
        progress(.started(ProjectBootStep(
            id: stepID,
            order: 9_000,
            title: "Undo prepared checkouts",
            detail: "\(undoable.count) machine(s)",
            command: nil,
            status: .running
        )))
        var stranded: [String] = []
        for placement in undoable.reversed() {
            let reclaimed: Bool
            if let sshTarget = placement.sshTarget {
                reclaimed = await PeerProjectBootstrap.cleanup(
                    sshTarget: sshTarget,
                    port: placement.port,
                    identityFile: placement.identityFile,
                    plan: placement.plan,
                    instanceTag: instanceTag,
                    environment: placement.environment
                )
            } else {
                reclaimed = await PeerProjectBootstrap.cleanupLocal(
                    plan: placement.plan,
                    instanceTag: instanceTag
                )
            }
            if !reclaimed {
                let host = hostDisplayName(placement.hostKey)
                stranded.append(host)
                RemoteWorkLog.info(
                    "Could not undo the prepared checkouts on \(host); "
                        + "a retry will reuse them (\(instanceTag))."
                )
            }
        }
        guard stranded.isEmpty else {
            progress(.failed(
                id: stepID,
                message: "Left in place on \(stranded.joined(separator: ", ")) — "
                    + "creating this project again will reuse them."
            ))
            return false
        }
        progress(.completed(id: stepID, detail: "\(undoable.count) machine(s) reclaimed"))
        return true
    }

    /// Prepare every machine selected in the form before launching anyone.
    ///
    /// Remote members receive the concrete worktree path made for them.
    /// Local members stay host=nil and let the existing local team engine
    /// create its worktrees from `localProjectPath`, avoiding a second,
    /// competing local worktree implementation.
    @MainActor
    static func prepareCheckouts(
        name: String,
        rows: [TeamAgentRow],
        source: ProjectSource,
        leaderHostKey: String?,
        leaderPrimaryPolicy: PeerProjectBootstrap.PrimaryPolicy = .align,
        progress: @escaping @MainActor (ProjectCreationEvent) -> Void = { _ in }
    ) async throws -> PreparedCheckouts {
        let placements = try checkoutPlacements(
            source: source, rows: rows, leaderHostKey: leaderHostKey
        )

        var prepared = rows
        // Filled from each setup script's own report, never inferred from the
        // paths: only what this run created may be deleted later.
        var createdPaths: Set<PeerProjectBootstrap.CreatedPath> = []
        var remotePrimaries: [(hostKey: String, path: String)] = []
        var localProjectPath: String?
        var localProjectCommit: String?
        var leaderProjectPath: String?
        let gitURL = source.gitURL.trimmingCharacters(in: .whitespacesAndNewlines)
        // Defense for paths that did not come through the form's own check.
        if let problem = PeerProjectBootstrap.repositoryURLProblem(gitURL) {
            throw CreationError.invalidRepositoryURL(problem)
        }
        // One name for every copy. Each placement's directory is the host's own
        // convention — deriving the id from it would give the same project a
        // different mem-mesh identity on each machine.
        let memMeshProjectID = PeerProjectBootstrap.memMeshProjectID(for: name)
        // Nothing is created until every placement is known to be preparable.
        // A machine that cannot be given the project at all is a form mistake,
        // and finding it after two hosts are already set up means undoing them.
        for placement in placements where PeerProjectBootstrap.requiresRepositoryURL(
            placement: placement, sourceKind: source.kind, gitURL: gitURL
        ) {
            throw CreationError.repositoryURLRequired(
                host: hostDisplayName(placement.hostKey),
                sourceHost: hostDisplayName(source.hostKey)
            )
        }

        // One tag for the whole transaction, and the same one for every retry
        // of it: minting a fresh tag per attempt named a new set of checkouts
        // each time while the previous set stayed on disk. Cleared once the
        // creation succeeds, so a later re-creation of the same project never
        // adopts this run's leftovers.
        let transactionKey = PeerProjectBootstrap.transactionKey(
            name: name, sourcePath: source.projectPath
        )
        let instanceTag = PeerProjectBootstrap.instanceTag(forTransaction: transactionKey)

        // What each finished placement would take to undo, in the order it was
        // done. A placement's own script rolls back the step that failed; this
        // is for the ones that already succeeded when a later machine fails.
        var completed: [CompletedPlacement] = []
        // Reported by the leader's placement, which `checkoutPlacements` puts
        // first, and handed to every placement after it.
        var baseCommit: String?
        var leaderStartCommit: String?

        do {
            for (placementIndex, placement) in placements.enumerated() {
                let placedRows = placement.agentIndices.map { rows[$0] }
                let plan = checkoutPlan(
                    placement: placement, rows: rows, source: source, instanceTag: instanceTag
                )
                let kind = checkoutKind(placement: placement, source: source, gitURL: gitURL)
                let checkoutStep = checkoutBootStep(
                    order: placementIndex, placement: placement, plan: plan,
                    kind: kind, gitURL: gitURL, gitBranch: source.gitBranch, status: .running
                )
                let stepID = checkoutStep.id
                progress(.started(checkoutStep))

                let aligns = placement.includesLeader && source.kind == .clone && !gitURL.isEmpty
                let primaryPolicy = aligns ? leaderPrimaryPolicy : .keep
                if !placement.includesLeader, !gitURL.isEmpty, baseCommit == nil {
                    let failure = CreationError.leaderCommitUnknown
                    progress(.failed(id: stepID, message: failure.localizedDescription))
                    throw failure
                }
                let outcome: PeerProjectBootstrap.Outcome
                func throwIfDecidable(_ error: Error) throws {
                    let kinds = PeerProjectBootstrap.workAtRisk(in: error)
                    guard !kinds.isEmpty else { return }
                    let failure = CreationError.leaderWorkAtRisk(LeaderWorkAtRisk(
                        hostKey: placement.hostKey, host: hostDisplayName(placement.hostKey),
                        path: plan.primaryPath, kinds: kinds
                    ))
                    progress(.failed(id: stepID, message: failure.localizedDescription))
                    throw failure
                }

                if let hostKey = placement.hostKey {
                    guard let host = RemoteHostStore.shared.sortedHosts.first(where: { $0.id == hostKey }),
                          host.isLaunchable,
                          let sshTarget = host.sshTarget, !sshTarget.isEmpty
                    else {
                        throw CreationError.remoteHostUnavailable
                    }
                    do {
                        outcome = try await PeerProjectBootstrap.run(
                            sshTarget: sshTarget,
                            port: host.sshPort,
                            identityFile: host.identityFile,
                            plan: plan,
                            gitURL: gitURL.isEmpty ? nil : gitURL,
                            gitBranch: source.gitBranch,
                            sourceKind: kind,
                            baseCommit: baseCommit,
                            primaryPolicy: primaryPolicy,
                            memMeshProjectID: memMeshProjectID,
                            environment: PeerHostEnvironment.stored(forHostKey: hostKey)
                        )
                    } catch {
                        try throwIfDecidable(error)
                        let detail = PeerProjectBootstrap.remoteFailureDescription(
                            error,
                            gitURL: gitURL.isEmpty ? nil : gitURL
                        )
                        RemoteWorkLog.info(
                            "Could not prepare \(name) on \(host.displayName): \(detail)"
                        )
                        progress(.failed(id: stepID, message: detail))
                        throw CreationError.remoteSetupFailed(
                            host: host.displayName,
                            detail: detail
                        )
                    }
                    // Agent worktrees carry this transaction's instance tag, so
                    // no earlier run and no user can have written them.
                    createdPaths.formUnion(PeerProjectBootstrap.createdPaths(
                        hostKey: hostKey, plan: plan, primaryOwned: outcome.primaryOwned
                    ))
                    if source.isolateAgents {
                        remotePrimaries.append((hostKey: hostKey, path: plan.primaryPath))
                    }
                    completed.append(CompletedPlacement(
                        hostKey: hostKey,
                        sshTarget: sshTarget,
                        port: host.sshPort,
                        identityFile: host.identityFile,
                        environment: PeerHostEnvironment.stored(forHostKey: hostKey),
                        plan: plan
                    ))
                    for (offset, rowIndex) in placement.agentIndices.enumerated()
                        where offset < plan.agentCheckouts.count {
                        prepared[rowIndex].hostKey = hostKey
                        prepared[rowIndex].hostDirectory = plan.agentCheckouts[offset].path
                        prepared[rowIndex].hostBranch = plan.agentCheckouts[offset].branch
                        prepared[rowIndex].hostStartCommit = outcome
                            .checkoutCommits[plan.agentCheckouts[offset].path]
                    }
                    RemoteProjectPaths.shared.remember(
                        host: hostKey,
                        localRoot: source.projectPath,
                        path: plan.primaryPath
                    )
                } else {
                    // Local team creation owns local member worktrees. This step
                    // prepares only their shared primary checkout, which is
                    // also where an agent without a worktree of its own works.
                    let primaryOnly = PeerProjectBootstrap.Plan(
                        primaryPath: plan.primaryPath,
                        agentCheckouts: plan.agentCheckouts.filter { $0.path == plan.primaryPath }
                    )
                    do {
                        outcome = try await PeerProjectBootstrap.runLocal(
                            plan: primaryOnly,
                            gitURL: gitURL.isEmpty ? nil : gitURL,
                            gitBranch: source.gitBranch,
                            sourceKind: kind,
                            baseCommit: baseCommit,
                            primaryPolicy: primaryPolicy,
                            memMeshProjectID: memMeshProjectID
                        )
                    } catch {
                        try throwIfDecidable(error)
                        progress(.failed(id: stepID, message: error.localizedDescription))
                        throw error
                    }
                    if outcome.primaryOwned {
                        createdPaths.insert(.init(hostKey: nil, path: plan.primaryPath))
                    }
                    completed.append(CompletedPlacement(
                        hostKey: nil,
                        sshTarget: nil,
                        port: nil,
                        identityFile: nil,
                        environment: [:],
                        plan: plan
                    ))
                    localProjectPath = plan.primaryPath
                    localProjectCommit = outcome.checkoutCommits[plan.primaryPath]
                }

                var detail = "\(hostDisplayName(placement.hostKey)) · \(plan.primaryPath)"
                if let backup = outcome.backupSummary {
                    detail += " · \(backup)"
                    RemoteWorkLog.info(
                        "\(backup) in \(plan.primaryPath) on \(hostDisplayName(placement.hostKey))"
                    )
                }
                if let kept = outcome.keptChangesSummary {
                    detail += " · \(kept)"
                    RemoteWorkLog.info(
                        "\(kept): \(plan.primaryPath) on \(hostDisplayName(placement.hostKey))"
                    )
                }
                progress(.completed(id: stepID, detail: detail))

                if placement.includesLeader {
                    leaderStartCommit = outcome.checkoutCommits[plan.primaryPath]
                    baseCommit = outcome.baseCommit
                    leaderProjectPath = placement.hostKey == nil ? nil : plan.primaryPath
                }
            }
        } catch {
            // Reverse order, so a machine is only undone after everything set
            // up after it has been. Whether it succeeded decides the tag: a
            // transaction reclaimed in full is over, and one that could not
            // reach a host keeps its tag so the retry resumes those same
            // checkouts instead of naming another set beside them.
            let reclaimed = await rollBack(
                completed,
                instanceTag: instanceTag,
                progress: progress
            )
            if reclaimed {
                PeerProjectBootstrap.finishTransaction(transactionKey)
            }
            throw error
        }

        PeerProjectBootstrap.finishTransaction(transactionKey)
        let completedPlacements = completed
        return PreparedCheckouts(
            rows: prepared,
            createdPaths: createdPaths,
            remotePrimaries: remotePrimaries,
            localProjectPath: localProjectPath,
            localProjectCommit: localProjectCommit,
            leaderProjectPath: leaderProjectPath,
            baseCommit: baseCommit,
            leaderStartCommit: leaderStartCommit,
            rollBackIfUnclaimed: {
                let reclaimed = await rollBack(
                    completedPlacements, instanceTag: instanceTag, progress: progress
                )
                if reclaimed {
                    PeerProjectBootstrap.finishTransaction(transactionKey)
                }
            }
        )
    }

    static func launchCommandPreview(
        cli: String,
        model: String,
        directory: String
    ) -> String {
        let cd = directory.hasPrefix("Git worktree")
            ? "cd <agent-worktree>"
            : "cd \(shellDisplayQuote(directory))"
        let executable = cli == "repl" ? "term-mesh leader" : cli
        let modelArgument = model.isEmpty || cli == "repl"
            ? ""
            : " --model \(shellDisplayQuote(model))"
        return "\(cd) && \(executable)\(modelArgument)"
    }

    private static func checkoutStepID(hostKey: String?, path: String) -> String {
        "checkout:\(hostKey ?? "local"):\(path)"
    }

    /// A run's steps before it starts, as `create` will report them.
    struct PlannedRun: Equatable {
        var steps: [ProjectBootStep]
        /// The checkout made from the form's own folder.
        var sourceCheckoutStepID: String?
        /// Each machine's checkout step, keyed by host (nil is this Mac).
        var checkoutStepIDsByHost: [String?: String]
    }

    /// What Create will do, step by step, before it does it: the same ids,
    /// order and titles `create` reports, so the Review list becomes the
    /// progress list with no row left pending. Reads only; nothing is
    /// reserved or written.
    @MainActor
    static func plannedRun(
        directory: String,
        rows: [TeamAgentRow],
        source: ProjectSource,
        leader: ProjectLeader
    ) throws -> PlannedRun {
        let placements = try checkoutPlacements(
            source: source, rows: rows, leaderHostKey: leader.endpoint.hostKey
        )
        let gitURL = source.gitURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var run = PlannedRun(steps: [], sourceCheckoutStepID: nil, checkoutStepIDsByHost: [:])
        var leaderPath: String?
        var localPath: String?
        var remoteAgentPaths: [Int: String] = [:]
        for (index, placement) in placements.enumerated() {
            // The run tags agent worktrees per attempt; the checkout itself,
            // and so the step id, does not depend on the tag.
            let plan = checkoutPlan(placement: placement, rows: rows, source: source, instanceTag: nil)
            let step = checkoutBootStep(
                order: index, placement: placement, plan: plan,
                kind: checkoutKind(placement: placement, source: source, gitURL: gitURL),
                gitURL: gitURL, gitBranch: source.gitBranch, status: .pending
            )
            run.steps.append(step)
            if placement.isSource { run.sourceCheckoutStepID = step.id }
            run.checkoutStepIDsByHost[placement.hostKey] = step.id
            if placement.includesLeader { leaderPath = plan.primaryPath }
            if placement.hostKey == nil {
                localPath = plan.primaryPath
            } else {
                for (offset, rowIndex) in placement.agentIndices.enumerated()
                where offset < plan.agentCheckouts.count {
                    remoteAgentPaths[rowIndex] = plan.agentCheckouts[offset].path
                }
            }
        }
        run.steps.append(leaderBootStep(
            leader: leader, path: leaderPath ?? localPath ?? directory, status: .pending
        ))
        for (index, row) in rows.enumerated() {
            let path = remoteAgentPaths[index]
                ?? localAgentPath(isolate: source.isolateAgents, localPath: localPath ?? directory)
            run.steps.append(agentBootStep(row: row, index: index, path: path, status: .pending))
        }
        return run
    }

    @MainActor
    private static func checkoutPlacements(
        source: ProjectSource,
        rows: [TeamAgentRow],
        leaderHostKey: String?
    ) throws -> [PeerProjectBootstrap.Placement] {
        let placements = try PeerProjectBootstrap.placements(
            source: source,
            rows: rows,
            leaderHostKey: leaderHostKey,
            localProjectsRoot: ProjectLocationSettings.expandedLocalProjectsRoot()
        ) { hostKey in
            PeerHostProfileStore.shared.profiles
                .first(where: { $0.stableKey == hostKey })?
                .predictedProjectPath(
                    forProjectNamed: URL(fileURLWithPath: source.projectPath).lastPathComponent
                )
                ?? RemoteProjectPaths.shared.path(
                    host: hostKey, localRoot: source.projectPath
                )
        }
        // The leader's placement decides the commit the others start from.
        return placements.filter(\.includesLeader) + placements.filter { !$0.includesLeader }
    }

    private static func checkoutPlan(
        placement: PeerProjectBootstrap.Placement,
        rows: [TeamAgentRow],
        source: ProjectSource,
        instanceTag: String?
    ) -> PeerProjectBootstrap.Plan {
        PeerProjectBootstrap.plan(
            projectRoot: (placement.projectPath as NSString).deletingLastPathComponent,
            projectName: (placement.projectPath as NSString).lastPathComponent,
            agents: placement.agentIndices.map { rows[$0].preset.name },
            isolateAgents: source.isolateAgents,
            instanceTag: instanceTag
        )
    }

    private static func checkoutKind(
        placement: PeerProjectBootstrap.Placement,
        source: ProjectSource,
        gitURL: String
    ) -> ProjectSourceKind {
        placement.isSource ? source.kind : (gitURL.isEmpty ? source.kind : .clone)
    }

    @MainActor
    private static func checkoutBootStep(
        order: Int,
        placement: PeerProjectBootstrap.Placement,
        plan: PeerProjectBootstrap.Plan,
        kind: ProjectSourceKind,
        gitURL: String,
        gitBranch: String?,
        status: ProjectBootStep.Status
    ) -> ProjectBootStep {
        ProjectBootStep(
            id: checkoutStepID(hostKey: placement.hostKey, path: plan.primaryPath),
            order: order,
            title: checkoutTitle(kind: kind),
            detail: "\(hostDisplayName(placement.hostKey)) · \(plan.primaryPath)",
            command: checkoutCommandPreview(
                plan: plan,
                gitURL: gitURL.isEmpty ? nil : gitURL,
                gitBranch: gitBranch,
                sourceKind: kind,
                alignsPrimary: placement.includesLeader && kind == .clone
            ),
            status: status
        )
    }

    @MainActor
    private static func leaderBootStep(
        leader: ProjectLeader,
        path: String,
        status: ProjectBootStep.Status
    ) -> ProjectBootStep {
        let model = leader.mode == "repl"
            ? ""
            : " · \(AgentRolePreset.modelDisplayLabel(leader.model, for: leader.mode))"
        return ProjectBootStep(
            id: ProjectBootStep.leaderID,
            order: 1_000,
            title: "Start leader",
            detail: "\(leader.mode.capitalized)\(model) · \(hostDisplayName(leader.endpoint.hostKey)) · \(path)",
            command: launchCommandPreview(cli: leader.mode, model: leader.model, directory: path),
            status: status
        )
    }

    @MainActor
    private static func agentBootStep(
        row: TeamAgentRow,
        index: Int,
        path: String,
        status: ProjectBootStep.Status
    ) -> ProjectBootStep {
        let cli = row.preset.cli.isEmpty ? "claude" : row.preset.cli
        return ProjectBootStep(
            id: ProjectBootStep.agentID(rowID: row.id),
            order: 2_000 + index,
            title: "Start \(row.preset.displayName)",
            detail: "\(cli.capitalized) · \(AgentRolePreset.modelDisplayLabel(row.preset.model, for: cli)) · \(hostDisplayName(row.hostKey)) · \(path)",
            command: launchCommandPreview(cli: cli, model: row.preset.model, directory: path),
            status: status
        )
    }

    private static func localAgentPath(isolate: Bool, localPath: String) -> String {
        isolate ? "Git worktree from \(localPath)" : localPath
    }

    private static func checkoutTitle(kind: ProjectSourceKind) -> String {
        switch kind {
        case .clone: "Clone repository"
        case .existingFolder: "Verify project checkout"
        case .empty: "Create Git project"
        }
    }

    private static func checkoutCommandPreview(
        plan: PeerProjectBootstrap.Plan,
        gitURL: String?,
        gitBranch: String?,
        sourceKind: ProjectSourceKind,
        alignsPrimary: Bool
    ) -> String {
        let primary = shellDisplayQuote(plan.primaryPath)
        let base: String
        if let gitURL, !gitURL.isEmpty {
            let branch = gitBranch?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let branchArgument = branch.isEmpty
                ? ""
                : " --branch \(shellDisplayQuote(branch))"
            base = "git clone\(branchArgument) \(shellDisplayQuote(sanitizedRepositoryURL(gitURL))) \(primary)"
                + (alignsPrimary
                    ? " || git -C \(primary) pull --ff-only origin\(branch.isEmpty ? "" : " " + shellDisplayQuote(branch))"
                    : "")
        } else {
            switch sourceKind {
            case .clone:
                base = "git clone <repository> \(primary)"
            case .existingFolder:
                base = "test -d \(primary)"
            case .empty:
                base = "mkdir -p \(primary) && git -C \(primary) init"
            }
        }
        guard plan.agentCheckouts.contains(where: { $0.path != plan.primaryPath }) else {
            return base
        }
        return "\(base) && git -C \(primary) worktree add …"
    }

    static func sanitizedRepositoryURL(_ raw: String) -> String {
        guard var components = URLComponents(string: raw),
              components.scheme != nil else { return raw }
        components.user = nil
        components.password = nil
        return components.string ?? raw
    }

    /// Quote a value for a command line the reader may paste into a shell.
    ///
    /// Whitespace is not the only thing that needs quoting: a model alias like
    /// `opus[1m]` is a glob pattern, and zsh fails the whole line with "no
    /// matches found" rather than passing it through. Anything outside the
    /// characters that are safe bare gets quoted.
    private static func shellDisplayQuote(_ value: String) -> String {
        // Quoting the whole value disables tilde expansion (`'~/repo'` is a
        // literal directory named `~`). Keep only the expansion prefix bare
        // and quote the remainder when it contains shell metacharacters.
        if value == "~" { return value }
        if value.hasPrefix("~/") {
            let remainder = String(value.dropFirst(2))
            return remainder.isEmpty ? "~/" : "~/" + shellDisplayQuote(remainder)
        }
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-+=/:@,"))
        let needsQuote = value.isEmpty || value.unicodeScalars.contains { !safe.contains($0) }
        guard needsQuote else { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    @MainActor
    private static func hostDisplayName(_ hostKey: String?) -> String {
        guard let hostKey else { return "This Mac" }
        return RemoteHostStore.shared.sortedHosts
            .first(where: { $0.id == hostKey })?
            .displayName ?? hostKey
    }
}
