import AppKit
import SwiftUI

enum CommandPaletteSwitcherMetrics {
    static let rowHeight: CGFloat = 28
    static let cardHeight: CGFloat = 52
    static let hostRowHeight: CGFloat = 30
    static let groupHeaderHeight: CGFloat = 24
    static let listMaxHeight: CGFloat = 460
    static let listVerticalPadding: CGFloat = 6
    static let paneIndent: CGFloat = 22
    static let minimapSize = CGSize(width: 54, height: 34)
    static let previewOutputHeight: CGFloat = 124
    static let previewMinimapLabelSize: CGFloat = 8.5
    static let previewMinimapHeight: CGFloat = 196
    static let previewMinHeight: CGFloat = 500
    static let previewListWidth: CGFloat = 340
    static let standardWidth: CGFloat = 640
    static let previewWidth: CGFloat = 820

    static func height(of row: CommandPaletteSwitcherRow, style: CommandPaletteSwitcherStyle) -> CGFloat {
        switch row.kind {
        case .host: return hostRowHeight
        case .groupHeader: return groupHeaderHeight
        case .workspace: return style == .layoutMap ? cardHeight + 4 : rowHeight
        case .wholeWorkspace, .pane: return rowHeight
        }
    }
}

enum CommandPaletteSwitcherColors {
    private static let remotePalette: [Color] = [
        Color(red: 0.39, green: 0.82, blue: 1.0),
        Color(red: 1.0, green: 0.70, blue: 0.25),
        Color(red: 0.75, green: 0.35, blue: 0.95),
        Color(red: 0.19, green: 0.82, blue: 0.35),
        Color(red: 1.0, green: 0.39, blue: 0.51),
        Color(red: 1.0, green: 0.84, blue: 0.04)
    ]

    static func color(for host: CommandPaletteSwitcherHost) -> Color {
        host.isLocal ? Color.secondary : remotePalette[host.colorIndex % remotePalette.count]
    }

    static let selectedFill = Color.accentColor.opacity(0.22)
    static let hoverFill = Color.primary.opacity(0.06)
}

struct CommandPaletteHighlightedText: View {
    let text: String
    let query: String
    var dimmed = false

    var body: some View {
        let indices = query.isEmpty ? [] : CommandPaletteFuzzyMatcher.matchCharacterIndices(query: query, candidate: text)
        let base: Color = dimmed ? .secondary : .primary
        guard !indices.isEmpty else { return Text(text).foregroundColor(base) }
        let chars = Array(text)
        var result = Text("")
        var index = 0
        while index < chars.count {
            let matched = indices.contains(index)
            var end = index + 1
            while end < chars.count, indices.contains(end) == matched { end += 1 }
            let segment = Text(String(chars[index..<end]))
            result = result + (matched ? segment.foregroundColor(.accentColor).bold() : segment.foregroundColor(base))
            index = end
        }
        return result
    }
}

struct CommandPaletteHostChip: View {
    let host: CommandPaletteSwitcherHost

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(CommandPaletteSwitcherColors.color(for: host))
                .frame(width: 6, height: 6)
            Text(host.label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.primary.opacity(0.07), in: Capsule())
    }
}

struct CommandPaletteAgentChip: View {
    let agent: CommandPaletteSwitcherAgent
    let query: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: agent.isLeader ? "person.crop.circle.badge.checkmark" : "person.crop.circle")
                .font(.system(size: 10))
            CommandPaletteHighlightedText(text: "\(agent.name) · \(agent.provider)", query: query, dimmed: false)
                .lineLimit(1)
            if let reach = agent.reach.label {
                Text(LocalizedStringKey(reach))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.primary.opacity(0.07), in: Capsule())
    }
}

struct CommandPaletteKeyCap: View {
    let key: String

    var body: some View {
        Text(key)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(minWidth: 16, minHeight: 16)
            .padding(.horizontal, 3)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

struct CommandPaletteFooterHint: Identifiable {
    let keys: [String]
    let label: String
    var id: String { keys.joined() + label }
}

struct CommandPaletteFooter: View {
    let hints: [CommandPaletteFooterHint]
    let trailing: Text?

    var body: some View {
        HStack(spacing: 12) {
            ForEach(hints) { hint in
                HStack(spacing: 3) {
                    ForEach(hint.keys, id: \.self) { CommandPaletteKeyCap(key: $0) }
                    Text(LocalizedStringKey(hint.label))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if let trailing {
                trailing
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
    }
}

struct CommandPaletteGroupingToggle: View {
    let grouping: CommandPaletteSwitcherGrouping
    let onChange: (CommandPaletteSwitcherGrouping) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text("Group")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            HStack(spacing: 0) {
                ForEach(CommandPaletteSwitcherGrouping.allCases) { option in
                    Button {
                        onChange(option)
                    } label: {
                        Text(option.label)
                            .font(.system(size: 11, weight: option == grouping ? .semibold : .regular))
                            .foregroundStyle(option == grouping ? Color.primary : Color.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                option == grouping ? Color.primary.opacity(0.12) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
            .padding(2)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
    }
}

struct CommandPaletteScopeChip: View {
    let host: CommandPaletteSwitcherHost
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(CommandPaletteSwitcherColors.color(for: host))
                .frame(width: 7, height: 7)
            Text(host.label)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
            Button(action: onClear) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("Show all hosts")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.accentColor.opacity(0.18), in: Capsule())
    }
}

struct CommandPaletteHostScopeBar: View {
    let hosts: [CommandPaletteSwitcherHost]
    let paneCounts: [String: Int]
    let totalPanes: Int
    let scope: String?
    let onSelect: (String?) -> Void

    var body: some View {
        HStack(spacing: 6) {
            chip(label: "All", host: nil, count: totalPanes, isOn: scope == nil)
            ForEach(hosts, id: \.key) { host in
                chip(label: host.label, host: host, count: paneCounts[host.key] ?? 0, isOn: scope == host.key)
            }
            Spacer(minLength: 8)
            HStack(spacing: 3) {
                CommandPaletteKeyCap(key: "⇥")
                Text("Host")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func chip(label: String, host: CommandPaletteSwitcherHost?, count: Int, isOn: Bool) -> some View {
        Button {
            onSelect(host?.key)
        } label: {
            HStack(spacing: 5) {
                if let host {
                    Circle()
                        .fill(CommandPaletteSwitcherColors.color(for: host))
                        .frame(width: 6, height: 6)
                }
                Text(label)
                    .font(.system(size: 12, weight: isOn ? .semibold : .regular))
                    .foregroundStyle(isOn ? Color.primary : Color.secondary)
                Text("\(count)")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(isOn ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.06), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }
}

struct CommandPaletteMinimap: View {
    let group: CommandPaletteSwitcherGroup
    let size: CGSize
    let highlightedPanelId: UUID?
    let highlightAll: Bool
    var showsLabels = false
    var labelFontSize: CGFloat = 10
    var screens: [UUID: CommandPaletteTerminalScreen]? = nil
    var onSelectPanel: ((UUID) -> Void)? = nil
    @State private var hoveredPanelId: UUID?

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.primary.opacity(0.05))
            if group.cells.isEmpty {
                cell(CommandPaletteSwitcherLayoutCell(rect: CGRect(x: 0, y: 0, width: 1, height: 1), panelIds: group.panes.map(\.id), selectedPanelId: nil))
            } else {
                ForEach(Array(group.cells.enumerated()), id: \.offset) { _, layoutCell in
                    cell(layoutCell)
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .onDisappear {
            if hoveredPanelId != nil {
                hoveredPanelId = nil
                NSCursor.arrow.set()
            }
        }
    }

    private func cell(_ layoutCell: CommandPaletteSwitcherLayoutCell) -> some View {
        let gap: CGFloat = screens == nil ? 1.5 : 2.5
        let rect = CGRect(
            x: layoutCell.rect.minX * size.width + gap,
            y: layoutCell.rect.minY * size.height + gap,
            width: max(1, layoutCell.rect.width * size.width - gap * 2),
            height: max(1, layoutCell.rect.height * size.height - gap * 2)
        )
        let isOn = highlightedPanelId.map(layoutCell.panelIds.contains) ?? false
        let isMatch = layoutCell.panelIds.contains { id in group.panes.first { $0.id == id }?.isMatch == true }
        let shownId = layoutCell.panelIds.first { $0 == highlightedPanelId } ?? layoutCell.selectedPanelId ?? layoutCell.panelIds.first
        let shownPane = shownId.flatMap { id in group.panes.first { $0.id == id } }
        return Group {
            if let screens {
                contentCell(pane: shownPane, screen: shownId.flatMap { screens[$0] }, size: rect.size, isOn: isOn)
                    .overlay {
                        if let shownId, hoveredPanelId == shownId, !isOn {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1.5)
                        }
                    }
                    .contentShape(Rectangle())
                    .onHover { inside in
                        guard onSelectPanel != nil, let shownId else { return }
                        if inside {
                            hoveredPanelId = shownId
                            NSCursor.pointingHand.set()
                        } else if hoveredPanelId == shownId {
                            hoveredPanelId = nil
                            NSCursor.arrow.set()
                        }
                    }
                    .onTapGesture {
                        if let shownId { onSelectPanel?(shownId) }
                    }
                    .help(shownPane.map { "Switch to \($0.label)" } ?? "")
            } else {
                blockCell(label: shownPane?.label, size: rect.size, isOn: isOn, isMatch: isMatch)
            }
        }
        .frame(width: rect.width, height: rect.height)
        .offset(x: rect.minX, y: rect.minY)
    }

    private func blockCell(label: String?, size: CGSize, isOn: Bool, isMatch: Bool) -> some View {
        let fill: Color = isOn
            ? Color.accentColor
            : (highlightAll ? Color.accentColor.opacity(0.45) : (isMatch ? Color.accentColor.opacity(0.3) : Color.primary.opacity(0.14)))
        return RoundedRectangle(cornerRadius: 2, style: .continuous)
            .fill(fill)
            .overlay(alignment: .topLeading) {
                if showsLabels, let label, size.height >= labelFontSize + 6 {
                    cellLabel(label, isOn: isOn)
                }
            }
    }

    private func contentCell(pane: CommandPaletteSwitcherPane?, screen: CommandPaletteTerminalScreen?, size: CGSize, isOn: Bool) -> some View {
        let showsLabel = showsLabels && pane != nil && size.height >= labelFontSize * 3
        let labelBand: CGFloat = showsLabel ? labelFontSize + 6 : 0
        let terminalBackground = screen?.background.map(Self.color(_:)) ?? Color.primary.opacity(0.06)
        let defaultInk = screen?.foreground.map(Self.color(_:)) ?? Color.primary.opacity(0.6)
        return RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(terminalBackground)
            .overlay {
                if let screen {
                    Canvas { context, canvasSize in
                        let inset: CGFloat = 3
                        let columns = CGFloat(max(screen.columns, 1))
                        let rows = CGFloat(max(screen.rows, screen.lines.count, 1))
                        let charWidth = (canvasSize.width - inset * 2) / columns
                        let lineHeight = (canvasSize.height - inset * 2 - labelBand) / rows
                        guard charWidth > 0, lineHeight > 0 else { return }
                        let barHeight = max(0.6, lineHeight * 0.66)
                        let barOffset = (lineHeight - barHeight) / 2
                        let maxX = canvasSize.width - inset
                        for (index, line) in screen.lines.enumerated() {
                            let y = inset + labelBand + CGFloat(index) * lineHeight
                            for run in line.runs {
                                let x = inset + CGFloat(run.start) * charWidth
                                guard x < maxX else { break }
                                let width = max(0.6, min(CGFloat(run.length) * charWidth, maxX - x))
                                if let background = run.background {
                                    context.fill(Path(CGRect(x: x, y: y, width: width, height: lineHeight)), with: .color(Self.color(background)))
                                }
                                if run.hasInk {
                                    let ink = run.foreground.map(Self.color(_:)) ?? defaultInk
                                    context.fill(Path(CGRect(x: x, y: y + barOffset, width: width, height: barHeight)), with: .color(ink.opacity(0.9)))
                                }
                            }
                        }
                    }
                } else if pane?.isBrowser == true {
                    Image(systemName: "globe")
                        .font(.system(size: min(18, size.height * 0.3)))
                        .foregroundStyle(.secondary)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .strokeBorder(isOn ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: isOn ? 2 : 0.5)
            }
            .overlay(alignment: .topLeading) {
                if showsLabel, let pane {
                    cellLabel(pane.label, isOn: true)
                        .background(
                            UnevenRoundedRectangle(bottomTrailingRadius: 3, style: .continuous)
                                .fill(isOn ? Color.accentColor : Color.black.opacity(0.55))
                        )
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
    }

    private static func color(_ rgb: CommandPaletteRGB) -> Color {
        Color(red: Double(rgb.red) / 255, green: Double(rgb.green) / 255, blue: Double(rgb.blue) / 255)
    }

    private func cellLabel(_ label: String, isOn: Bool) -> some View {
        Text(label)
            .font(.system(size: labelFontSize, weight: .medium))
            .foregroundStyle(isOn ? Color.white : Color.primary.opacity(0.8))
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, labelFontSize * 0.45)
            .padding(.vertical, labelFontSize * 0.3)
    }
}

struct CommandPalettePaneMeta: View {
    let pane: CommandPaletteSwitcherPane
    let query: String
    var showsDirectory = true

    var body: some View {
        HStack(spacing: 8) {
            if let branch = pane.branch, !branch.isEmpty {
                HStack(spacing: 2) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 9))
                    CommandPaletteHighlightedText(text: branch, query: query, dimmed: true)
                        .lineLimit(1)
                }
            }
            if !pane.ports.isEmpty {
                Text(pane.ports.prefix(3).map { ":\($0)" }.joined(separator: " "))
                    .monospacedDigit()
            }
            if showsDirectory, !pane.isGenericTitle, let directory = pane.directory, !directory.isEmpty {
                CommandPaletteHighlightedText(
                    text: CommandPaletteSwitcherModel.shortDirectory(directory, homeDirectory: NSHomeDirectory()),
                    query: query,
                    dimmed: true
                )
                .lineLimit(1)
                .truncationMode(.head)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }
}

struct CommandPaletteSwitcherRowView: View {
    let row: CommandPaletteSwitcherRow
    let groups: [CommandPaletteSwitcherGroup]
    let hosts: [CommandPaletteSwitcherHost]
    let style: CommandPaletteSwitcherStyle
    let isSelected: Bool
    let query: String
    let showsWorkspaceHost: Bool
    let paneCursor: Int

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: CommandPaletteSwitcherMetrics.height(of: row, style: style))
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private var content: some View {
        switch row.kind {
        case let .host(host):
            hostRow(host)
        case let .groupHeader(group):
            groupHeader(groups[group])
        case let .workspace(group):
            if style == .layoutMap {
                card(groups[group])
            } else {
                workspaceRow(groups[group])
            }
        case let .wholeWorkspace(group):
            selectable {
                HStack(spacing: 8) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    Text("Whole workspace")
                        .font(.system(size: 13))
                    Spacer(minLength: 6)
                    Text(paneCountText(groups[group].panes.count))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        case let .pane(group, pane):
            paneRow(groups[group], groups[group].panes[pane])
        }
    }

    private func selectable<Content: View>(@ViewBuilder _ inner: () -> Content) -> some View {
        inner()
            .padding(.horizontal, 10)
            .frame(maxHeight: .infinity)
            .background(
                isSelected ? CommandPaletteSwitcherColors.selectedFill : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .padding(.horizontal, 6)
    }

    private func hostRow(_ host: CommandPaletteSwitcherHost) -> some View {
        // Agents without a pane are neither a workspace nor a pane.
        let members = groups.filter { $0.host.key == host.key && !$0.isAgentDirectory }
        let paneCount = members.reduce(0) { $0 + $1.panes.count }
        return selectable {
            HStack(spacing: 8) {
                if style == .hostScopes {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
                        .frame(width: 10)
                }
                Circle()
                    .fill(CommandPaletteSwitcherColors.color(for: host))
                    .frame(width: 8, height: 8)
                CommandPaletteHighlightedText(text: host.label, query: query)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Text(host.isLocal ? "Local" : host.isDetached ? "Detached" : "Remote")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Text("\(members.count) \(members.count == 1 ? "workspace" : "workspaces") · \(paneCountText(paneCount))")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                if isSelected {
                    CommandPaletteKeyCap(key: "↵")
                }
            }
        }
    }

    private func groupHeader(_ group: CommandPaletteSwitcherGroup) -> some View {
        HStack(spacing: 6) {
            Text(group.name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if group.isCurrent { currentBadge }
                if group.isDetached { detachedBadge }
            if showsWorkspaceHost { CommandPaletteHostChip(host: group.host) }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    private var detachedBadge: some View {
        Text("Detached")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.orange)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.orange.opacity(0.14), in: Capsule())
    }

    private var currentBadge: some View {
        Text("Current")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.accentColor.opacity(0.14), in: Capsule())
    }

    private func workspaceRow(_ group: CommandPaletteSwitcherGroup) -> some View {
        selectable {
            HStack(spacing: 8) {
                if style == .hostScopes {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
                        .frame(width: 14)
                } else {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                }
                CommandPaletteHighlightedText(text: group.name, query: query)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                if group.isCurrent { currentBadge }
                if group.isDetached { detachedBadge }
                if showsWorkspaceHost { CommandPaletteHostChip(host: group.host) }
                if let windowLabel = group.windowLabel {
                    Text(windowLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                Text("\(group.panes.count)")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func paneRow(_ group: CommandPaletteSwitcherGroup, _ pane: CommandPaletteSwitcherPane) -> some View {
        selectable {
            if pane.isPaneless, let agent = pane.agent {
                HStack(spacing: 8) {
                    Image(systemName: "person")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    CommandPaletteAgentChip(agent: agent, query: query)
                    Spacer(minLength: 6)
                    Text("No pane here")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.leading, CommandPaletteSwitcherMetrics.paneIndent)
            } else {
                terminalPaneRowContent(group, pane)
            }
        }
    }

    private func terminalPaneRowContent(_ group: CommandPaletteSwitcherGroup, _ pane: CommandPaletteSwitcherPane) -> some View {
        Group {
            HStack(spacing: 8) {
                Image(systemName: pane.isBrowser ? "globe" : "terminal")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                CommandPaletteHighlightedText(text: pane.label, query: query, dimmed: pane.isGenericTitle)
                    .font(.system(size: 13))
                    .lineLimit(1)
                if pane.host != group.host {
                    CommandPaletteHostChip(host: pane.host)
                }
                if let agent = pane.agent {
                    CommandPaletteAgentChip(agent: agent, query: query)
                }
                Spacer(minLength: 6)
                if style != .preview {
                    CommandPalettePaneMeta(pane: pane, query: query)
                }
            }
            .padding(.leading, CommandPaletteSwitcherMetrics.paneIndent)
        }
    }

    private func card(_ group: CommandPaletteSwitcherGroup) -> some View {
        let cursorPane: CommandPaletteSwitcherPane? = group.panes.indices.contains(paneCursor) ? group.panes[paneCursor] : nil
        return HStack(spacing: 10) {
            CommandPaletteMinimap(
                group: group,
                size: CommandPaletteSwitcherMetrics.minimapSize,
                highlightedPanelId: cursorPane?.id,
                highlightAll: isSelected && cursorPane == nil
            )
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    CommandPaletteHighlightedText(text: group.name, query: query)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    if group.isCurrent { currentBadge }
                if group.isDetached { detachedBadge }
                    if showsWorkspaceHost { CommandPaletteHostChip(host: group.host) }
                    if let windowLabel = group.windowLabel {
                        Text(windowLabel)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                cardSecondLine(group, cursorPane: cursorPane)
            }
            Spacer(minLength: 6)
            if isSelected, group.panes.count > 1 {
                HStack(spacing: 2) {
                    CommandPaletteKeyCap(key: "←")
                    CommandPaletteKeyCap(key: "→")
                }
            }
        }
        .padding(.horizontal, 9)
        .frame(height: CommandPaletteSwitcherMetrics.cardHeight)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? CommandPaletteSwitcherColors.selectedFill : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(isSelected ? Color.accentColor.opacity(0.7) : Color.clear, lineWidth: 1)
        )
        .padding(.horizontal, 6)
    }

    @ViewBuilder
    private func cardSecondLine(_ group: CommandPaletteSwitcherGroup, cursorPane: CommandPaletteSwitcherPane?) -> some View {
        if let cursorPane, let index = group.paneIndex(of: cursorPane.id) {
            HStack(spacing: 6) {
                Text("\(index + 1)/\(group.panes.count)")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                CommandPaletteHighlightedText(text: cursorPane.label, query: query, dimmed: cursorPane.isGenericTitle)
                    .font(.system(size: 12))
                    .lineLimit(1)
                if cursorPane.host != group.host {
                    CommandPaletteHostChip(host: cursorPane.host)
                }
                CommandPalettePaneMeta(pane: cursorPane, query: query, showsDirectory: false)
            }
        } else {
            let matched = group.workspaceMatches ? 0 : group.matchedPanes.count
            (group.isAgentDirectory
                ? Text(verbatim: group.panes.map(\.label).joined(separator: ", "))
                : Text(
                    matched > 0
                        ? "\(matched) of \(paneCountText(group.panes.count)) match"
                        : "\(paneCountText(group.panes.count)) · \(group.panes.map(\.label).joined(separator: ", "))"
                ))
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }

    private func paneCountText(_ count: Int) -> String {
        "\(count) \(count == 1 ? "pane" : "panes")"
    }
}

struct CommandPaletteSwitcherPreviewPane: View {
    let row: CommandPaletteSwitcherRow?
    let groups: [CommandPaletteSwitcherGroup]
    let query: String
    var onSelectPane: (CommandPaletteSwitcherPane) -> Void = { _ in }
    @ObservedObject var output = CommandPaletteTerminalPreviewLoader.shared

    private var previewPaneId: UUID? {
        row.flatMap { CommandPaletteSwitcherModel.previewPaneId(for: $0.kind, in: groups) }
    }

    private var followedPaneIds: [UUID] {
        guard let kind = row?.kind else { return [] }
        let groupIndex: Int
        switch kind {
        case let .pane(group, _), let .workspace(group), let .wholeWorkspace(group):
            groupIndex = group
        case .host, .groupHeader:
            return []
        }
        let terminals = groups[groupIndex].panes.filter { !$0.isBrowser && !$0.isPaneless }.map(\.id)
        guard let previewPaneId else { return terminals }
        return [previewPaneId] + terminals.filter { $0 != previewPaneId }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch row?.kind {
            case let .host(host)?:
                hostPreview(host)
            case let .pane(group, pane)?:
                panePreview(groups[group], pane: groups[group].panes[pane])
            case let .wholeWorkspace(group)?, let .workspace(group)?:
                workspacePreview(groups[group])
            default:
                Text("Nothing selected")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: followedPaneIds) {
            await output.follow(panelIds: followedPaneIds)
        }
    }

    private func contentMinimap(_ group: CommandPaletteSwitcherGroup, highlightedPanelId: UUID?) -> some View {
        GeometryReader { proxy in
            CommandPaletteMinimap(
                group: group,
                size: CGSize(width: proxy.size.width, height: CommandPaletteSwitcherMetrics.previewMinimapHeight),
                highlightedPanelId: highlightedPanelId,
                highlightAll: false,
                showsLabels: true,
                labelFontSize: CommandPaletteSwitcherMetrics.previewMinimapLabelSize,
                screens: output.screens,
                onSelectPanel: { panelId in
                    guard let pane = group.panes.first(where: { $0.id == panelId }) else { return }
                    onSelectPane(pane)
                }
            )
        }
        .frame(height: CommandPaletteSwitcherMetrics.previewMinimapHeight)
    }

    private func outputBox(caption: String?) -> some View {
        let lines = previewPaneId.flatMap { output.tail(for: $0) }
        return VStack(alignment: .leading, spacing: 4) {
            if let caption {
                Text(caption)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            VStack(alignment: .leading, spacing: 1) {
                Spacer(minLength: 0)
                if let lines, !lines.isEmpty {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line.isEmpty ? " " : line)
                            .font(.system(size: 10.5, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                } else {
                    Text(lines == nil ? "Reading output…" : "No output yet")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: CommandPaletteSwitcherMetrics.previewOutputHeight, alignment: .bottomLeading)
            .clipped()
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08))
            )
        }
    }

    private func crumb(_ group: CommandPaletteSwitcherGroup) -> some View {
        HStack(spacing: 5) {
            CommandPaletteHostChip(host: group.host)
            Image(systemName: "chevron.right")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
            Text(group.name)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func panePreview(_ group: CommandPaletteSwitcherGroup, pane: CommandPaletteSwitcherPane) -> some View {
        if pane.isPaneless {
            panelessAgentPreview(group, pane: pane)
        } else {
            terminalPanePreview(group, pane: pane)
        }
    }

    private func panelessAgentPreview(_ group: CommandPaletteSwitcherGroup, pane: CommandPaletteSwitcherPane) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            crumb(group)
            CommandPaletteHighlightedText(text: pane.label, query: query)
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
            Text("This agent has no pane on this Mac, so there is nothing to show or focus.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            details([
                ("Team", pane.agent?.teamName),
                ("CLI", pane.agent?.provider),
                ("Host", pane.host.isLocal || pane.host.isDetached ? nil : pane.host.label)
            ])
        }
    }

    private func terminalPanePreview(_ group: CommandPaletteSwitcherGroup, pane: CommandPaletteSwitcherPane) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            crumb(group)
            CommandPaletteHighlightedText(text: pane.label, query: query)
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
            contentMinimap(group, highlightedPanelId: pane.id)
            if !pane.isBrowser {
                outputBox(caption: nil)
            }
            details([
                ("Folder", pane.directory),
                ("Branch", pane.branch),
                ("Ports", pane.ports.isEmpty ? nil : pane.ports.map { ":\($0)" }.joined(separator: "  "))
            ])
            if group.isDetached { detachedHint(group) }
        }
    }

    private func workspacePreview(_ group: CommandPaletteSwitcherGroup) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            crumb(group)
            CommandPaletteHighlightedText(text: group.name, query: query)
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
            if group.isAgentDirectory {
                details([("Agents", "\(group.panes.count)")])
            } else {
                contentMinimap(group, highlightedPanelId: group.previewPaneId)
                if let previewPane = group.previewPaneId.flatMap({ id in group.panes.first { $0.id == id } }) {
                    outputBox(caption: group.panes.count > 1 ? previewPane.label : nil)
                }
                details([
                    ("Panes", "\(group.panes.count)"),
                    ("Window", group.windowLabel)
                ])
                if group.isDetached { detachedHint(group) }
            }
        }
    }

    /// Shells no pane shows: say what the keys do, since a detached row does
    /// not switch anywhere.
    private func detachedHint(_ group: CommandPaletteSwitcherGroup) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                CommandPaletteKeyCap(key: "↵")
                Text(group.commandId == CommandPaletteSwitcherModel.detachedGroupCommandId(groupID: "idle")
                    ? "Restore the selected shell as a workspace"
                    : "Restore as workspace")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 4) {
                CommandPaletteKeyCap(key: "⌥↵")
                Text("Show the selected shell in this workspace")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func hostPreview(_ host: CommandPaletteSwitcherHost) -> some View {
        let members = groups.filter { $0.host.key == host.key }
        return VStack(alignment: .leading, spacing: 12) {
            Text(host.isLocal ? "This computer" : host.isDetached ? "Running with no pane" : "Remote host")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Circle()
                    .fill(CommandPaletteSwitcherColors.color(for: host))
                    .frame(width: 10, height: 10)
                Text(host.label)
                    .font(.system(size: 17, weight: .semibold))
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 10)], alignment: .leading, spacing: 10) {
                ForEach(members) { group in
                    VStack(alignment: .leading, spacing: 4) {
                        CommandPaletteMinimap(group: group, size: CGSize(width: 110, height: 62), highlightedPanelId: nil, highlightAll: false)
                        Text(group.name)
                            .font(.system(size: 12))
                            .lineLimit(1)
                        Text("\(group.panes.count) \(group.panes.count == 1 ? "pane" : "panes")\(group.isCurrent ? " · Current" : "")")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            HStack(spacing: 4) {
                CommandPaletteKeyCap(key: "↵")
                Text("Show only this host")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func details(_ rows: [(String, String?)]) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
            ForEach(rows, id: \.0) { label, value in
                GridRow {
                    Text(label)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    if let value, !value.isEmpty {
                        CommandPaletteHighlightedText(text: value, query: query)
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text("—")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
