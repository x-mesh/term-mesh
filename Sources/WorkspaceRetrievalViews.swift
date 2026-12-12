import AppKit
import SwiftUI
import Bonsplit

/// Selection math for the remote-work log rows. Kept separate from AppKit modifier
/// lookup so range/toggle behavior stays deterministic and unit-testable.
enum RetrievalActivitySelection {
    static func updating<ID: Hashable>(
        current: Set<ID>,
        clicked: ID,
        ordered: [ID],
        anchor: ID?,
        extendsRange: Bool,
        toggles: Bool
    ) -> (selected: Set<ID>, anchor: ID?) {
        if extendsRange,
           let anchor,
           let start = ordered.firstIndex(of: anchor),
           let end = ordered.firstIndex(of: clicked) {
            let range = Set(ordered[min(start, end)...max(start, end)])
            return (toggles ? current.union(range) : range, anchor)
        }
        if toggles {
            var next = current
            if !next.insert(clicked).inserted { next.remove(clicked) }
            return (next, clicked)
        }
        return ([clicked], clicked)
    }
}

/// Remote Work is mounted directly beside terminal surfaces. Use explicit
/// AppKit semantic colors rather than materials, which sample the terminal
/// underneath and can retain a dark tint after a light-mode appearance change.
private enum RetrievalChromePalette {
    static var panel: Color { Color(nsColor: .windowBackgroundColor) }
    static var elevated: Color { Color(nsColor: .controlBackgroundColor) }
    static var separator: Color { Color(nsColor: .separatorColor) }
}

struct WorkspaceRetrievalSidebarSection: View {
    let workspace: Workspace
    @ObservedObject private var store: WorkspaceRetrievalStore
    @Environment(TabManager.self) private var tabManager

    init(workspace: Workspace) {
        self.workspace = workspace
        self.store = workspace.retrievalStore
    }

    var body: some View {
        if store.visiblePresentations.contains(.sidebar), !store.listedPanes.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Label("Remote Work", systemImage: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.top, 7)

                ForEach(store.listedPanes) { pane in
                    Button {
                        store.selectedPaneID = pane.id
                        DiagnosticsWindowController.shared.show(section: .live)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: workspace.panels[pane.panelID] is AgentPanel ? "sparkle" : "terminal")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(pane.title)
                                    .font(.system(size: 11, weight: .medium))
                                    .lineLimit(1)
                                Text("\(pane.hostLabel) · \(pane.bindingRole == .linked ? "Linked" : lifetimeLabel(pane.lifetime))")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Circle()
                                .fill(pane.state == .running ? Color.green : Color.secondary)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(pane.title), \(pane.hostLabel), \(lifetimeLabel(pane.lifetime)), \(pane.state.rawValue)")
                    .contextMenu {
                        if pane.lifetime == .temporary {
                            Button("Keep Alive") {
                                workspace.promoteRemotePane(panelID: pane.panelID)
                            }
                        }
                        Menu("Link to Workspace") {
                            ForEach(workspace.remotePaneLinkTargets(among: tabManager.tabs)) { target in
                                Button(target.title) {
                                    Task { _ = await workspace.linkRemotePane(panelID: pane.panelID, to: target) }
                                }
                            }
                        }
                        .disabled(workspace.remotePaneLinkTargets(among: tabManager.tabs).isEmpty)
                        if pane.lifetime == .keepAlive || pane.bindingRole == .linked {
                            Button("Remove from Workspace") {
                                _ = workspace.closePanel(pane.panelID, force: true)
                            }
                        }
                        // Ending a host's agent belongs to its team or
                        // Project, not to a sidebar row.
                        if !(workspace.panels[pane.panelID] is AgentPanel) {
                            Divider()
                            Button("Terminate Remote Pane", role: .destructive) {
                                Task { await workspace.terminateRemotePane(panelID: pane.panelID) }
                            }
                        }
                    }
                }
            }
            .padding(.bottom, 6)
            .accessibilityIdentifier("retrieval.sidebar")
        }
    }

    private func lifetimeLabel(_ lifetime: RemotePaneLifetime) -> String {
        lifetime == .temporary ? "Temporary" : "Keep Alive"
    }
}

struct WorkspaceRetrievalChrome<Content: View>: View {
    let workspace: Workspace
    @ObservedObject private var store: WorkspaceRetrievalStore
    private let content: Content

    init(workspace: Workspace, @ViewBuilder content: () -> Content) {
        self.workspace = workspace
        self.store = workspace.retrievalStore
        self.content = content()
    }

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                // A failed remote-pane action (link, terminate) can land after
                // its menu is gone. It is the one thing that still claims space
                // here, and only while there is something to say.
                if let message = store.errorMessage, !store.listedPanes.isEmpty {
                    RetrievalErrorBanner(message: message) {
                        store.errorMessage = nil
                    }
                    .padding(.horizontal, PaneGapSettings.current)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if !store.listedPanes.isEmpty {
                    HStack {
                        Spacer()
                        RetrievalPresentationBar(store: store)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 34)
                }
            }
            .animation(.easeOut(duration: 0.18), value: store.visiblePresentations)
            .animation(.easeOut(duration: 0.18), value: store.errorMessage)
            .cardWindowBackground()
            // Safety pin: if any chrome row ever refuses to compress again,
            // it must not inflate the VStack and re-center the terminal row
            // over the Review Board. Hold the chrome to its slot, top-leading,
            // so an oversized row overflows trailing while the panes stay put.
            .frame(
                width: proxy.size.width,
                height: proxy.size.height,
                alignment: .topLeading
            )
        }
        .accessibilityIdentifier("retrieval.chrome")
    }
}

private struct RetrievalPresentationBar: View {
    @ObservedObject var store: WorkspaceRetrievalStore

    var body: some View {
        HStack(spacing: 2) {
            presentationButton(.sidebar, image: "sidebar.left")
            Button {
                DiagnosticsWindowController.shared.show(section: .live)
            } label: {
                Image(systemName: "stethoscope")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 26, height: 24)
            }
            .buttonStyle(.plain)
            .help("Open Diagnostics: the remote-work log")
            .accessibilityLabel("Open Diagnostics")
            .accessibilityIdentifier("retrieval.openDiagnostics")
        }
        .padding(3)
        .background(RetrievalChromePalette.elevated, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(RetrievalChromePalette.separator))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Remote Work presentations")
    }

    private func presentationButton(_ presentation: WorkspaceRetrievalPresentation, image: String) -> some View {
        Button {
            store.togglePresentation(presentation)
        } label: {
            Image(systemName: image)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 26, height: 24)
                .background(
                    store.visiblePresentations.contains(presentation)
                        ? Color.accentColor.opacity(0.2)
                        : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6)
                )
        }
        .buttonStyle(.plain)
        .help("Toggle \(presentation.rawValue.capitalized)")
        .accessibilityLabel("Toggle \(presentation.rawValue)")
        .accessibilityValue(store.visiblePresentations.contains(presentation) ? "Shown" : "Hidden")
    }
}

/// A failed remote-work action, shown where the workspace is.
struct RetrievalErrorBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Open Diagnostics") {
                DiagnosticsWindowController.shared.show(section: .live)
            }
            .controlSize(.small)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("retrieval.errorBanner")
    }
}
