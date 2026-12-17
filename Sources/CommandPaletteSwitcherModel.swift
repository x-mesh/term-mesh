import AppKit
import Carbon.HIToolbox
import Combine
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

/// One row of `team.recipients` (`TeamOrchestrator.meshRecipients`).
struct CommandPaletteAgentRecipient: Equatable, Sendable {
    /// Palette host key of the machine that answered for the agent's team.
    let hostKey: String
    let teamName: String
    let agentID: String
    let name: String
    let provider: String
    let isLeader: Bool
    /// nil when the row says the agent can receive.
    let unavailableReason: String?

    init(
        teamName: String, agentID: String, name: String, provider: String, isLeader: Bool, unavailableReason: String?,
        hostKey: String = CommandPaletteSwitcherHost.localKey
    ) {
        self.hostKey = hostKey
        self.teamName = teamName
        self.agentID = agentID
        self.name = name
        self.provider = provider
        self.isLeader = isLeader
        self.unavailableReason = unavailableReason
    }

    init?(row: [String: Any], hostKey: String = CommandPaletteSwitcherHost.localKey) {
        guard let teamName = row["team_name"] as? String,
              let agentID = row["agent_id"] as? String,
              let name = row["agent_name"] as? String
        else { return nil }
        let canReceive = row["can_receive"] as? Bool ?? false
        self.init(
            teamName: teamName,
            agentID: agentID,
            name: name,
            provider: row["provider"] as? String ?? "unknown",
            isLeader: row["role"] as? String == "leader",
            unavailableReason: canReceive ? nil : (row["unavailable_reason"] as? String ?? "unknown"),
            hostKey: hostKey
        )
    }

    var key: CommandPaletteAgentKey {
        CommandPaletteAgentKey(hostKey: hostKey, teamName: teamName, agentID: agentID)
    }
}

/// Team names repeat across machines, so an agent is named within the host
/// that answered for its team.
struct CommandPaletteAgentKey: Hashable {
    let hostKey: String
    let teamName: String
    let agentID: String

    init(hostKey: String = CommandPaletteSwitcherHost.localKey, teamName: String, agentID: String) {
        self.hostKey = hostKey
        self.teamName = teamName
        self.agentID = CommandPaletteSwitcherModel.normalizedAgentID(agentID)
    }
}

/// An agent a connected host's team roster lists. The roster carries the
/// surface the agent runs in; `team.recipients` does not.
struct CommandPaletteRosterAgent: Equatable, Sendable {
    let hostKey: String
    let teamName: String
    let agentID: String
    let name: String
    let provider: String
    let isLeader: Bool
    let surfaceID: Data?

    var key: CommandPaletteAgentKey {
        CommandPaletteAgentKey(hostKey: hostKey, teamName: teamName, agentID: agentID)
    }
}

/// An agent this Mac shows no pane for: a headless agent, or one whose host
/// pane nothing here relays.
struct CommandPalettePanelessAgent: Equatable {
    let host: CommandPaletteSwitcherHost
    let key: CommandPaletteAgentKey
    let agent: CommandPaletteSwitcherAgent
}

/// Agents of this Mac's own teams, read from `TeamOrchestrator`.
struct CommandPaletteLocalAgents: Equatable {
    var recipients: [CommandPaletteAgentRecipient] = []
    var panels: [CommandPaletteAgentKey: UUID] = [:]
}

/// A host surface as this Mac names it: the palette key of the host, and the
/// host's 16-byte surface id.
struct CommandPaletteSurfaceKey: Hashable {
    let hostKey: String
    let surfaceID: Data
}

/// What decides whether a host's recipients must be asked for again: the
/// socket that reaches it and its teams with their members.
struct CommandPaletteAgentHostSnapshot: Equatable {
    struct Team: Equatable {
        let name: String
        /// Empty when the team presents no Project.
        let projectID: String
    }

    /// Where the host's team work runs: its session owner, which is not
    /// the serving socket on a Mac that serves peers from its app.
    let teamHost: PeerPaneHostSpec
    let paletteHostKey: String
    let teams: [Team]
    /// One entry per team, its name and member ids, so a member joining or
    /// leaving asks again.
    let signature: [String]
}

/// What the palette says about whether an agent takes a message.
enum CommandPaletteAgentReach: Equatable, Sendable {
    case canReceive
    /// The agent runs on another host, and only that host can say.
    case decidedByHost
    case notRunning
    case cannotReceive

    /// nil where the row shows nothing: a message is possible, or this Mac
    /// cannot tell.
    var label: String? {
        switch self {
        case .canReceive, .decidedByHost: return nil
        case .notRunning: return "Not running"
        case .cannotReceive: return "Can't receive messages"
        }
    }
}

struct CommandPaletteSwitcherAgent: Equatable, Sendable {
    let name: String
    let provider: String
    let teamName: String
    let isLeader: Bool
    let reach: CommandPaletteAgentReach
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
    var agent: CommandPaletteSwitcherAgent? = nil
    /// A row for an agent with no pane on this Mac: nothing to focus or preview.
    var isPaneless = false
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
    /// Shells the daemon runs that no pane shows; choosing restores them.
    var isDetached = false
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
    var agent: CommandPaletteSwitcherAgent? = nil
    var isPaneless = false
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
    var isDetached = false

    /// A group listing only agents that have no pane here.
    var isAgentDirectory: Bool { !panes.isEmpty && panes.allSatisfy(\.isPaneless) }

    var previewPaneId: UUID? {
        let terminals = panes.filter { !$0.isBrowser && !$0.isPaneless }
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

/// What Option+Return does with the selected switcher row.
enum CommandPaletteBringHereAction: Equatable {
    /// The pane leaves its workspace and splits into the current one.
    case moveHere
    /// Another view of the same host surface opens in the current workspace;
    /// the original pane stays where it is.
    case openHereToo
    /// A shell the daemon runs that no pane shows opens in a tab here.
    case showHere

    var footerLabel: String {
        switch self {
        case .moveHere: return "Move here"
        case .openHereToo: return "Open here too"
        case .showHere: return "Show here"
        }
    }
}

/// The facts about the selected row's pane that decide its Option+Return action.
enum CommandPaletteBringHereSource: Equatable {
    /// A pane on a connected host's workspace that no local workspace mirrors.
    /// `listed` is false when the host is gone or no longer lists the pane.
    case hostPane(listed: Bool)
    /// A pane in a local or mirror workspace. `hasAddableOrigin` is true when
    /// another Mac could open the pane from where it runs
    /// (`AddOriginPaneSource`).
    case workspacePane(isInDestination: Bool, isRelayViewer: Bool, sourceIsMirror: Bool, hasAddableOrigin: Bool = false)
    /// A shell this Mac's daemon runs that no pane shows.
    case detachedShell
}

enum CommandPaletteSwitcherModel {
    /// Mirrors the branches of `ContentView.handleCommandPaletteBringHereKey`
    /// and `Workspace.bringPanelHere`, so the footer names the action the key
    /// takes and hides the hint where the key only beeps.
    /// `destinationIsMirror` is nil when the window has no selected workspace.
    /// `destinationAcceptsAddedPanes` is true for a mirror whose host opens
    /// relay panes on other machines (`pane.origin.add.v1`).
    static func bringHereAction(
        source: CommandPaletteBringHereSource?,
        destinationIsMirror: Bool?,
        destinationAcceptsAddedPanes: Bool = false
    ) -> CommandPaletteBringHereAction? {
        guard let source, let destinationIsMirror else { return nil }
        if destinationIsMirror {
            // The host opens another relay pane where the terminal runs;
            // nothing else can go into a mirror.
            guard destinationAcceptsAddedPanes,
                  case let .workspacePane(isInDestination, _, _, hasAddableOrigin) = source,
                  !isInDestination, hasAddableOrigin
            else { return nil }
            return .openHereToo
        }
        switch source {
        case let .hostPane(listed):
            return listed ? .openHereToo : nil
        case let .workspacePane(isInDestination, isRelayViewer, sourceIsMirror, _):
            if isInDestination { return nil }
            // A relay pane attaches another viewer even out of a mirror.
            if isRelayViewer { return .openHereToo }
            return sourceIsMirror ? nil : .moveHere
        case .detachedShell:
            return .showHere
        }
    }

    static func agentReach(unavailableReason: String?) -> CommandPaletteAgentReach {
        switch unavailableReason {
        case nil: return .canReceive
        case "query_owning_host": return .decidedByHost
        case "session_not_running": return .notRunning
        default: return .cannotReceive
        }
    }

    /// Joins recipient rows to the panes they run in. A recipient with no
    /// pane here (headless, or a pane this Mac does not hold) is left out;
    /// when two rows name one pane, the first keeps it.
    static func agentsByPanel(
        recipients: [CommandPaletteAgentRecipient],
        panels: [CommandPaletteAgentKey: UUID]
    ) -> [UUID: CommandPaletteSwitcherAgent] {
        placeAgents(local: CommandPaletteLocalAgents(recipients: recipients, panels: panels)).byPanel
    }

    /// A leader's id is its panel UUID when an app answers and its surface id
    /// in hex when a daemon does; both name the same 16 bytes.
    static func normalizedAgentID(_ raw: String) -> String {
        guard let uuid = UUID(uuidString: raw) else { return raw.lowercased() }
        return withUnsafeBytes(of: uuid.uuid) { Data($0) }.map { String(format: "%02x", $0) }.joined()
    }

    /// Puts each agent on the pane it runs in, or lists it as having none.
    ///
    /// A remote team's agents come from the recipients its host answered
    /// with; a team the host has not answered for falls back to its roster,
    /// whose agents only that host can say anything about.
    static func placeAgents(
        local: CommandPaletteLocalAgents,
        roster: [CommandPaletteRosterAgent] = [],
        remoteRecipients: [String: [String: [CommandPaletteAgentRecipient]]] = [:],
        surfacePanels: [CommandPaletteSurfaceKey: UUID] = [:],
        hosts: [String: CommandPaletteSwitcherHost] = [:]
    ) -> (byPanel: [UUID: CommandPaletteSwitcherAgent], paneless: [CommandPalettePanelessAgent]) {
        var byPanel: [UUID: CommandPaletteSwitcherAgent] = [:]
        var paneless: [CommandPalettePanelessAgent] = []
        var placed = Set<CommandPaletteAgentKey>()
        func place(_ key: CommandPaletteAgentKey, _ agent: CommandPaletteSwitcherAgent, panel: UUID?, host: CommandPaletteSwitcherHost) {
            guard placed.insert(key).inserted else { return }
            if let panel {
                if byPanel[panel] == nil { byPanel[panel] = agent }
            } else {
                paneless.append(CommandPalettePanelessAgent(host: host, key: key, agent: agent))
            }
        }
        func agent(_ recipient: CommandPaletteAgentRecipient) -> CommandPaletteSwitcherAgent {
            CommandPaletteSwitcherAgent(
                name: recipient.name,
                provider: recipient.provider,
                teamName: recipient.teamName,
                isLeader: recipient.isLeader,
                reach: agentReach(unavailableReason: recipient.unavailableReason)
            )
        }

        for recipient in local.recipients {
            place(recipient.key, agent(recipient), panel: local.panels[recipient.key], host: .local)
        }

        var rosterByKey: [CommandPaletteAgentKey: CommandPaletteRosterAgent] = [:]
        for entry in roster where rosterByKey[entry.key] == nil {
            rosterByKey[entry.key] = entry
        }
        func panel(_ key: CommandPaletteAgentKey) -> UUID? {
            rosterByKey[key]?.surfaceID.flatMap {
                surfacePanels[CommandPaletteSurfaceKey(hostKey: key.hostKey, surfaceID: $0)]
            }
        }
        func host(_ key: String) -> CommandPaletteSwitcherHost {
            hosts[key] ?? CommandPaletteSwitcherHost(key: key, label: key)
        }
        var answered = Set<String>()
        for entry in roster {
            let teamKey = entry.hostKey + "\u{1}" + entry.teamName
            if let rows = remoteRecipients[entry.hostKey]?[entry.teamName] {
                guard answered.insert(teamKey).inserted else { continue }
                for recipient in rows {
                    // Keyed by the team that was asked about: a host found by
                    // its Project id may name the team differently in its rows.
                    let key = CommandPaletteAgentKey(hostKey: entry.hostKey, teamName: entry.teamName, agentID: recipient.agentID)
                    let reached = agent(recipient)
                    let named = CommandPaletteSwitcherAgent(
                        name: reached.name, provider: reached.provider, teamName: entry.teamName,
                        isLeader: reached.isLeader, reach: reached.reach
                    )
                    place(key, named, panel: panel(key), host: host(entry.hostKey))
                }
            } else {
                place(
                    entry.key,
                    CommandPaletteSwitcherAgent(
                        name: entry.name,
                        provider: entry.provider,
                        teamName: entry.teamName,
                        isLeader: entry.isLeader,
                        reach: .decidedByHost
                    ),
                    panel: panel(entry.key),
                    host: host(entry.hostKey)
                )
            }
        }
        return (byPanel, paneless)
    }

    static let agentCommandPrefix = "switcher.agent."

    static func agentCommandId(_ key: CommandPaletteAgentKey) -> String {
        agentCommandPrefix + [key.hostKey, key.teamName, key.agentID].map { hex(Data($0.utf8)) }.joined(separator: ".")
    }

    /// One group per host listing its agents that have no pane here. Rows
    /// carry the agent but nothing to focus or preview.
    static func panelessAgentInputs(
        _ agents: [CommandPalettePanelessAgent],
        groupName: String
    ) -> [CommandPaletteSwitcherWorkspaceInput] {
        var order: [String] = []
        var byHost: [String: [CommandPalettePanelessAgent]] = [:]
        for agent in agents {
            if byHost[agent.host.key] == nil { order.append(agent.host.key) }
            byHost[agent.host.key, default: []].append(agent)
        }
        return order.compactMap { hostKey in
            guard let members = byHost[hostKey], let host = members.first?.host else { return nil }
            let hostData = Data(hostKey.utf8)
            return CommandPaletteSwitcherWorkspaceInput(
                workspaceId: remoteSyntheticID([Data("agents".utf8), hostData]),
                commandId: "switcher.agents.\(hex(hostData))",
                name: groupName,
                isCurrent: false,
                windowLabel: nil,
                mirrorHost: host.isLocal ? nil : host,
                panes: members.map { member in
                    CommandPaletteSwitcherPaneInput(
                        panelId: remoteSyntheticID([
                            Data("agent".utf8), hostData,
                            Data(member.key.teamName.utf8), Data(member.key.agentID.utf8),
                        ]),
                        commandId: agentCommandId(member.key),
                        title: member.agent.name,
                        directory: nil,
                        branch: nil,
                        ports: [],
                        host: host,
                        isBrowser: false,
                        agent: member.agent,
                        isPaneless: true
                    )
                },
                layout: nil
            )
        }
    }

    /// Search words for a pane that runs an agent, so its name, CLI or team
    /// finds it.
    static func agentKeywords(_ agent: CommandPaletteSwitcherAgent?) -> [String] {
        guard let agent else { return [] }
        return [agent.name, agent.provider, agent.teamName, "agent"] + (agent.isLeader ? ["leader"] : [])
    }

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
            return target.isBrowser || target.isPaneless ? nil : target.id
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
                    isMatch: !queryIsEmpty && panePosition != nil,
                    agent: input.agent,
                    isPaneless: input.isPaneless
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
                    focusedPanelId: workspace.focusedPanelId,
                    isDetached: workspace.isDetached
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
        var detached: CommandPaletteSwitcherHost?
        for host in workspaces.flatMap({ [workspaceHost(of: $0)] + $0.panes.map(\.host) }) where seen.insert(host.key).inserted {
            if host.isLocal {
                hasLocal = true
            } else if host.isDetached {
                detached = host
            } else {
                remotes.append(host)
            }
        }
        remotes.sort { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
        return (hasLocal ? [.local] : []) + remotes + [detached].compactMap { $0 }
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

        let shownHosts = hosts.filter { host in
            options.hostsMatchingQuery.contains(host.key) || scoped.contains { $0.element.host.key == host.key }
        }
        // A header names a host among others. With only this Mac's
        // workspaces it is the default every row already implies, unless
        // the query names this Mac: then the header is the match.
        if shownHosts.map(\.key) == [CommandPaletteSwitcherHost.localKey],
           !options.hostsMatchingQuery.contains(CommandPaletteSwitcherHost.localKey) {
            return scoped.flatMap { rows(forGroup: $0.element, at: $0.offset, options: options) }
        }

        var out: [CommandPaletteSwitcherRow] = []
        for host in shownHosts {
            let members = scoped.filter { $0.element.host.key == host.key }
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
            if (group.panes.count > 1 || options.queryIsEmpty) && !group.isAgentDirectory {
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

// MARK: - Panes on connected hosts that this app does not show yet

/// One pane of a host workspace that no local workspace mirrors.
struct CommandPaletteRemotePaneSource: Equatable {
    let surfaceID: Data
    let title: String
    let directory: String?
}

/// A workspace on a connected host that no local workspace mirrors. The
/// palette lists it beside the local workspaces, so a pane on another
/// machine can be found without opening that machine's workspace first.
struct CommandPaletteRemoteWorkspaceSource: Equatable {
    /// `HostEntry.id` in `RemoteHostStore`, used to find the host again
    /// when a row is chosen.
    let hostID: String
    let host: CommandPaletteSwitcherHost
    let workspaceID: Data
    let title: String
    let panes: [CommandPaletteRemotePaneSource]
}

extension CommandPaletteSwitcherModel {
    static let remoteSurfacePrefix = "switcher.remote."
    static let remoteWorkspacePrefix = "switcher.remotews."

    /// `switcher.remote.<hostHex>.<workspaceHex>.<surfaceHex>`. Each part is
    /// hex, because a host id can itself contain dots (an ssh target or a
    /// socket path).
    static func remoteSurfaceCommandId(hostID: String, workspaceID: Data, surfaceID: Data) -> String {
        remoteSurfacePrefix + [hex(Data(hostID.utf8)), hex(workspaceID), hex(surfaceID)].joined(separator: ".")
    }

    /// `switcher.remotews.<hostHex>.<workspaceHex>`.
    static func remoteWorkspaceCommandId(hostID: String, workspaceID: Data) -> String {
        remoteWorkspacePrefix + [hex(Data(hostID.utf8)), hex(workspaceID)].joined(separator: ".")
    }

    static func remoteSurfaceTarget(commandId: String) -> (hostID: String, workspaceID: Data, surfaceID: Data)? {
        guard commandId.hasPrefix(remoteSurfacePrefix) else { return nil }
        let parts = commandId.dropFirst(remoteSurfacePrefix.count)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let host = unhex(parts[0]).flatMap({ String(data: $0, encoding: .utf8) }),
              let workspace = unhex(parts[1]),
              let surface = unhex(parts[2]) else { return nil }
        return (host, workspace, surface)
    }

    static func remoteWorkspaceTarget(commandId: String) -> (hostID: String, workspaceID: Data)? {
        guard commandId.hasPrefix(remoteWorkspacePrefix) else { return nil }
        let parts = commandId.dropFirst(remoteWorkspacePrefix.count)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let host = unhex(parts[0]).flatMap({ String(data: $0, encoding: .utf8) }),
              let workspace = unhex(parts[1]) else { return nil }
        return (host, workspace)
    }

    /// The switcher keys rows and pane cursors by UUID. A remote workspace or
    /// pane has no local id, so it gets one derived from its host and host
    /// ids: the same pane keeps the same id across palette refreshes, which
    /// keeps the selection on it while the roster updates.
    static func remoteSyntheticID(_ parts: [Data]) -> UUID {
        // FNV-1a over the length-prefixed parts, widened to 128 bits by
        // running two lanes with different offsets.
        var lanes: [UInt64] = [0xcbf2_9ce4_8422_2325, 0x8422_2325_cbf2_9ce4]
        for index in lanes.indices {
            for part in parts {
                for byte in withUnsafeBytes(of: UInt32(part.count).littleEndian, Array.init) + Array(part) {
                    lanes[index] ^= UInt64(byte)
                    lanes[index] &*= 0x0000_0100_0000_01b3
                }
            }
        }
        var bytes = withUnsafeBytes(of: lanes[0].littleEndian, Array.init)
            + withUnsafeBytes(of: lanes[1].littleEndian, Array.init)
        bytes[6] = (bytes[6] & 0x0f) | 0x80 // custom version (8)
        bytes[8] = (bytes[8] & 0x3f) | 0x80 // RFC 4122 variant
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    /// The synthetic rows `remoteWorkspaceInputs` makes, by the host surface
    /// each one shows.
    static func remoteSurfacePanels(_ sources: [CommandPaletteRemoteWorkspaceSource]) -> [CommandPaletteSurfaceKey: UUID] {
        var out: [CommandPaletteSurfaceKey: UUID] = [:]
        for source in sources {
            let hostData = Data(source.hostID.utf8)
            for pane in source.panes {
                let key = CommandPaletteSurfaceKey(hostKey: source.host.key, surfaceID: pane.surfaceID)
                if out[key] == nil {
                    out[key] = remoteSyntheticID([hostData, source.workspaceID, pane.surfaceID])
                }
            }
        }
        return out
    }

    static func remoteWorkspaceInputs(_ sources: [CommandPaletteRemoteWorkspaceSource]) -> [CommandPaletteSwitcherWorkspaceInput] {
        sources.map { source in
            let hostData = Data(source.hostID.utf8)
            let panes = source.panes.map { pane in
                CommandPaletteSwitcherPaneInput(
                    panelId: remoteSyntheticID([hostData, source.workspaceID, pane.surfaceID]),
                    commandId: remoteSurfaceCommandId(
                        hostID: source.hostID, workspaceID: source.workspaceID, surfaceID: pane.surfaceID
                    ),
                    title: pane.title,
                    directory: pane.directory,
                    branch: nil,
                    ports: [],
                    host: source.host,
                    isBrowser: false
                )
            }
            return CommandPaletteSwitcherWorkspaceInput(
                workspaceId: remoteSyntheticID([hostData, source.workspaceID]),
                commandId: remoteWorkspaceCommandId(hostID: source.hostID, workspaceID: source.workspaceID),
                name: source.title.isEmpty ? "Workspace" : source.title,
                isCurrent: false,
                windowLabel: nil,
                mirrorHost: source.host,
                panes: panes,
                layout: nil
            )
        }
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func unhex(_ text: Substring) -> Data? {
        guard !text.isEmpty, text.count.isMultiple(of: 2) else { return nil }
        var data = Data(capacity: text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }
}

/// The palette's agent rows, kept between opens.
///
/// Opening the palette reads only this cache: the local recipient lookup
/// runs when the palette opens or a team changes, and a remote host is asked
/// once each time it connects or its teams change, never while drawing.
@MainActor
final class CommandPaletteAgentDirectory: ObservableObject {
    typealias RemoteFetch = @MainActor (CommandPaletteAgentHostSnapshot) async -> [String: [CommandPaletteAgentRecipient]]

    /// Bumps when a remote answer lands, so an open palette redraws.
    @Published private(set) var revision = 0
    private(set) var local = CommandPaletteLocalAgents()
    /// Host palette key → team name → the rows that host answered with.
    private(set) var remoteRecipients: [String: [String: [CommandPaletteAgentRecipient]]] = [:]

    private let readLocal: @MainActor () -> CommandPaletteLocalAgents
    private let fetchRemote: RemoteFetch
    private var snapshots: [String: CommandPaletteAgentHostSnapshot] = [:]
    private var generations: [String: Int] = [:]
    private var fetches: [String: Task<Void, Never>] = [:]

    init(
        readLocal: @escaping @MainActor () -> CommandPaletteLocalAgents,
        fetchRemote: @escaping RemoteFetch
    ) {
        self.readLocal = readLocal
        self.fetchRemote = fetchRemote
    }

    func refreshLocal() {
        let next = readLocal()
        guard next != local else { return }
        local = next
        revision &+= 1
    }

    /// Asks again only the hosts whose socket or teams changed. A host that
    /// disconnects or changes cancels its lookup and drops its rows, and an
    /// answer that arrives after that is discarded.
    func update(hosts: [CommandPaletteAgentHostSnapshot]) {
        let current = Dictionary(hosts.map { ($0.paletteHostKey, $0) }, uniquingKeysWith: { first, _ in first })
        for key in snapshots.keys where current[key] == nil {
            snapshots[key] = nil
            fetches.removeValue(forKey: key)?.cancel()
            generations[key, default: 0] &+= 1
            if remoteRecipients.removeValue(forKey: key) != nil { revision &+= 1 }
        }
        for (key, snapshot) in current where snapshots[key] != snapshot {
            snapshots[key] = snapshot
            fetches.removeValue(forKey: key)?.cancel()
            let generation = generations[key, default: 0] &+ 1
            generations[key] = generation
            if remoteRecipients.removeValue(forKey: key) != nil { revision &+= 1 }
            guard !snapshot.teams.isEmpty else { continue }
            fetches[key] = Task { @MainActor [weak self] in
                guard let self else { return }
                let answer = await self.fetchRemote(snapshot)
                guard !Task.isCancelled, self.generations[key] == generation else { return }
                self.fetches[key] = nil
                self.remoteRecipients[key] = answer
                self.revision &+= 1
            }
        }
    }
}
