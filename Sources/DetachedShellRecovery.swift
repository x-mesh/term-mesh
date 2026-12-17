import AppKit
import Bonsplit
import Foundation
import SwiftUI

/// Shells this Mac's daemon still runs that no pane shows, grouped the way
/// they are offered back: the workspace a saved team switch says they were
/// in, the project an agent in them works on, or one group of idle shells.
///
/// They appear when a layout is lost while the daemon keeps every shell: a
/// session file that left a workspace out, a window closed during a crash.
struct DetachedShellGroup: Identifiable, Equatable {
    enum Kind: Hashable {
        /// The shells a saved team switch names for this workspace.
        case workspace(UUID)
        /// Busy shells whose working directory belongs to one project.
        case project(String)
        /// Shells at a prompt that no team switch names.
        case idle
    }

    let kind: Kind
    let title: String
    let directory: String
    let shells: [TermMeshDaemon.UserShell]

    var id: String {
        switch kind {
        case .workspace(let id): return "workspace:\(id.uuidString)"
        case .project(let root): return "project:\(root)"
        case .idle: return "idle"
        }
    }

    /// The workspace id to restore under, so the team switch saved for it can
    /// re-form the team.
    var restoreWorkspaceID: UUID? {
        if case .workspace(let id) = kind { return id }
        return nil
    }

    var hasBusyShell: Bool { shells.contains(where: \.foregroundBusy) }
}

enum DetachedShellRecovery {
    static let idleTitle = "Idle shells"

    /// Group `shells` for the recovery list. `teamKeys` maps a saved team
    /// switch's workspace to the runner keys it names; `projectRoot` turns a
    /// working directory into the root of the project it is in.
    static func groups(
        _ shells: [TermMeshDaemon.UserShell],
        teamKeys: [UUID: [String]],
        projectRoot: (String) -> String,
        homeDirectory: String,
        idleTitle: String = DetachedShellRecovery.idleTitle
    ) -> [DetachedShellGroup] {
        var workspaceOfKey: [String: UUID] = [:]
        for (workspaceID, keys) in teamKeys {
            for key in keys { workspaceOfKey[key] = workspaceID }
        }
        var order: [DetachedShellGroup.Kind] = []
        var members: [DetachedShellGroup.Kind: [TermMeshDaemon.UserShell]] = [:]
        for shell in shells {
            let kind: DetachedShellGroup.Kind
            if let workspaceID = workspaceOfKey[shell.key] {
                kind = .workspace(workspaceID)
            } else if shell.foregroundBusy {
                kind = .project(projectRoot(shell.cwd.isEmpty ? homeDirectory : shell.cwd))
            } else {
                kind = .idle
            }
            if members[kind] == nil { order.append(kind) }
            members[kind, default: []].append(shell)
        }
        let groups = order.map { kind -> DetachedShellGroup in
            let shells = members[kind] ?? []
            let directory: String
            switch kind {
            case .project(let root):
                directory = root
            case .workspace, .idle:
                let busy = shells.first(where: \.foregroundBusy) ?? shells.first
                directory = busy.map { projectRoot($0.cwd.isEmpty ? homeDirectory : $0.cwd) } ?? homeDirectory
            }
            let title = kind == .idle
                ? idleTitle
                : projectName(directory, homeDirectory: homeDirectory)
            return DetachedShellGroup(kind: kind, title: title, directory: directory, shells: shells)
        }
        // Shells with something running come first: those are what a lost
        // layout costs. Idle prompts go last, in one group.
        return groups.sorted { lhs, rhs in
            if (lhs.kind == .idle) != (rhs.kind == .idle) { return rhs.kind == .idle }
            if lhs.hasBusyShell != rhs.hasBusyShell { return lhs.hasBusyShell }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    /// What choosing `key` in `group` restores: an idle shell alone, since
    /// the idle group can hold every forgotten prompt; any other shell with
    /// the rest of its group, which is how it was used.
    static func restoreTarget(key: String, in group: DetachedShellGroup, homeDirectory: String) -> DetachedShellGroup? {
        guard group.kind == .idle else { return group }
        guard let shell = group.shells.first(where: { $0.key == key }) else { return nil }
        let directory = shell.cwd.isEmpty ? homeDirectory : shell.cwd
        return DetachedShellGroup(
            kind: .project(directory),
            title: projectName(directory, homeDirectory: homeDirectory),
            directory: directory,
            shells: [shell]
        )
    }

    static func projectName(_ directory: String, homeDirectory: String) -> String {
        if directory == homeDirectory || directory.isEmpty { return "~" }
        return (directory as NSString).lastPathComponent
    }

    /// The screens of `keys`, one request per shell. An empty `keys` filter
    /// tells the daemons apart first: one that knows the filter answers with
    /// no shells, an older one sends every screen or fails over the response
    /// cap, and that single answer is all it gets asked.
    static func screens(
        of keys: [String],
        read: ([String]) -> [String: String]?
    ) -> [String: String] {
        guard !keys.isEmpty, let probe = read([]) else { return [:] }
        guard probe.isEmpty else { return probe.filter { keys.contains($0.key) } }
        var screens: [String: String] = [:]
        for key in keys {
            if let text = read([key])?[key] { screens[key] = text }
        }
        return screens
    }

    /// The nearest directory at or above `directory` that holds `.git`, or
    /// `directory` itself when there is none.
    static func gitRoot(of directory: String, fileExists: (String) -> Bool = {
        FileManager.default.fileExists(atPath: $0)
    }) -> String {
        var current = (directory as NSString).standardizingPath
        while !current.isEmpty, current != "/" {
            if fileExists((current as NSString).appendingPathComponent(".git")) { return current }
            current = (current as NSString).deletingLastPathComponent
        }
        return directory
    }

    /// The runner keys each saved team switch names, by workspace.
    static func teamKeys(_ records: [UUID: WorkspaceTeamSwitchRecord]) -> [UUID: [String]] {
        records.mapValues { record in
            ([record.leaderRunnerKey] + record.members.map(\.runnerKey)).compactMap { $0 }
        }
    }

    /// A split tree with one pane per shell, halved alternately across and
    /// down, and the shell each pane's tab shows.
    @MainActor
    static func layout(
        _ shells: [TermMeshDaemon.UserShell],
        homeDirectory: String,
        makeID: () -> String = { UUID().uuidString }
    ) -> (tree: ExternalTreeNode, specs: [String: PeerRunnerSurfaceSpec])? {
        guard !shells.isEmpty else { return nil }
        var specs: [String: PeerRunnerSurfaceSpec] = [:]
        let leaves: [ExternalTreeNode] = shells.map { shell in
            let tabID = makeID()
            var spec = DaemonOwnedPanes.newSurfaceSpec(startingIn: shell.cwd.isEmpty ? homeDirectory : shell.cwd)
            spec.key = shell.key
            specs[tabID] = spec
            return .pane(ExternalPaneNode(
                id: makeID(),
                frame: PixelRect(x: 0, y: 0, width: 1, height: 1),
                tabs: [ExternalTab(id: tabID, title: shell.foreground ?? "Terminal")],
                selectedTabId: tabID
            ))
        }
        let tree = halved(leaves[...], sideBySide: true) { sideBySide, position, first, second in
            .split(ExternalSplitNode(
                id: makeID(),
                orientation: sideBySide ? "horizontal" : "vertical",
                dividerPosition: position,
                first: first,
                second: second
            ))
        }
        return (tree, specs)
    }

    /// Split `nodes` in half, alternately across and down, until each part is
    /// one node: the grid a restored group is laid out in.
    static func halved<Node>(
        _ nodes: ArraySlice<Node>,
        sideBySide: Bool,
        split: (Bool, Double, Node, Node) -> Node
    ) -> Node {
        if nodes.count == 1, let only = nodes.first { return only }
        let middle = nodes.startIndex + nodes.count / 2
        return split(
            sideBySide,
            Double(nodes.count / 2) / Double(nodes.count),
            halved(nodes[nodes.startIndex..<middle], sideBySide: !sideBySide, split: split),
            halved(nodes[middle..<nodes.endIndex], sideBySide: !sideBySide, split: split)
        )
    }

    /// Restore `group` as a workspace of `tabManager`, then let a saved team
    /// switch for it re-form. Acts on the shells still detached now, not on
    /// the list shown: a pane may have taken one since, and two panes on one
    /// shell end it when either closes.
    @MainActor
    static func restore(_ group: DetachedShellGroup, in tabManager: TabManager) {
        Task { @MainActor in
            let shells = await stillDetached(group.shells)
            let home = NSHomeDirectory()
            guard let layout = layout(shells, homeDirectory: home) else {
                NSSound.beep()
                await DetachedShellStore.shared.refresh()
                return
            }
            tabManager.restoreDetachedWorkspace(
                id: group.restoreWorkspaceID,
                title: group.title,
                directory: group.directory,
                tree: layout.tree,
                specs: layout.specs
            )
            DetachedShellStore.shared.forget(keys: group.shells.map(\.key))
            if group.restoreWorkspaceID != nil {
                TeamOrchestrator.shared.restoreWorkspaceTeamSwitches()
            }
        }
    }

    /// Show `shell` in a new tab of the focused pane of `workspace`, if no
    /// pane has taken it since it was listed.
    @MainActor
    static func attach(_ shell: TermMeshDaemon.UserShell, to workspace: Workspace) {
        Task { @MainActor in
            let shells = await stillDetached([shell])
            guard !shells.isEmpty else {
                NSSound.beep()
                await DetachedShellStore.shared.refresh()
                return
            }
            DaemonOwnedPanes.reopen(shells, in: workspace)
            DetachedShellStore.shared.forget(keys: [shell.key])
        }
    }

    /// The members of `shells` the daemon still runs and no pane shows.
    @MainActor
    private static func stillDetached(_ shells: [TermMeshDaemon.UserShell]) async -> [TermMeshDaemon.UserShell] {
        let current = await Task.detached(priority: .userInitiated) {
            TermMeshDaemon.shared.userShells() ?? []
        }.value
        let live = Set(DaemonOwnedPanes.unshown(current, shown: DaemonOwnedPanes.shownKeys()).map(\.key))
        return shells.filter { live.contains($0.key) }
    }
}

/// The detached shells as last read from the daemon. Read off the main
/// thread; the palette only ever reads the cached result.
@MainActor
final class DetachedShellStore: ObservableObject {
    static let shared = DetachedShellStore()

    @Published private(set) var groups: [DetachedShellGroup] = []
    /// The latest screen of each listed shell, by runner key.
    @Published private(set) var screens: [String: String] = [:]

    private var refreshing = false

    /// Reads the daemon's user shells without their screens; nil when the
    /// daemon did not answer. Tests replace it.
    var readShells: @Sendable () -> [TermMeshDaemon.UserShell]? = {
        TermMeshDaemon.shared.userShells()
    }

    /// Reads the screens of the named shells; nil when the daemon did not
    /// answer. Tests replace it.
    var readScreens: @Sendable ([String]) -> [String: String]? = { keys in
        TermMeshDaemon.shared.userShellScreens(keys: keys)
    }

    var shellCount: Int { groups.reduce(0) { $0 + $1.shells.count } }
    var shellKeys: Set<String> { Set(groups.flatMap { $0.shells.map(\.key) }) }
    var busyShellCount: Int { groups.reduce(0) { $0 + $1.shells.filter(\.foregroundBusy).count } }

    func group(id: String) -> DetachedShellGroup? { groups.first { $0.id == id } }

    func shell(key: String) -> TermMeshDaemon.UserShell? {
        for group in groups {
            if let shell = group.shells.first(where: { $0.key == key }) { return shell }
        }
        return nil
    }

    /// Read the daemon's shells again, with their screens when `withScreen`.
    func refresh(withScreen: Bool = false) async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let home = NSHomeDirectory()
        let teamKeys = DetachedShellRecovery.teamKeys(WorkspaceTeamSwitchStore.shared.records)
        let idleTitle = LanguageSettings.localized(DetachedShellRecovery.idleTitle)
        let readShells = readShells
        let read = await Task.detached(priority: .userInitiated) { () -> [TermMeshDaemon.UserShell]? in
            readShells()
        }.value
        // A daemon that does not answer leaves nothing to restore: the last
        // list would offer shells no one can check, and choosing one beeps.
        guard let read else {
            if !groups.isEmpty { groups = [] }
            if !screens.isEmpty { screens = [:] }
            return
        }
        let detached = DaemonOwnedPanes.unshown(read, shown: DaemonOwnedPanes.shownKeys())
        let grouped = await Task.detached(priority: .userInitiated) {
            DetachedShellRecovery.groups(
                detached,
                teamKeys: teamKeys,
                projectRoot: { DetachedShellRecovery.gitRoot(of: $0) },
                homeDirectory: home,
                idleTitle: idleTitle
            )
        }.value
        if grouped != groups { groups = grouped }
        if withScreen {
            // One shell per request: the screens of every shell together
            // exceed the daemon's 64 KiB response cap, and the whole list
            // then came back as an error.
            let keys = detached.map(\.key)
            let readScreens = readScreens
            let fresh = await Task.detached(priority: .userInitiated) {
                DetachedShellRecovery.screens(of: keys, read: readScreens)
            }.value
            if fresh != screens { screens = fresh }
            let preview = CommandPaletteTerminalPreviewLoader.shared
            for (key, text) in fresh {
                preview.show(text: text, for: CommandPaletteSwitcherModel.detachedShellPanelID(key: key))
            }
        }
    }

    /// Drop shells a pane now shows, without waiting for the next read.
    func forget(keys: [String]) {
        let gone = Set(keys)
        groups = groups.compactMap { group in
            let left = group.shells.filter { !gone.contains($0.key) }
            guard !left.isEmpty else { return nil }
            return DetachedShellGroup(kind: group.kind, title: group.title, directory: group.directory, shells: left)
        }
        for key in gone { screens.removeValue(forKey: key) }
    }
}

// MARK: - In the palette

extension CommandPaletteSwitcherHost {
    static let detachedKey = "detached"

    /// The section detached shells are listed under, apart from the
    /// workspaces this Mac shows, so grouping by host gives them one header.
    static var detached: CommandPaletteSwitcherHost {
        CommandPaletteSwitcherHost(key: detachedKey, label: LanguageSettings.localized("Detached shells"))
    }

    var isDetached: Bool { key == Self.detachedKey }
}

extension CommandPaletteSwitcherModel {
    static let detachedShellPrefix = "switcher.detached."
    static let detachedGroupPrefix = "switcher.detachedws."

    /// `switcher.detached.<keyHex>`: a runner key may hold dots.
    static func detachedShellCommandId(key: String) -> String {
        detachedShellPrefix + detachedHex(key)
    }

    /// `switcher.detachedws.<groupIdHex>`.
    static func detachedGroupCommandId(groupID: String) -> String {
        detachedGroupPrefix + detachedHex(groupID)
    }

    static func detachedShellKey(commandId: String) -> String? {
        guard commandId.hasPrefix(detachedShellPrefix) else { return nil }
        return detachedUnhex(commandId.dropFirst(detachedShellPrefix.count))
    }

    static func detachedGroupID(commandId: String) -> String? {
        guard commandId.hasPrefix(detachedGroupPrefix) else { return nil }
        return detachedUnhex(commandId.dropFirst(detachedGroupPrefix.count))
    }

    /// The synthetic row id of a detached shell; stable across refreshes so
    /// the selection stays on it.
    static func detachedShellPanelID(key: String) -> UUID {
        remoteSyntheticID([Data("detached-shell".utf8), Data(key.utf8)])
    }

    static func detachedInputs(_ groups: [DetachedShellGroup], homeDirectory: String) -> [CommandPaletteSwitcherWorkspaceInput] {
        groups.map { group in
            let panes = group.shells.map { shell in
                CommandPaletteSwitcherPaneInput(
                    panelId: detachedShellPanelID(key: shell.key),
                    commandId: detachedShellCommandId(key: shell.key),
                    title: shell.foreground ?? "Terminal",
                    directory: shell.cwd.isEmpty ? nil : shell.cwd,
                    branch: nil,
                    ports: [],
                    host: .detached,
                    isBrowser: false
                )
            }
            return CommandPaletteSwitcherWorkspaceInput(
                workspaceId: remoteSyntheticID([Data("detached-group".utf8), Data(group.id.utf8)]),
                commandId: detachedGroupCommandId(groupID: group.id),
                name: group.title,
                isCurrent: false,
                windowLabel: nil,
                mirrorHost: .detached,
                panes: panes,
                layout: panes.isEmpty ? nil : DetachedShellRecovery.halved(
                    panes.map { CommandPaletteSwitcherLayoutNode.pane(panelIds: [$0.panelId], selectedPanelId: $0.panelId) }[...],
                    sideBySide: true
                ) { sideBySide, position, first, second in
                    .split(sideBySide: sideBySide, position: position, first: first, second: second)
                },
                isDetached: true
            )
        }
    }

    private static func detachedHex(_ text: String) -> String {
        Data(text.utf8).map { String(format: "%02x", $0) }.joined()
    }

    private static func detachedUnhex(_ text: Substring) -> String? {
        guard text.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return String(bytes: bytes, encoding: .utf8)
    }
}

// MARK: - Sidebar notice

/// Says, once a launch has settled, that the daemon still runs shells no pane
/// shows, and opens the palette on them. Without it the only sign of a lost
/// layout is an empty window.
struct SidebarDetachedShellsBanner: View {
    @ObservedObject private var store = DetachedShellStore.shared
    /// The shells listed when the banner was dismissed. A shell outside it
    /// is a layout lost since, so the banner comes back for it.
    @State private var dismissedKeys: Set<String>?

    /// Past the session restore and the team switch retries (1, 3, 8 s), so a
    /// shell still being reattached is not counted as lost.
    private static let firstReadDelay: Duration = .seconds(12)
    private static let rereadInterval: Duration = .seconds(60)

    var body: some View {
        Group {
            if Self.isShown(shellKeys: store.shellKeys, dismissedKeys: dismissedKeys) {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.stack.badge.plus")
                        .font(.system(size: 10))
                        .foregroundColor(.orange)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Detached shells")
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button("Restore") {
                        NotificationCenter.default.post(
                            name: .commandPaletteSwitcherRequested,
                            object: nil,
                            userInfo: [Self.hostScopeKey: CommandPaletteSwitcherHost.detachedKey]
                        )
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.accentColor)
                    .help("List shells that still run with no pane, and restore them")
                    Button {
                        dismissedKeys = store.shellKeys
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss (the shells keep running)")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }
        }
        .task {
            try? await Task.sleep(for: Self.firstReadDelay)
            while !Task.isCancelled {
                await store.refresh()
                try? await Task.sleep(for: Self.rereadInterval)
            }
        }
    }

    static let hostScopeKey = "host_scope"

    static func isShown(shellKeys: Set<String>, dismissedKeys: Set<String>?) -> Bool {
        guard !shellKeys.isEmpty else { return false }
        guard let dismissedKeys else { return true }
        return !shellKeys.isSubset(of: dismissedKeys)
    }

    private var subtitle: String {
        let shells = store.shellCount
        let busy = store.busyShellCount
        let count = LanguageSettings.localized(shells == 1 ? "%d shell" : "%d shells")
        var text = String(format: count, shells)
        if busy > 0 {
            text += " · " + String(format: LanguageSettings.localized("%d running a program"), busy)
        }
        return text
    }
}
