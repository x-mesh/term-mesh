import AppKit
import Combine
import SwiftUI

@MainActor
final class DiagnosticsWindowController: NSWindowController, NSWindowDelegate {
    static let shared = DiagnosticsWindowController()

    enum Section: String, CaseIterable, Identifiable {
        case overview
        case live
        case topology
        case history
        case investigate

        var id: String { rawValue }

        var title: String {
            switch self {
            case .overview: "Overview"
            case .live: "Live"
            case .topology: "Topology"
            case .history: "History"
            case .investigate: "Investigate"
            }
        }

        init?(key: String) {
            self.init(rawValue: key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }

        /// Where a tab of the former Activity window now lives, for
        /// `debug.activity.show` callers written against it.
        init?(legacyActivityTab key: String) {
            switch key {
            case "logs": self = .live
            case "connections": self = .topology
            case "remote_work": self = .history
            case "diagnostics": self = .overview
            default: return nil
            }
        }
    }

    let model: DiagnosticsWindowModel

    private init() {
        let center = DiagnosticCenter()
        model = DiagnosticsWindowModel(
            center: center,
            inputFocusProvider: InputFocusDiagnosticProvider(),
            sampledProviders: [
                RelayConnectionDiagnostics.makeProvider(center: center),
                SurfaceRenderDiagnostics.makeProvider(center: center),
                ProcessResourceDiagnostics.makeProvider(center: center),
            ]
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Diagnostics"
        window.identifier = NSUserInterfaceItemIdentifier("term-mesh.diagnostics")
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 800, height: 600)
        window.setFrameAutosaveName("term-mesh.diagnostics")
        window.center()
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: DiagnosticsWindowView(model: model))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @discardableResult
    func show(section: Section? = nil) -> [String: Any] {
        if let section { model.selectedSection = section }
        model.adoptSelectedWorkspace()
        model.center.setVisible(true)
        model.refresh()
        window?.makeKeyAndOrderFront(nil)
        return model.debugSnapshot(window: window)
    }

    func setSection(_ section: Section) {
        model.selectedSection = section
    }

    func setFrame(width: CGFloat, height: CGFloat) {
        guard width >= 800, height >= 600 else { return }
        window?.setContentSize(NSSize(width: width, height: height))
    }

    func windowWillClose(_ notification: Notification) {
        model.center.setVisible(false)
        PeerConnectionsController.shared.deactivate()
    }

    // The main window changes its selection without telling this one, and
    // reopening the window does not re-run the Topology section's `onAppear`.
    func windowDidBecomeKey(_ notification: Notification) {
        model.adoptSelectedWorkspace()
        if model.selectedSection == .topology { PeerConnectionsController.shared.activate() }
    }
}

@MainActor
final class DiagnosticsWindowModel: ObservableObject {
    @Published var selectedSection: DiagnosticsWindowController.Section = .overview
    @Published private(set) var lastExportError: String?
    /// The workspace History acts on: the one selected in the main window
    /// when Diagnostics was last brought up. Held weakly so an open
    /// Diagnostics window never keeps a closed workspace alive.
    @Published private(set) var workspaceID: UUID?
    private(set) weak var workspace: Workspace?

    let center: DiagnosticCenter
    let inputFocusProvider: InputFocusDiagnosticProvider
    let sampledProviders: [SampledDiagnosticProvider]
    private var cancellables = Set<AnyCancellable>()

    init(
        center: DiagnosticCenter,
        inputFocusProvider: InputFocusDiagnosticProvider,
        sampledProviders: [SampledDiagnosticProvider] = []
    ) {
        self.center = center
        self.inputFocusProvider = inputFocusProvider
        self.sampledProviders = sampledProviders
        for provider in sampledProviders {
            provider.objectWillChange
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
        }
        center.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        inputFocusProvider.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // History's view holds its workspace strongly, so a workspace closed
        // while History is on screen would otherwise stay alive and shown.
        NotificationCenter.default.publisher(for: .peerWorkspaceDidClose)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                guard let id = note.userInfo?["workspaceID"] as? UUID else { return }
                self?.workspaceDidClose(id)
            }
            .store(in: &cancellables)
    }

    var recording: Bool { inputFocusProvider.status.state == .recording }

    var hasFindings: Bool { !center.signatures.isEmpty }

    func providerIsAvailable(_ id: String) -> Bool {
        id == inputFocusProvider.id || sampledProvider(id)?.isImplemented == true
    }

    func providerUnavailableReason(_ id: String) -> String? {
        guard !providerIsAvailable(id) else { return nil }
        guard let provider = sampledProvider(id) else { return "This provider does not exist." }
        return "\(provider.title) is not implemented yet."
    }

    func sampledProvider(_ id: String) -> SampledDiagnosticProvider? {
        sampledProviders.first { $0.id == id }
    }

    var overviewState: String {
        if hasFindings { return "Problem found" }
        if center.evidence.contains(where: { $0.state == .unknown }) { return "Unknown" }
        return "No known problem"
    }

    func adoptSelectedWorkspace() {
        adopt(AppDelegate.shared?.tabManager?.selectedWorkspace)
    }

    func adopt(_ selected: Workspace?) {
        workspace = selected
        workspaceID = selected?.id
    }

    /// Moves History off a workspace that just closed: to the workspace the
    /// main window selected instead, or to none.
    func workspaceDidClose(_ id: UUID) {
        workspaceDidClose(id, selectedAfterClose: AppDelegate.shared?.tabManager?.selectedWorkspace)
    }

    func workspaceDidClose(_ id: UUID, selectedAfterClose next: Workspace?) {
        guard id == workspaceID else { return }
        adopt(next?.id == id ? nil : next)
    }

    func redactForCopy(_ text: String) -> String { center.redactForCopy(text) }

    func refresh() {
        center.refreshLocalSnapshot()
        inputFocusProvider.refresh()
        sampledProviders.forEach { $0.refresh() }
    }

    func startInputFocus() { inputFocusProvider.start() }
    func stopInputFocus() { inputFocusProvider.stop() }
    func previewInputFocus() -> String { inputFocusProvider.previewTail() }

    func deleteInputFocus() -> DiagnosticTraceDeleteResult {
        inputFocusProvider.delete()
    }

    func exportInputFocus(to url: URL) -> Bool {
        do {
            try inputFocusProvider.export(to: url)
            lastExportError = nil
            return true
        } catch {
            lastExportError = error.localizedDescription
            return false
        }
    }

    func start(id: String) { sampledProvider(id)?.start() }
    func stop(id: String) { sampledProvider(id)?.stop() }

    func preview(id: String) -> String { sampledProvider(id)?.previewTail() ?? "" }

    @discardableResult
    func delete(id: String) -> DiagnosticTraceDeleteResult? { sampledProvider(id)?.delete() }

    func export(id: String, to url: URL) -> Bool {
        guard let provider = sampledProvider(id) else { return false }
        do {
            try provider.export(to: url)
            lastExportError = nil
            return true
        } catch {
            lastExportError = error.localizedDescription
            return false
        }
    }

    func safeSnapshotText() -> String { center.exportText() }

    func copySafeSnapshot() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(safeSnapshotText(), forType: .string)
    }

    var inputFocusEventCountText: String {
        String(inputFocusProvider.status.eventCount)
    }

    var inputFocusBytesText: String {
        ByteCountFormatter.string(
            fromByteCount: Int64(inputFocusProvider.status.bytesWritten),
            countStyle: .file
        )
    }

    func debugSnapshot(window: NSWindow?) -> [String: Any] {
        let frame = window?.contentView?.bounds ?? .zero
        let topologyResources = center.topologyRows.compactMap { row -> [String: Any]? in
            guard row.kind == .peer, row.edgeDetail != nil else { return nil }
            return [
                "detail": row.detail,
                "edge_detail": row.edgeDetail ?? NSNull(),
            ]
        }
        let relayWorkspaces = center.topologyRows.filter {
            $0.kind == .workspace && $0.id.hasPrefix("relay-workspace:")
        }
        let relaySurfaces = center.topologyRows.filter {
            $0.kind == .surface && $0.id.hasPrefix("relay-surface:")
        }
        return [
            "visible": window?.isVisible ?? false,
            "section": selectedSection.rawValue,
            "overview_state": overviewState,
            "finding_count": center.signatures.count,
            "evidence_count": center.evidence.count,
            "unknown_count": center.evidence.filter { $0.state == .unknown }.count,
            "provider": [
                "id": inputFocusProvider.id,
                "state": inputFocusProvider.status.state.rawValue,
                "event_count": inputFocusProvider.status.eventCount,
                "bytes_written": inputFocusProvider.status.bytesWritten,
                "external_recording": inputFocusProvider.status.externalRecording,
            ],
            "providers": [[
                "id": inputFocusProvider.id,
                "implemented": true,
                "state": inputFocusProvider.status.state.rawValue,
                "event_count": inputFocusProvider.status.eventCount,
                "bytes_written": inputFocusProvider.status.bytesWritten,
            ]] + sampledProviders.map { provider -> [String: Any] in
                [
                    "id": provider.id,
                    "implemented": provider.isImplemented,
                    "state": provider.status.state.rawValue,
                    "event_count": provider.status.eventCount,
                    "bytes_written": provider.status.bytesWritten,
                ]
            },
            "frame": ["width": frame.width, "height": frame.height],
            "topology_count": center.topologyRows.count,
            "topology_edge_count": center.topologyRows.filter { $0.parentID != nil }.count,
            // Numeric, host-anonymous evidence only. Do not expose row IDs,
            // host names, socket paths, or surface titles through DEBUG RPC.
            "topology_resource_details": topologyResources,
            "topology_workspace_count": relayWorkspaces.count,
            "topology_unscoped_surface_count": relayWorkspaces
                .filter { $0.id.hasSuffix(":unscoped") }
                .reduce(0) { total, workspace in
                    total + relaySurfaces.filter { $0.parentID == workspace.id }.count
                },
            "topology_identified_surface_count": relaySurfaces
                .filter { $0.title.split(separator: "·").count >= 2 }.count,
            "live_sample_count": center.liveSamples.count,
            "history_has_workspace": workspace != nil,
        ]
    }
}
