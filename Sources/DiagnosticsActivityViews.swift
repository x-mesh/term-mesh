import AppKit
import SwiftUI

// What the Activity window used to show, now hosted by Diagnostics sections:
// the remote-work log under Live and the peer connections under Topology.
// Their buttons act only when the user clicks them; Diagnostics' own checks
// and debug RPCs stay read-only.

struct ActivityEmptyState: View {
    let text: LocalizedStringKey

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Logs

private enum ActivityLogFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case problems = "Warnings & Errors"

    var id: String { rawValue }
}

/// The remote-work log of the whole app, newest first.
struct ActivityLogView: View {
    /// Copied text leaves the app, so it passes the Diagnostics redactor.
    let redact: (String) -> String
    @ObservedObject private var buffer = RemoteWorkLogBuffer.shared
    @State private var filter: ActivityLogFilter = .all
    @State private var query = ""
    @State private var level = RemoteWorkLog.level
    @State private var selectedIDs = Set<UInt64>()
    @State private var selectionAnchor: UInt64?

    /// Rows laid out at once. The buffer holds 2000 and the file keeps
    /// everything; past this a filter or the file is the better tool.
    private static let visibleLimit = 500

    private var matching: [RemoteWorkLogEntry] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        return buffer.entries.reversed().filter { entry in
            (filter == .all || entry.severity != .info)
                && (needle.isEmpty || entry.message.localizedCaseInsensitiveContains(needle))
        }
    }

    var body: some View {
        let entries = matching
        let visible = Array(entries.prefix(Self.visibleLimit))
        VStack(spacing: 0) {
            // Diagnostics leaves about 600pt for this row at its minimum
            // width; an HStack alone refuses to compress, so wrap to two rows.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    filterControls(entries: entries, visible: visible)
                    Spacer()
                    actionControls(entries: entries)
                }
                VStack(alignment: .leading, spacing: 6) {
                    filterControls(entries: entries, visible: visible)
                    HStack(spacing: 8) {
                        Spacer()
                        actionControls(entries: entries)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            Divider()

            if visible.isEmpty {
                ActivityEmptyState(
                    text: buffer.entries.isEmpty ? "Nothing logged yet." : "No line matches."
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(visible) { entry in
                            row(entry, ordered: visible)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .onChange(of: buffer.entries.first?.id) { _, _ in
            // Lines leave the buffer from the old end; drop what left with them.
            let live = Set(buffer.entries.map(\.id))
            selectedIDs.formIntersection(live)
            if let selectionAnchor, !live.contains(selectionAnchor) {
                self.selectionAnchor = nil
            }
        }
        .accessibilityIdentifier("diagnostics.live.log")
    }

    private func filterControls(entries: [RemoteWorkLogEntry], visible: [RemoteWorkLogEntry]) -> some View {
        HStack(spacing: 8) {
            Picker("", selection: $filter) {
                ForEach(ActivityLogFilter.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("diagnostics.live.log.filter")
            TextField("Filter", text: $query)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(minWidth: 140, maxWidth: 220)
                .accessibilityIdentifier("diagnostics.live.log.query")
            (entries.count > visible.count
                 ? Text("\(visible.count) of \(entries.count)")
                 : Text("\(entries.count) line(s)"))
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func actionControls(entries: [RemoteWorkLogEntry]) -> some View {
        HStack(spacing: 8) {
            Picker("", selection: $level) {
                ForEach(RemoteWorkLogLevel.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 84)
            .help("How much the remote-work path reports here. The log file keeps everything.")
            .onChange(of: level) { WorkspaceRetrievalStore.setLogLevel($1) }
            Button("Copy Selected") {
                copy(entries.filter { selectedIDs.contains($0.id) })
            }
            .controlSize(.small)
            .disabled(selectedIDs.isEmpty)
            .help("Click rows to select them; use Command-click or Shift-click for multiple rows.")
            .accessibilityIdentifier("diagnostics.live.log.copySelected")
            Button("Copy All") { copy(entries) }
                .controlSize(.small)
                .disabled(entries.isEmpty)
                .accessibilityIdentifier("diagnostics.live.log.copyAll")
            // Clears what is on screen, not the file behind Reveal Log.
            Button("Clear") {
                buffer.clear()
                selectedIDs.removeAll()
                selectionAnchor = nil
            }
            .controlSize(.small)
            .disabled(buffer.entries.isEmpty)
            .help("Clear the lines shown here. The log file keeps them.")
            .accessibilityIdentifier("diagnostics.live.log.clear")
            Button("Reveal Log") {
                NSWorkspace.shared.selectFile(RemoteWorkLog.path, inFileViewerRootedAtPath: "")
            }
            .controlSize(.small)
            .help(RemoteWorkLog.path)
        }
    }

    // Rows are buttons, not selectable text: dragging across a selectable
    // `Text` this long pinned the main thread (#321).
    private func row(_ entry: RemoteWorkLogEntry, ordered: [RemoteWorkLogEntry]) -> some View {
        Button {
            let modifiers = NSEvent.modifierFlags
            let update = RetrievalActivitySelection.updating(
                current: selectedIDs,
                clicked: entry.id,
                ordered: ordered.map(\.id),
                anchor: selectionAnchor,
                extendsRange: modifiers.contains(.shift),
                toggles: modifiers.contains(.command)
            )
            selectedIDs = update.selected
            selectionAnchor = update.anchor
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: Self.icon(for: entry.severity))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Self.color(for: entry.severity))
                    .accessibilityLabel(entry.severity.rawValue.capitalized)
                Text(entry.date.formatted(date: .omitted, time: .standard))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(entry.message)
                    .font(.system(size: 11))
                    .foregroundStyle(Self.color(for: entry.severity))
                    .fixedSize(horizontal: false, vertical: true)
                if entry.repeatCount > 1 {
                    Text("×\(entry.repeatCount)")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                selectedIDs.contains(entry.id) ? Color.accentColor.opacity(0.18) : Color.clear,
                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Copy Line") { copy([entry]) }
        }
        .accessibilityAddTraits(selectedIDs.contains(entry.id) ? .isSelected : [])
    }

    /// Oldest first, the order a log is read in.
    private func copy(_ entries: [RemoteWorkLogEntry]) {
        let text = entries.reversed().map { entry in
            let stamp = entry.date.formatted(date: .omitted, time: .standard)
            let repeats = entry.repeatCount > 1 ? " ×\(entry.repeatCount)" : ""
            return "\(stamp)  [\(entry.severity.rawValue.uppercased())] \(entry.message)\(repeats)"
        }.joined(separator: "\n")
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(redact(text), forType: .string)
    }

    private static func icon(for severity: RemoteWorkLogSeverity) -> String {
        switch severity {
        case .info: "circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    private static func color(for severity: RemoteWorkLogSeverity) -> Color {
        switch severity {
        case .info: .primary
        case .warning: .orange
        case .error: .red
        }
    }
}

// MARK: - Connections

/// The AppKit tables `PeerConnectionsController` owns.
struct ActivityConnectionsView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let host = NSView()
        let content = PeerConnectionsController.shared.contentView
        content.removeFromSuperview()
        content.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: host.topAnchor),
            content.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: host.trailingAnchor),
        ])
        return host
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
