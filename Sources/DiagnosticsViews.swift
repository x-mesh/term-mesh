import AppKit
import SwiftUI

struct DiagnosticsWindowView: View {
    @ObservedObject var model: DiagnosticsWindowModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                sidebar
                Divider()
                content
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 800, minHeight: 600)
        .onAppear { model.refresh() }
        .accessibilityIdentifier("diagnostics.window")
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Diagnostics")
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                Text("Health, live activity, history, and investigations for this app.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.recording {
                Label("Recording", systemImage: "record.circle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("diagnostics.recording")
            }
            Button { model.refresh() } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .controlSize(.small)
            .accessibilityIdentifier("diagnostics.refresh")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(DiagnosticsWindowController.Section.allCases) { section in
                Button { model.selectedSection = section } label: {
                    HStack(spacing: 9) {
                        Image(systemName: icon(for: section))
                            .frame(width: 17)
                        Text(LocalizedStringKey(section.title))
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        model.selectedSection == section
                            ? Color.accentColor.opacity(0.16)
                            : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .foregroundStyle(model.selectedSection == section ? .primary : .secondary)
                .accessibilityIdentifier("diagnostics.section.\(section.rawValue)")
            }
            Spacer()
            Divider()
            Text("Checks are read-only. Buttons act only when you click them.")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
        }
        .padding(12)
        .frame(width: 176, alignment: .topLeading)
    }

    @ViewBuilder
    private var content: some View {
        switch model.selectedSection {
        case .overview: OverviewDiagnosticsView(model: model)
        case .live: LiveDiagnosticsView(model: model)
        case .topology: TopologyDiagnosticsView(model: model)
        case .history: HistoryDiagnosticsView(model: model)
        case .investigate: InvestigateDiagnosticsView(model: model)
        }
    }

    private func icon(for section: DiagnosticsWindowController.Section) -> String {
        switch section {
        case .overview: "checkmark.shield"
        case .live: "waveform.path.ecg"
        case .topology: "point.3.connected.trianglepath.dotted"
        case .history: "clock.arrow.circlepath"
        case .investigate: "stethoscope"
        }
    }
}

private struct OverviewDiagnosticsView: View {
    @ObservedObject var model: DiagnosticsWindowModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                sectionTitle("What we found", subtitle: "The app only states a problem when its current evidence supports it.")
                HStack(spacing: 10) {
                    statusCard("Status", Text(LocalizedStringKey(model.overviewState)), model.hasFindings ? .orange : .secondary)
                    statusCard("Problems", Text(verbatim: "\(model.center.signatures.count)"), model.hasFindings ? .red : .green)
                    statusCard("Unknown", Text(verbatim: "\(model.center.evidence.filter { $0.state == .unknown }.count)"), .secondary)
                }
                if model.center.signatures.isEmpty {
                    infoCard(title: model.center.evidence.contains(where: { $0.state == .unknown }) ? "More evidence is needed" : "No known problem found", detail: model.center.evidence.contains(where: { $0.state == .unknown }) ? "Some checks have no live source yet. Inspect the evidence below before drawing a conclusion." : "The current app and daemon state does not match a known failure shape.")
                } else {
                    ForEach(model.center.signatures, id: \.id) { finding in
                        findingCard(finding)
                    }
                }
                sectionTitle("Evidence", subtitle: "These facts came from the current local snapshot and existing logs.")
                ForEach(model.center.evidence) { evidence in
                    EvidenceRow(evidence: evidence)
                }
                HStack {
                    Button("Copy Safe Snapshot") { model.copySafeSnapshot() }
                        .controlSize(.small)
                    Spacer()
                    Text("Updated \(model.center.lastUpdatedAt.formatted(date: .omitted, time: .standard))")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(22)
        }
        .accessibilityIdentifier("diagnostics.overview")
    }

    private func findingCard(_ finding: DiagnosticsSignature) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("Problem", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                Text("Evidence-backed")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Text(finding.summary)
                .font(.system(size: 14, weight: .medium))
            if let known = finding.knownIssue {
                Text(known.workaround)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.25)))
    }

    private func sectionTitle(_ title: LocalizedStringKey, subtitle: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 17, weight: .semibold, design: .rounded))
            Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private func statusCard(_ title: LocalizedStringKey, _ value: Text, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
            value.font(.system(size: 18, weight: .semibold, design: .rounded)).foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
    }

    private func infoCard(title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 14, weight: .medium))
            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct EvidenceRow: View {
    let evidence: DiagnosticsEvidence

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(evidence.title).font(.system(size: 12, weight: .medium))
                Text(evidence.detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            Text(stateLabel)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(color)
        }
        .padding(.vertical, 7)
        .accessibilityIdentifier("diagnostics.evidence.\(evidence.id)")
    }

    private var stateLabel: LocalizedStringKey {
        switch evidence.state {
        case .observed: "Observed"
        case .problem: "Problem"
        case .unknown: "Unknown"
        }
    }

    private var icon: String {
        switch evidence.state {
        case .observed: "checkmark.circle.fill"
        case .problem: "xmark.circle.fill"
        case .unknown: "questionmark.circle.fill"
        }
    }

    private var color: Color {
        switch evidence.state {
        case .observed: .green
        case .problem: .red
        case .unknown: .secondary
        }
    }
}

private struct LiveDiagnosticsView: View {
    @ObservedObject var model: DiagnosticsWindowModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Live").font(.system(size: 22, weight: .semibold, design: .rounded))
                Text("A rolling view of existing activity, daemon logs, and detected problems. No new remote measurement starts here.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    metric("Relay panes", value: Text("\(model.center.liveSummary.liveRelayCount)/\(model.center.liveSummary.relayPaneCount) live"), color: .green)
                    metric("Delivered", value: Text(verbatim: bytes(model.center.liveSummary.relayBytesDelivered)), color: .cyan)
                    metric("Dropped", value: Text(verbatim: bytes(model.center.liveSummary.relayBytesDropped)), color: model.center.liveSummary.relayBytesDropped > 0 ? .red : .green)
                    metric("Output p95", value: latency(model.center.liveSummary.outputP95Ms), color: .purple)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Remote-work log").font(.system(size: 12, weight: .medium))
                    ActivityLogView(redact: model.redactForCopy)
                        .frame(height: 360)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.18)))
                }
                DiagnosticsTimeline(samples: model.center.liveSamples)
                    .frame(minHeight: 260)
                HStack(alignment: .top, spacing: 10) {
                    logCard(title: "Latest activity event", value: model.center.liveSummary.latestActivityEvent)
                    logCard(title: "Latest daemon event", value: model.center.liveSummary.latestDaemonEvent)
                }
                Text("Source: \(model.center.liveSummary.source) · updated \(model.center.lastUpdatedAt.formatted(date: .omitted, time: .standard))")
                    .font(.system(size: 10).monospacedDigit()).foregroundStyle(.tertiary)
            }
            .padding(22)
        }
        .accessibilityIdentifier("diagnostics.live")
    }

    private func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file)
    }

    private func latency(_ value: Double?) -> Text {
        value.map { Text(verbatim: String(format: "%.1f ms", $0)) } ?? Text("Unavailable")
    }

    private func metric(_ title: LocalizedStringKey, value: Text, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 6, height: 6)
                Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            value.font(.system(size: 16, weight: .semibold, design: .rounded).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
    }

    private func logCard(title: LocalizedStringKey, value: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 12, weight: .medium))
            (value.map { Text(verbatim: $0) } ?? Text("Unavailable"))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(value == nil ? .secondary : .primary)
                .lineLimit(3)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct DiagnosticsTimeline: View {
    let samples: [DiagnosticsLiveSample]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Last 10 minutes").font(.system(size: 12, weight: .medium))
                Spacer()
                legend("Delivered Δ", .cyan)
                legend("Dropped Δ", .red)
                legend("Live panes", .green)
            }
            GeometryReader { proxy in
                let rect = CGRect(origin: .zero, size: proxy.size)
                Canvas { context, _ in
                    drawGrid(context: &context, rect: rect)
                    guard samples.count > 1 else { return }
                    let delivered = deltas(samples.map(\.relayBytesDelivered))
                    let dropped = deltas(samples.map(\.relayBytesDropped))
                    let live = samples.map { UInt64($0.liveRelayCount) }
                    let maximum: UInt64 = max(1, (delivered + dropped + live).max() ?? 1)
                    drawLine(context: &context, rect: rect, maximum: maximum, color: .cyan, values: delivered)
                    drawLine(context: &context, rect: rect, maximum: maximum, color: .red, values: dropped)
                    drawLine(context: &context, rect: rect, maximum: maximum, color: .green, values: live)
                }
                .overlay {
                    if samples.count < 2 {
                        VStack(spacing: 5) {
                            Image(systemName: "waveform.path.ecg")
                            Text("Waiting for the next refresh sample")
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(height: 205)
        }
        .padding(14)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.18)))
        .accessibilityIdentifier("diagnostics.live.timeline")
    }

    private func legend(_ title: LocalizedStringKey, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(title).font(.system(size: 9)).foregroundStyle(.secondary)
        }
    }

    private func drawGrid(context: inout GraphicsContext, rect: CGRect) {
        for index in 0...4 {
            let y = rect.minY + rect.height * CGFloat(index) / 4
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: y))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
            context.stroke(path, with: .color(.secondary.opacity(0.14)), lineWidth: 1)
        }
    }

    private func drawLine(
        context: inout GraphicsContext,
        rect: CGRect,
        maximum: UInt64,
        color: Color,
        values: [UInt64]
    ) {
        var path = Path()
        for (index, value) in values.enumerated() {
            let x = rect.minX + rect.width * CGFloat(index) / CGFloat(max(1, samples.count - 1))
            let y = rect.maxY - rect.height * CGFloat(value) / CGFloat(maximum)
            let point = CGPoint(x: x, y: y)
            index == 0 ? path.move(to: point) : path.addLine(to: point)
        }
        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
    }

    private func deltas(_ values: [UInt64]) -> [UInt64] {
        guard !values.isEmpty else { return [] }
        return values.enumerated().map { index, value in
            guard index > 0 else { return 0 }
            return value >= values[index - 1] ? value - values[index - 1] : 0
        }
    }
}

private struct TopologyDiagnosticsView: View {
    @ObservedObject var model: DiagnosticsWindowModel
    @ObservedObject private var connections = PeerConnectionsController.shared

    private static let pagePadding: CGFloat = 22

    // One page scroll and nothing inside it scrolls vertically: the graph,
    // the outline and the connection tables all take their content height.
    // A nested vertical scroll would trap the wheel.
    var body: some View {
        GeometryReader { proxy in
            let contentWidth = max(0, proxy.size.width - Self.pagePadding * 2)
            ScrollView(.vertical) {
                page(contentWidth: contentWidth)
                    .padding(Self.pagePadding)
                    .frame(width: proxy.size.width, alignment: .topLeading)
            }
        }
        .accessibilityIdentifier("diagnostics.topology")
    }

    private func page(contentWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Topology").font(.system(size: 22, weight: .semibold, design: .rounded))
            Text("Live ownership and reference relationships from the current snapshot.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            let rows = model.center.topologyRows
            if contentWidth < 980 {
                TopologyCompactOutline(rows: rows)
            } else {
                let height = TopologyGraphLayout.height(for: rows)
                TopologyGraph(
                    rows: rows, size: CGSize(width: contentWidth, height: height),
                    openSurface: { AppDelegate.shared?.revealPeerSurface(base64SurfaceID: $0) }
                )
                    .frame(width: contentWidth, height: height)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("Connections").font(.system(size: 14, weight: .semibold, design: .rounded))
                Text("Relays this app opened and panes other apps attached here.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .padding(.top, 4)
            ActivityConnectionsView()
                .frame(height: connections.contentHeight)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.2)))
                .onAppear { PeerConnectionsController.shared.activate() }
                .onDisappear { PeerConnectionsController.shared.deactivate() }
                .accessibilityIdentifier("diagnostics.topology.connections")
        }
    }
}

private struct TopologyCompactOutline: View {
    let rows: [DiagnosticsTopologyRow]
    @State private var expanded: Set<String> = []

    private var peers: [DiagnosticsTopologyRow] {
        rows.filter { $0.kind == .peer }
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(rows.filter { $0.kind == .app || $0.kind == .daemon }) { row in
                compactRow(row, inset: 0, reservesDisclosureSpace: true)
            }
            ForEach(peers) { peer in
                let peerChildren = rows.filter { $0.parentID == peer.id }
                let workspaces = peerChildren.filter { $0.kind == .workspace }
                let peerDisclosure = peerChildren.isEmpty ? nil : binding(for: peer.id)
                VStack(alignment: .leading, spacing: 2) {
                    compactRow(
                        peer, inset: 0, showTraffic: true,
                        disclosure: peerDisclosure, reservesDisclosureSpace: true
                    )
                    if peerDisclosure != nil, expanded.contains(peer.id) {
                    if workspaces.isEmpty {
                        ForEach(peerChildren) { child in
                            compactRow(child, inset: 18)
                        }
                    } else {
                        ForEach(workspaces) { workspace in
                            let surfaces = rows.filter { $0.parentID == workspace.id }
                            let workspaceDisclosure = surfaces.isEmpty ? nil : binding(for: workspace.id)
                            VStack(alignment: .leading, spacing: 2) {
                                compactRow(
                                    workspace, inset: 18,
                                    disclosure: workspaceDisclosure, reservesDisclosureSpace: true
                                )
                                if workspaceDisclosure != nil, expanded.contains(workspace.id) {
                                ForEach(surfaces) { surface in
                                    compactRow(surface, inset: 54)
                                }
                                }
                            }
                        }
                    }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.2)))
        .onAppear {
            guard expanded.isEmpty else { return }
            if let peer = peers.first(where: { $0.state == .observed }) {
                expanded.insert(peer.id)
                if let workspace = rows.first(where: { $0.parentID == peer.id && $0.kind == .workspace }) {
                    expanded.insert(workspace.id)
                }
            }
        }
        .accessibilityIdentifier("diagnostics.topology.outline")
    }

    private func binding(for id: String) -> Binding<Bool> {
        Binding(
            get: { expanded.contains(id) },
            set: { value in
                if value { expanded.insert(id) } else { expanded.remove(id) }
            }
        )
    }

    private func compactRow(
        _ row: DiagnosticsTopologyRow,
        inset: CGFloat,
        showTraffic: Bool = false,
        disclosure: Binding<Bool>? = nil,
        reservesDisclosureSpace: Bool = false
    ) -> some View {
        let hasDisclosureColumn = disclosure != nil || reservesDisclosureSpace
        let detailInset: CGFloat = hasDisclosureColumn ? 29 : 13
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if let disclosure {
                    Button {
                        disclosure.wrappedValue.toggle()
                    } label: {
                        Image(systemName: disclosure.wrappedValue ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 10, height: 12)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(disclosure.wrappedValue ? Text("Collapse \(row.title)") : Text("Expand \(row.title)"))
                } else if reservesDisclosureSpace {
                    Color.clear.frame(width: 10, height: 12)
                }
                Circle().fill(color(for: row.state)).frame(width: 7, height: 7)
                Text(row.title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if row.versionDiffers { TopologyVersionDiffersBadge() }
                Text(stateLabel(row))
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(color(for: row.state))
            }
            Text(row.detail)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .padding(.leading, detailInset)
            if let version = row.version {
                TopologyVersionLine(version: version, differs: row.versionDiffers)
                    .padding(.leading, detailInset)
            }
            if showTraffic, let traffic = row.edgeDetail {
                Text("NET  \(traffic.replacingOccurrences(of: "host net ", with: ""))")
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.09), in: Capsule())
                    .padding(.leading, detailInset)
            }
        }
        .padding(.leading, inset)
        .padding(.vertical, 5)
        .accessibilityIdentifier("diagnostics.topology.compact.\(row.id)")
    }

    private func color(for state: DiagnosticsTopologyState) -> Color {
        switch state {
        case .observed: .green
        case .problem: .red
        case .unknown: .secondary
        }
    }

    private func stateLabel(_ row: DiagnosticsTopologyRow) -> LocalizedStringKey {
        if row.relayHealth == "pending" { return "NOT OPENED" }
        if row.relayHealth == "starting" { return "STARTING" }
        if row.kind == .peer, row.detail.contains("attached"), row.state == .observed {
            return "LIVE RELAY"
        }
        if row.id == "saved-profiles" { return "SAVED ONLY" }
        switch row.state {
        case .observed: return "OBSERVED"
        case .problem: return "PROBLEM"
        case .unknown: return "UNKNOWN"
        }
    }
}

private struct TopologyVersionLine: View {
    let version: String
    let differs: Bool

    var body: some View {
        Text(verbatim: version)
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundStyle(differs ? Color.orange : Color.secondary)
            .lineLimit(1)
    }
}

/// A version that differs from this app's is not by itself a failure,
/// so this stays out of the red problem state.
private struct TopologyVersionDiffersBadge: View {
    var body: some View {
        Text("VERSION DIFFERS")
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(.orange)
            .help(Text("This process runs a different version than this app."))
    }
}

/// The graph's height comes from its tallest column, so a column of many
/// surfaces gets room for every node instead of overlapping in the viewport.
enum TopologyGraphLayout {
    static let minimumHeight: CGFloat = 360
    /// Node with title, two detail lines and the version line, plus the gap.
    static let versionedNodePitch: CGFloat = 104
    /// Node with title and two detail lines, plus the gap.
    static let plainNodePitch: CGFloat = 76
    static let nodeWidth: CGFloat = 152
    /// Keeps a dragged node's top and title inside the graph.
    static let nodeDragMargin: CGFloat = 32
    private static let sideMargin: CGFloat = 16
    private static let plainGap: CGFloat = 44
    /// Wide enough for a `host net ↓123 KB/s ↑458 KB/s` label between two columns.
    private static let labelledGap: CGFloat = 156

    /// Node centers. Columns are laid out from fixed widths, and a column
    /// whose edges carry a label gets a wider gap, so labels never sit on nodes.
    static func positions(for rows: [DiagnosticsTopologyRow], size: CGSize) -> [String: CGPoint] {
        let levels = Dictionary(grouping: rows, by: level(of:))
        let maxLevel = max(1, levels.keys.max() ?? 1)
        let gaps = (0..<maxLevel).map { index -> CGFloat in
            (levels[index + 1] ?? []).contains { $0.edgeDetail != nil } ? labelledGap : plainGap
        }
        let needed = nodeWidth * CGFloat(maxLevel + 1) + gaps.reduce(0, +)
        let spare = max(0, size.width - sideMargin * 2 - needed) / CGFloat(maxLevel)
        var centers: [CGFloat] = []
        var left = sideMargin
        for depth in 0...maxLevel {
            centers.append(left + nodeWidth / 2)
            left += nodeWidth + (depth < maxLevel ? gaps[depth] + spare : 0)
        }
        var result: [String: CGPoint] = [:]
        for (depth, nodes) in levels {
            for (index, row) in nodes.enumerated() {
                result[row.id] = CGPoint(
                    x: centers[depth],
                    y: size.height * CGFloat(index + 1) / CGFloat(nodes.count + 1)
                )
            }
        }
        return result
    }

    static func level(of row: DiagnosticsTopologyRow) -> Int {
        switch row.kind {
        case .app: 0
        case .daemon, .peer: 1
        case .workspace: 2
        case .surface: 3
        }
    }

    static func height(for rows: [DiagnosticsTopologyRow]) -> CGFloat {
        let levels = Dictionary(grouping: rows, by: level(of:))
        let tallest = levels.values.map { nodes -> CGFloat in
            let pitch = nodes.contains { $0.version != nil || $0.versionDiffers }
                ? versionedNodePitch : plainNodePitch
            // Positions divide the height into count + 1 gaps.
            return CGFloat(nodes.count + 1) * pitch
        }.max() ?? 0
        return max(minimumHeight, tallest)
    }
}

private struct TopologyGraph: View {
    let rows: [DiagnosticsTopologyRow]
    let size: CGSize
    var openSurface: (String) -> Void = { _ in }
    /// Manual displacement from the computed position, kept per node id so a
    /// node the reader moved stays put when rows refresh.
    @State private var offsets: [String: CGSize] = [:]
    @State private var dragOrigin: (id: String, offset: CGSize)?

    private static let spaceName = "diagnostics.topology.space"

    private func basePoints() -> [String: CGPoint] {
        TopologyGraphLayout.positions(for: rows, size: size)
    }

    private func current(_ id: String, base: [String: CGPoint]) -> CGPoint? {
        guard let point = base[id] else { return nil }
        let offset = offsets[id] ?? .zero
        return CGPoint(x: point.x + offset.width, y: point.y + offset.height)
    }

    private func drag(_ row: DiagnosticsTopologyRow, translation: CGSize, base: CGPoint) {
        if dragOrigin?.id != row.id {
            dragOrigin = (row.id, offsets[row.id] ?? .zero)
        }
        guard let origin = dragOrigin?.offset else { return }
        let halfWidth = TopologyGraphLayout.nodeWidth / 2
        let halfHeight = TopologyGraphLayout.nodeDragMargin
        let x = min(max(base.x + origin.width + translation.width, halfWidth), size.width - halfWidth)
        let y = min(max(base.y + origin.height + translation.height, halfHeight), size.height - halfHeight)
        offsets[row.id] = CGSize(width: x - base.x, height: y - base.y)
    }

    var body: some View {
        let base = basePoints()
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .textBackgroundColor))
            Canvas { context, _ in
                for row in rows {
                    guard let parentID = row.parentID,
                          let start = current(parentID, base: base),
                          let end = current(row.id, base: base) else { continue }
                    let half = TopologyGraphLayout.nodeWidth / 2
                    var path = Path()
                    path.move(to: CGPoint(x: start.x + half, y: start.y))
                    let midpoint = (start.x + end.x) / 2
                    path.addCurve(
                        to: CGPoint(x: end.x - half, y: end.y),
                        control1: CGPoint(x: midpoint, y: start.y),
                        control2: CGPoint(x: midpoint, y: end.y)
                    )
                    context.stroke(
                        path,
                        with: .color(row.state == .problem ? .red.opacity(0.72) : .secondary.opacity(0.32)),
                        style: StrokeStyle(lineWidth: row.state == .problem ? 2 : 1.2, dash: row.state == .problem ? [6, 4] : [])
                    )
                }
            }
            ForEach(rows) { row in
                if let point = current(row.id, base: base), let origin = base[row.id] {
                    node(row)
                        .position(point)
                        .gesture(
                            DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.spaceName))
                                .onChanged { drag(row, translation: $0.translation, base: origin) }
                                .onEnded { _ in dragOrigin = nil }
                        )
                }
            }
            // Labels sit above the nodes so a node never hides them.
            ForEach(rows) { row in
                if let detail = row.edgeDetail, let parentID = row.parentID,
                   let start = current(parentID, base: base), let end = current(row.id, base: base) {
                    Text(detail)
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Color(nsColor: .textBackgroundColor).opacity(0.92), in: RoundedRectangle(cornerRadius: 4))
                        .fixedSize()
                        .position(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2 - 8)
                        .allowsHitTesting(false)
                }
            }
        }
        .coordinateSpace(name: Self.spaceName)
        .overlay(alignment: .topTrailing) {
            if !offsets.isEmpty {
                Button("Reset Layout") { offsets = [:] }
                    .controlSize(.small)
                    .padding(8)
                    .accessibilityIdentifier("diagnostics.topology.reset-layout")
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.2)))
        .transaction { $0.animation = nil }
        .accessibilityIdentifier("diagnostics.topology.graph")
    }

    private func node(_ row: DiagnosticsTopologyRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: icon(for: row.kind))
                    .foregroundStyle(color(for: row.state))
                Text(row.title).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 2)
                Text(stateLabel(row))
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(color(for: row.state))
            }
            Text(row.detail)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if let version = row.version {
                TopologyVersionLine(version: version, differs: row.versionDiffers)
            }
            if row.versionDiffers { TopologyVersionDiffersBadge() }
            if row.relayHealth == "pending", let surfaceID = row.peerSurfaceID {
                Button("Open Pane") { openSurface(surfaceID) }
                    .controlSize(.mini)
                    .help("Select the pane so its relay starts.")
                    .accessibilityIdentifier("diagnostics.topology.open.\(row.id)")
            }
        }
        .padding(9)
        .frame(width: 152, alignment: .topLeading)
        .frame(minHeight: 58, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(color(for: row.state).opacity(row.state == .problem ? 0.7 : 0.22)))
        .help("\(row.title)\n\(row.detail)")
        .accessibilityIdentifier("diagnostics.topology.\(row.id)")
    }

    private func icon(for kind: DiagnosticsTopologyKind) -> String {
        switch kind {
        case .app: "macwindow"
        case .daemon: "gearshape.2"
        case .peer: "server.rack"
        case .workspace: "folder"
        case .surface: "rectangle.split.3x1"
        }
    }

    private func color(for state: DiagnosticsTopologyState) -> Color {
        switch state {
        case .observed: .green
        case .problem: .red
        case .unknown: .secondary
        }
    }

    private func stateLabel(_ row: DiagnosticsTopologyRow) -> LocalizedStringKey {
        if row.relayHealth == "pending" { return "NOT OPENED" }
        if row.relayHealth == "starting" { return "STARTING" }
        if row.kind == .peer, row.detail.contains("attached"), row.state == .observed {
            return "LIVE RELAY"
        }
        if row.id == "saved-profiles" { return "SAVED ONLY" }
        switch row.state {
        case .observed: return "OBSERVED"
        case .problem: return "PROBLEM"
        case .unknown: return "UNKNOWN"
        }
    }
}

private struct HistoryDiagnosticsView: View {
    @ObservedObject var model: DiagnosticsWindowModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(LocalizedStringKey(DiagnosticsWindowController.Section.history.title))
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                Text("Checkpoints and incoming changes of the workspace selected in the main window.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .padding([.horizontal, .top], 22)
            .padding(.bottom, 12)
            Divider()
            if let workspace = model.workspace {
                ActivityRemoteWorkView(workspace: workspace)
                    .id(workspace.id)
            } else {
                ActivityEmptyState(text: "No workspace is selected.")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("diagnostics.history")
    }
}

private func diagnosticTraceStateLabel(_ state: DiagnosticTraceState) -> LocalizedStringKey {
    switch state {
    case .recording: "Recording"
    case .stopped: "Stopped"
    case .full: "Full"
    case .failed: "Failed"
    }
}

private func diagnosticTimeLimitText(minutes: Int) -> Text {
    Text("\(minutes) minutes")
}

/// Controls for one sampled provider, shaped like the Input & Focus card.
private struct SampledProviderCard: View {
    @ObservedObject var model: DiagnosticsWindowModel
    @ObservedObject var provider: SampledDiagnosticProvider

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(LocalizedStringKey(provider.symptom)).font(.system(size: 14, weight: .medium))
                    Text(LocalizedStringKey(provider.title)).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                Text(diagnosticTraceStateLabel(provider.status.state))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(provider.isRecording ? .red : .secondary)
            }
            HStack(spacing: 8) {
                if provider.isRecording {
                    Button("Stop") { model.stop(id: provider.id) }
                        .accessibilityIdentifier("diagnostics.\(provider.id).stop")
                } else {
                    Button("Start") { model.start(id: provider.id) }
                        .accessibilityIdentifier("diagnostics.\(provider.id).start")
                }
                Button("Preview") { _ = model.preview(id: provider.id) }
                    .disabled(provider.status.eventCount == 0)
                    .accessibilityIdentifier("diagnostics.\(provider.id).preview")
                Button("Export…") { export() }
                    .disabled(provider.status.eventCount == 0)
                    .accessibilityIdentifier("diagnostics.\(provider.id).export")
                Button("Delete Trace") { _ = model.delete(id: provider.id) }
                    .disabled(provider.status.eventCount == 0 && provider.status.bytesWritten == 0)
                    .accessibilityIdentifier("diagnostics.\(provider.id).delete")
            }
            HStack(spacing: 16) {
                stat("Events", value: String(provider.status.eventCount))
                stat("Bytes", value: ByteCountFormatter.string(
                    fromByteCount: Int64(provider.status.bytesWritten), countStyle: .file
                ))
                stat("Time limit", value: diagnosticTimeLimitText(minutes: Int(provider.duration / 60)))
            }
            if !provider.preview.isEmpty {
                Text(provider.preview)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                    .accessibilityIdentifier("diagnostics.\(provider.id).preview-text")
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private func stat(_ title: LocalizedStringKey, value: String) -> some View {
        stat(title, value: Text(verbatim: value))
    }

    private func stat(_ title: LocalizedStringKey, value: Text) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
            value.font(.system(size: 11, weight: .medium).monospacedDigit())
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "term-mesh-\(provider.id)-trace.log"
        let id = provider.id
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in _ = model.export(id: id, to: url) }
        }
    }
}

private struct InvestigateDiagnosticsView: View {
    @ObservedObject var model: DiagnosticsWindowModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Investigate").font(.system(size: 22, weight: .semibold, design: .rounded))
                Text("Choose the symptom you want to reproduce. Traces keep shapes and counts only, never typed text, paths, or host names.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                inputFocusCard
                ForEach(model.sampledProviders, id: \.id) { provider in
                    if provider.isImplemented {
                        SampledProviderCard(model: model, provider: provider)
                    } else {
                        unavailableCard(
                            title: LocalizedStringKey(provider.symptom),
                            detail: "\(Text(LocalizedStringKey(provider.title))) is not implemented yet."
                        )
                    }
                }
            }
            .padding(22)
        }
        .accessibilityIdentifier("diagnostics.investigate")
    }

    private var inputFocusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Korean text separates after switching input source")
                        .font(.system(size: 14, weight: .medium))
                    Text("Input & Focus")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                Text(diagnosticTraceStateLabel(model.inputFocusProvider.status.state))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(model.recording ? .red : .secondary)
            }
            HStack(spacing: 8) {
                if model.recording {
                    Button("Stop") { model.stopInputFocus() }
                        .accessibilityIdentifier("diagnostics.input-focus.stop")
                } else {
                    Button("Start") { model.startInputFocus() }
                        .accessibilityIdentifier("diagnostics.input-focus.start")
                }
                Button("Preview") { _ = model.previewInputFocus() }
                    .disabled(model.inputFocusProvider.status.eventCount == 0)
                    .accessibilityIdentifier("diagnostics.input-focus.preview")
                Button("Export…") { exportInputFocus() }
                    .disabled(model.inputFocusProvider.status.eventCount == 0)
                    .accessibilityIdentifier("diagnostics.input-focus.export")
                Button("Delete Trace") { _ = model.deleteInputFocus() }
                    .disabled(model.inputFocusProvider.status.eventCount == 0)
                    .accessibilityIdentifier("diagnostics.input-focus.delete")
            }
            HStack(spacing: 16) {
                label("Events", value: model.inputFocusEventCountText)
                label("Bytes", value: model.inputFocusBytesText)
                label("Time limit", value: diagnosticTimeLimitText(minutes: 10))
                if model.inputFocusProvider.status.externalRecording {
                    Label("External source active", systemImage: "exclamationmark.triangle")
                        .font(.system(size: 10)).foregroundStyle(.orange)
                }
            }
            if !model.inputFocusProvider.preview.isEmpty {
                Text(model.inputFocusProvider.preview)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                    .accessibilityIdentifier("diagnostics.input-focus.preview-text")
            }
        }
        .padding(14)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor.opacity(0.25)))
    }

    private func label(_ title: LocalizedStringKey, value: String) -> some View {
        label(title, value: Text(verbatim: value))
    }

    private func label(_ title: LocalizedStringKey, value: Text) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
            value.font(.system(size: 11, weight: .medium).monospacedDigit())
        }
    }

    private func unavailableCard(title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.slash").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            Text("Unavailable").font(.system(size: 10)).foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
    }

    private func exportInputFocus() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "term-mesh-input-focus-trace.log"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in _ = model.exportInputFocus(to: url) }
        }
    }
}
