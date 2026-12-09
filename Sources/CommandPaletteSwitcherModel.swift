import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

enum CommandPaletteSwitcherStyle: String, CaseIterable, Identifiable {
    case layoutMap
    case tree
    case preview
    case hostScopes
    case classic

    var id: String { rawValue }

    var label: String {
        switch self {
        case .layoutMap: return "Layout map"
        case .tree: return "Tree"
        case .preview: return "Preview"
        case .hostScopes: return "Host scopes"
        case .classic: return "Classic list"
        }
    }

    var summary: String {
        switch self {
        case .layoutMap: return "One card per workspace with a map of its split panes. ←→ picks a pane."
        case .tree: return "Workspaces with their panes nested underneath."
        case .preview: return "A list on the left and the selected pane's folder, branch and layout on the right."
        case .hostScopes: return "Host tabs above a foldable workspace list. Tab switches the host."
        case .classic: return "The flat list of workspaces and tabs."
        }
    }
}

/// Carried through `.commandPaletteSwitcherKey`. The key monitor posts it
/// synchronously and reads `handled` afterwards to decide whether the key
/// still reaches the search field as caret movement or deletion.
final class CommandPaletteSwitcherKeyRequest {
    enum Key {
        case left
        case right
        case deleteBackward
        case bringHere
    }

    static func key(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Key? {
        let modifiers = flags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])
        switch Int(keyCode) {
        case kVK_LeftArrow: return modifiers.isEmpty ? .left : nil
        case kVK_RightArrow: return modifiers.isEmpty ? .right : nil
        case kVK_Delete: return modifiers.isEmpty ? .deleteBackward : nil
        case kVK_Return, kVK_ANSI_KeypadEnter: return modifiers == [.option] ? .bringHere : nil
        default: return nil
        }
    }

    let key: Key
    var handled = false

    init(key: Key) {
        self.key = key
    }
}

enum CommandPaletteSwitcherGrouping: String, CaseIterable, Identifiable {
    case workspace
    case host

    var id: String { rawValue }

    var label: String {
        switch self {
        case .workspace: return "Workspace"
        case .host: return "Host"
        }
    }
}

struct CommandPaletteSwitcherHost: Hashable {
    static let localKey = "local"
    static let local = CommandPaletteSwitcherHost(key: localKey, label: "This Mac")

    let key: String
    let label: String

    var isLocal: Bool { key == Self.localKey }

    /// A fixed hash of the key, so a host keeps its color across launches;
    /// Swift's Hasher is seeded per process.
    var colorIndex: Int {
        var hash: UInt32 = 5381
        for scalar in key.unicodeScalars {
            hash = (hash &<< 5) &+ hash &+ scalar.value
        }
        return Int(hash % 1024)
    }
}

indirect enum CommandPaletteSwitcherLayoutNode: Equatable {
    case pane(panelIds: [UUID], selectedPanelId: UUID?)
    case split(sideBySide: Bool, position: Double, first: CommandPaletteSwitcherLayoutNode, second: CommandPaletteSwitcherLayoutNode)
}

struct CommandPaletteSwitcherLayoutCell: Equatable {
    let rect: CGRect
    let panelIds: [UUID]
    let selectedPanelId: UUID?
}

enum CommandPaletteSwitcherLayout {
    static func cells(for node: CommandPaletteSwitcherLayoutNode) -> [CommandPaletteSwitcherLayoutCell] {
        var out: [CommandPaletteSwitcherLayoutCell] = []
        collect(node, in: CGRect(x: 0, y: 0, width: 1, height: 1), into: &out)
        return out
    }

    private static func collect(
        _ node: CommandPaletteSwitcherLayoutNode,
        in rect: CGRect,
        into out: inout [CommandPaletteSwitcherLayoutCell]
    ) {
        switch node {
        case let .pane(panelIds, selectedPanelId):
            out.append(CommandPaletteSwitcherLayoutCell(rect: rect, panelIds: panelIds, selectedPanelId: selectedPanelId))
        case let .split(sideBySide, position, first, second):
            let fraction = CGFloat(min(max(position, 0), 1))
            if sideBySide {
                let firstWidth = rect.width * fraction
                collect(first, in: CGRect(x: rect.minX, y: rect.minY, width: firstWidth, height: rect.height), into: &out)
                collect(second, in: CGRect(x: rect.minX + firstWidth, y: rect.minY, width: rect.width - firstWidth, height: rect.height), into: &out)
            } else {
                let firstHeight = rect.height * fraction
                collect(first, in: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: firstHeight), into: &out)
                collect(second, in: CGRect(x: rect.minX, y: rect.minY + firstHeight, width: rect.width, height: rect.height - firstHeight), into: &out)
            }
        }
    }
}

struct CommandPaletteSwitcherPaneInput {
    let panelId: UUID
    let commandId: String
    let title: String
    let directory: String?
    let branch: String?
    let ports: [Int]
    let host: CommandPaletteSwitcherHost
    let isBrowser: Bool
}

struct CommandPaletteSwitcherWorkspaceInput {
    let workspaceId: UUID
    let commandId: String
    let name: String
    let isCurrent: Bool
    let windowLabel: String?
    let mirrorHost: CommandPaletteSwitcherHost?
    let panes: [CommandPaletteSwitcherPaneInput]
    let layout: CommandPaletteSwitcherLayoutNode?
    var focusedPanelId: UUID? = nil
}

struct CommandPaletteSwitcherPane: Identifiable, Equatable {
    let id: UUID
    let commandId: String
    let label: String
    let isGenericTitle: Bool
    let title: String
    let directory: String?
    let branch: String?
    let ports: [Int]
    let host: CommandPaletteSwitcherHost
    let isBrowser: Bool
    let isMatch: Bool
}

struct CommandPaletteSwitcherGroup: Identifiable, Equatable {
    let id: UUID
    let commandId: String
    let name: String
    let isCurrent: Bool
    let windowLabel: String?
    let host: CommandPaletteSwitcherHost
    let panes: [CommandPaletteSwitcherPane]
    let cells: [CommandPaletteSwitcherLayoutCell]
    let workspaceMatches: Bool
    /// The matched pane that ranks above the workspace row itself, if any:
    /// where a search should land inside this workspace.
    let bestPaneId: UUID?
    var focusedPanelId: UUID? = nil

    var previewPaneId: UUID? {
        let terminals = panes.filter { !$0.isBrowser }
        if let focusedPanelId, terminals.contains(where: { $0.id == focusedPanelId }) {
            return focusedPanelId
        }
        return terminals.first?.id
    }

    var matchedPanes: [CommandPaletteSwitcherPane] { panes.filter(\.isMatch) }

    func paneIndex(of panelId: UUID) -> Int? {
        panes.firstIndex { $0.id == panelId }
    }

    func cellIndex(of panelId: UUID) -> Int? {
        cells.firstIndex { $0.panelIds.contains(panelId) }
    }
}

enum CommandPaletteSwitcherRowKind: Equatable {
    case host(CommandPaletteSwitcherHost)
    case groupHeader(group: Int)
    case workspace(group: Int)
    case wholeWorkspace(group: Int)
    case pane(group: Int, pane: Int)
}

struct CommandPaletteSwitcherRow: Identifiable, Equatable {
    let id: String
    let kind: CommandPaletteSwitcherRowKind
    let isLastInGroup: Bool
    let isExpanded: Bool

    var isSelectable: Bool {
        if case .groupHeader = kind { return false }
        return true
    }

    var group: Int? {
        switch kind {
        case .host: return nil
        case let .groupHeader(group), let .workspace(group), let .wholeWorkspace(group): return group
        case let .pane(group, _): return group
        }
    }
}

struct CommandPaletteSwitcherRowOptions {
    var style: CommandPaletteSwitcherStyle
    var grouping: CommandPaletteSwitcherGrouping
    var hostScope: String?
    var queryIsEmpty: Bool
    var expandedWorkspaces: [UUID: Bool] = [:]
    var collapsedHosts: Set<String> = []
    var hostsMatchingQuery: Set<String> = []
}

enum CommandPaletteSwitcherModel {
    private static let genericTitles: Set<String> = ["", "terminal", "tab", "zsh", "-zsh", "bash", "-bash", "fish", "sh", "login"]

    /// Parses `switcher.surface.<workspaceUUID>.<panelUUID>`.
    static func surfaceTarget(commandId: String) -> (workspaceId: UUID, panelId: UUID)? {
        let parts = commandId.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "switcher", parts[1] == "surface",
              let workspaceId = UUID(uuidString: String(parts[2])),
              let panelId = UUID(uuidString: String(parts[3])) else { return nil }
        return (workspaceId, panelId)
    }

    static func previewPaneId(
        for kind: CommandPaletteSwitcherRowKind,
        in groups: [CommandPaletteSwitcherGroup]
    ) -> UUID? {
        switch kind {
        case let .pane(group, pane):
            let target = groups[group].panes[pane]
            return target.isBrowser ? nil : target.id
        case let .workspace(group), let .wholeWorkspace(group):
            return groups[group].previewPaneId
        case .host, .groupHeader:
            return nil
        }
    }

    static func previewTail(_ text: String, maxLines: Int) -> [String] {
        var lines = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                var trimmed = Substring(line)
                while let last = trimmed.last, last.isWhitespace { trimmed.removeLast() }
                return String(trimmed)
            }
        while lines.last?.isEmpty == true { lines.removeLast() }
        lines = Array(lines.suffix(maxLines))
        while lines.first?.isEmpty == true { lines.removeFirst() }
        return lines
    }

    static func stripHostSuffix(_ title: String, hostLabel: String?) -> String {
        guard let hostLabel else { return title }
        let suffix = " ⌁ \(hostLabel)"
        guard title.hasSuffix(suffix) else { return title }
        return String(title.dropLast(suffix.count))
    }

    static func isGenericTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if genericTitles.contains(trimmed.lowercased()) { return true }
        return trimmed.hasPrefix("…/") || trimmed.hasPrefix("~") || trimmed.hasPrefix("/")
    }

    static func shortDirectory(_ directory: String, homeDirectory: String) -> String {
        var path = directory
        if !homeDirectory.isEmpty, path == homeDirectory || path.hasPrefix(homeDirectory + "/") {
            path = "~" + path.dropFirst(homeDirectory.count)
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard components.count > 2 else { return path }
        return components.suffix(2).joined(separator: "/")
    }

    static func paneLabel(title: String, host: CommandPaletteSwitcherHost, directory: String?, homeDirectory: String) -> (label: String, generic: Bool) {
        let stripped = stripHostSuffix(title, hostLabel: host.isLocal ? nil : host.label)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard isGenericTitle(stripped) else { return (stripped, false) }
        if let directory, !directory.isEmpty {
            return (shortDirectory(directory, homeDirectory: homeDirectory), true)
        }
        return (stripped.isEmpty ? "Terminal" : stripped, true)
    }

    static func workspaceHost(mirrorHost: CommandPaletteSwitcherHost?, paneHosts: [CommandPaletteSwitcherHost]) -> CommandPaletteSwitcherHost {
        if let mirrorHost { return mirrorHost }
        guard let first = paneHosts.first, !first.isLocal else { return .local }
        return paneHosts.allSatisfy({ $0 == first }) ? first : .local
    }

    /// `rankedCommandIds` is the result order; a command missing from it did
    /// not match the query. With an empty query the input order wins, so the
    /// list keeps the sidebar's shape instead of the usage-history order.
    static func groups(
        workspaces: [CommandPaletteSwitcherWorkspaceInput],
        rankedCommandIds: [String],
        queryIsEmpty: Bool,
        homeDirectory: String
    ) -> [CommandPaletteSwitcherGroup] {
        var position: [String: Int] = [:]
        for (index, id) in rankedCommandIds.enumerated() where position[id] == nil {
            position[id] = index
        }

        var built: [(group: CommandPaletteSwitcherGroup, best: Int, order: Int)] = []
        for (order, workspace) in workspaces.enumerated() {
            let workspacePosition = position[workspace.commandId]
            var bestPanePosition: Int?
            var bestPaneId: UUID?
            let host = workspaceHost(of: workspace)
            let panes = workspace.panes.map { input -> CommandPaletteSwitcherPane in
                let panePosition = position[input.commandId]
                if let panePosition, bestPanePosition.map({ panePosition < $0 }) ?? true {
                    bestPanePosition = panePosition
                    bestPaneId = input.panelId
                }
                let label = paneLabel(title: input.title, host: input.host, directory: input.directory, homeDirectory: homeDirectory)
                return CommandPaletteSwitcherPane(
                    id: input.panelId,
                    commandId: input.commandId,
                    label: label.label,
                    isGenericTitle: label.generic,
                    title: stripHostSuffix(input.title, hostLabel: input.host.isLocal ? nil : input.host.label),
                    directory: input.directory,
                    branch: input.branch,
                    ports: input.ports,
                    host: input.host,
                    isBrowser: input.isBrowser,
                    isMatch: !queryIsEmpty && panePosition != nil
                )
            }
            guard queryIsEmpty || workspacePosition != nil || bestPanePosition != nil else { continue }

            let landsOnPane: Bool = {
                guard !queryIsEmpty, let bestPanePosition else { return false }
                guard let workspacePosition else { return true }
                return bestPanePosition < workspacePosition
            }()
            let best = [workspacePosition, bestPanePosition].compactMap { $0 }.min() ?? Int.max
            built.append((
                CommandPaletteSwitcherGroup(
                    id: workspace.workspaceId,
                    commandId: workspace.commandId,
                    name: workspace.name,
                    isCurrent: workspace.isCurrent,
                    windowLabel: workspace.windowLabel,
                    host: host,
                    panes: panes,
                    cells: workspace.layout.map(CommandPaletteSwitcherLayout.cells(for:)) ?? [],
                    workspaceMatches: !queryIsEmpty && workspacePosition != nil,
                    bestPaneId: landsOnPane ? bestPaneId : nil,
                    focusedPanelId: workspace.focusedPanelId
                ),
                best,
                order
            ))
        }

        if !queryIsEmpty {
            built.sort { lhs, rhs in
                lhs.best != rhs.best ? lhs.best < rhs.best : lhs.order < rhs.order
            }
        }
        return built.map(\.group)
    }

    static func workspaceHost(of workspace: CommandPaletteSwitcherWorkspaceInput) -> CommandPaletteSwitcherHost {
        workspaceHost(mirrorHost: workspace.mirrorHost, paneHosts: workspace.panes.map(\.host))
    }

    static func hosts(in workspaces: [CommandPaletteSwitcherWorkspaceInput]) -> [CommandPaletteSwitcherHost] {
        var seen: Set<String> = []
        var remotes: [CommandPaletteSwitcherHost] = []
        var hasLocal = false
        for host in workspaces.flatMap({ [workspaceHost(of: $0)] + $0.panes.map(\.host) }) where seen.insert(host.key).inserted {
            if host.isLocal { hasLocal = true } else { remotes.append(host) }
        }
        remotes.sort { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
        return (hasLocal ? [.local] : []) + remotes
    }

    static func isExpanded(_ group: CommandPaletteSwitcherGroup, options: CommandPaletteSwitcherRowOptions) -> Bool {
        if let explicit = options.expandedWorkspaces[group.id] { return explicit }
        if options.queryIsEmpty { return group.isCurrent }
        return !group.matchedPanes.isEmpty
    }

    static func rows(
        groups: [CommandPaletteSwitcherGroup],
        hosts: [CommandPaletteSwitcherHost],
        options: CommandPaletteSwitcherRowOptions
    ) -> [CommandPaletteSwitcherRow] {
        let scoped = groups.enumerated().filter { options.hostScope == nil || $0.element.host.key == options.hostScope }
        let byHost = options.grouping == .host && options.hostScope == nil

        guard byHost else {
            return scoped.flatMap { rows(forGroup: $0.element, at: $0.offset, options: options) }
        }

        var out: [CommandPaletteSwitcherRow] = []
        for host in hosts {
            let members = scoped.filter { $0.element.host.key == host.key }
            guard !members.isEmpty || options.hostsMatchingQuery.contains(host.key) else { continue }
            let hostOpen = options.style != .hostScopes || !options.queryIsEmpty || !options.collapsedHosts.contains(host.key)
            out.append(CommandPaletteSwitcherRow(id: "host:\(host.key)", kind: .host(host), isLastInGroup: false, isExpanded: hostOpen))
            guard hostOpen else { continue }
            out += members.flatMap { rows(forGroup: $0.element, at: $0.offset, options: options) }
        }
        return out
    }

    private static func rows(
        forGroup group: CommandPaletteSwitcherGroup,
        at index: Int,
        options: CommandPaletteSwitcherRowOptions
    ) -> [CommandPaletteSwitcherRow] {
        let workspaceRowId = "ws:\(group.id.uuidString)"
        let visiblePanes: [Int] = group.panes.indices.filter { options.queryIsEmpty || group.workspaceMatches || group.panes[$0].isMatch }
        func paneRows(_ indices: [Int]) -> [CommandPaletteSwitcherRow] {
            indices.enumerated().map { offset, paneIndex in
                CommandPaletteSwitcherRow(
                    id: "pane:\(group.panes[paneIndex].id.uuidString)",
                    kind: .pane(group: index, pane: paneIndex),
                    isLastInGroup: offset == indices.count - 1,
                    isExpanded: false
                )
            }
        }

        switch options.style {
        case .layoutMap, .classic:
            return [CommandPaletteSwitcherRow(id: workspaceRowId, kind: .workspace(group: index), isLastInGroup: true, isExpanded: false)]
        case .tree:
            return [CommandPaletteSwitcherRow(id: workspaceRowId, kind: .workspace(group: index), isLastInGroup: visiblePanes.isEmpty, isExpanded: true)]
                + paneRows(visiblePanes)
        case .preview:
            var out = [CommandPaletteSwitcherRow(id: "grp:\(group.id.uuidString)", kind: .groupHeader(group: index), isLastInGroup: false, isExpanded: true)]
            if group.panes.count > 1 || options.queryIsEmpty {
                out.append(CommandPaletteSwitcherRow(id: workspaceRowId, kind: .wholeWorkspace(group: index), isLastInGroup: visiblePanes.isEmpty, isExpanded: false))
            }
            return out + paneRows(visiblePanes)
        case .hostScopes:
            let open = isExpanded(group, options: options)
            let shown = options.queryIsEmpty ? Array(group.panes.indices) : visiblePanes
            return [CommandPaletteSwitcherRow(id: workspaceRowId, kind: .workspace(group: index), isLastInGroup: !open || shown.isEmpty, isExpanded: open)]
                + (open ? paneRows(shown) : [])
        }
    }

    static func initialSelection(
        rows: [CommandPaletteSwitcherRow],
        groups: [CommandPaletteSwitcherGroup],
        topCommandId: String?,
        hostsMatchingQuery: Set<String>
    ) -> String? {
        if let hostRow = rows.first(where: {
            if case let .host(host) = $0.kind { return hostsMatchingQuery.contains(host.key) }
            return false
        }) {
            return hostRow.id
        }
        if let topCommandId {
            for row in rows where row.isSelectable {
                switch row.kind {
                case let .pane(group, pane) where groups[group].panes[pane].commandId == topCommandId:
                    return row.id
                case let .workspace(group), let .wholeWorkspace(group):
                    if groups[group].commandId == topCommandId { return row.id }
                    if groups[group].bestPaneId != nil,
                       groups[group].panes.first(where: { $0.id == groups[group].bestPaneId })?.commandId == topCommandId,
                       !rows.contains(where: { $0.id == "pane:\(groups[group].bestPaneId!.uuidString)" }) {
                        return row.id
                    }
                default:
                    continue
                }
            }
        }
        return rows.first(where: { $0.isSelectable && !isHostRow($0) })?.id ?? rows.first(where: \.isSelectable)?.id
    }

    static func isHostRow(_ row: CommandPaletteSwitcherRow) -> Bool {
        if case .host = row.kind { return true }
        return false
    }

    static func move(selection: String?, by delta: Int, in rows: [CommandPaletteSwitcherRow], wraps: Bool = true) -> String? {
        let selectable = rows.filter(\.isSelectable)
        guard !selectable.isEmpty else { return nil }
        guard let selection, let current = selectable.firstIndex(where: { $0.id == selection }) else {
            return selectable[delta >= 0 ? 0 : selectable.count - 1].id
        }
        var next = current + delta
        if wraps {
            next = ((next % selectable.count) + selectable.count) % selectable.count
        } else {
            next = min(max(next, 0), selectable.count - 1)
        }
        return selectable[next].id
    }

    static func cyclePaneCursor(_ cursor: Int, paneCount: Int, forward: Bool) -> Int {
        let slots = paneCount + 1
        let slot = cursor + 1
        let next = forward ? (slot + 1) % slots : (slot + slots - 1) % slots
        return next - 1
    }

    static func defaultPaneCursor(for group: CommandPaletteSwitcherGroup) -> Int {
        guard let bestPaneId = group.bestPaneId else { return -1 }
        return group.paneIndex(of: bestPaneId) ?? -1
    }

    static func hostsMatching(query: String, hosts: [CommandPaletteSwitcherHost]) -> Set<String> {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        return Set(hosts.filter { $0.label.lowercased().contains(needle) || $0.key.lowercased().contains(needle) }.map(\.key))
    }
}
