// Phase E-5: lists every active peer federation relay window the app
// currently hosts, as the Connections list of the Diagnostics Topology section. It was a
// floating window of its own; next to the log it explains, one window serves
// both. Each row shows the
// host (SSH target if available, otherwise the peer name or local socket
// path), the connection type, the remote target title, the time the
// relay opened, and a Disconnect button.
//
// `PeerClientCoordinator.relaysDidChangeNotification` fires on every open /
// close so the table refreshes itself without polling.

import AppKit
import Bonsplit

/// NSButton carrying the stable `ObjectIdentifier` of the relay
/// controller it disconnects. The handler resolves the id back to a
/// live controller through `PeerClientCoordinator.disconnect(id:)`, so a
/// roster change between render and click can't make the button act
/// on the wrong controller — and the panel doesn't need to hold a
/// reference to the controller at all.
@MainActor
final class DisconnectButton: NSButton {
    var targetID: ObjectIdentifier?

    convenience init(targetID: ObjectIdentifier) {
        self.init(title: "Disconnect", target: nil, action: nil)
        self.targetID = targetID
        self.controlSize = .small
        self.bezelStyle = .rounded
        self.font = .systemFont(ofSize: 11)
    }
}

/// Carries the viewer machine's peer ID rather than a row index, so a list
/// that changed between render and click cannot disconnect the wrong machine.
@MainActor
final class InboundDisconnectButton: NSButton {
    var peerID: Data?
}

/// The Topology page scrolls as a whole and these tables only size to their
/// rows, so a vertical wheel over a table belongs to the page. Horizontal
/// wheels stay here because the columns can be wider than a narrow window.
@MainActor
final class PageScrollingTableScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), let next = nextResponder {
            next.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

@MainActor
final class PeerConnectionsController: NSObject, ObservableObject {
    static let shared = PeerConnectionsController()

    /// The two tables, for whoever hosts them.
    let contentView = NSView()
    /// The height that shows every row of both tables; the host sizes
    /// `contentView` to it.
    @Published private(set) var contentHeight: CGFloat = 0

    private var rows: [PeerRelayConnectionInfo] = []
    private var inboundRows: [PeerHostCoordinator.InboundConnectionRow] = []
    private var tableView: NSTableView!
    private var inboundTableView: NSTableView!
    private var outgoingHeight: NSLayoutConstraint!
    private var incomingHeight: NSLayoutConstraint!
    private var outgoingPlaceholder: NSTextField!
    private var incomingPlaceholder: NSTextField!
    private var sectionLabelHeight: CGFloat = 0
    private var refreshTimer: Timer?
    private var observerToken: NSObjectProtocol?
    private var inboundObserverToken: NSObjectProtocol?
    private var inboundReloadGeneration = 0

    override init() {
        super.init()
        installContent()
        observerToken = NotificationCenter.default.addObserver(
            forName: PeerClientCoordinator.relaysDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
#if DEBUG
            dlog("peer.connections.notify received")
#endif
            Task { @MainActor in self?.reload() }
        }
        inboundObserverToken = NotificationCenter.default.addObserver(
            forName: PeerHostCoordinator.inboundConnectionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reloadInbound() }
        }
#if DEBUG
        dlog("peer.connections.panel init token=\(String(describing: observerToken))")
#endif
    }

    deinit {
        if let t = observerToken {
            NotificationCenter.default.removeObserver(t)
        }
        if let t = inboundObserverToken {
            NotificationCenter.default.removeObserver(t)
        }
    }

    func showAndFocus() {
        DiagnosticsWindowController.shared.show(section: .topology)
    }

    /// Loads the lists and keeps them current while they are on screen.
    func activate() {
        reload()
        guard refreshTimer == nil else { return }
        // Tick once a second so "Attached 12s ago" stays current. The
        // inbound list is re-read too: which side owns a pane's size changes
        // on focus, and nothing notifies that.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // The tab going away or its window closing ends the polling;
                // neither reliably tells a SwiftUI-hosted AppKit view.
                guard self.contentView.window?.isVisible == true else {
                    self.deactivate()
                    return
                }
                self.tableView?.reloadData()
                self.inboundTableView?.reloadData()
                self.updateHeights()
                self.reloadInbound()
            }
        }
    }

    func deactivate() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    // MARK: - Layout

    private func installContent() {
        let outgoing = makeTable(columns: [
            ("host", "Host", 220),
            ("kind", "Type", 76),
            ("target", "Target", 160),
            ("attached", "Attached", 80),
            ("action", "", 80),
        ], flexibleColumn: "target")
        tableView = outgoing.table
        let incoming = makeTable(columns: [
            ("machine", "Machine", 180),
            ("workspace", "Workspace", 140),
            ("pane", "Pane", 120),
            ("viewerSize", "Viewer size", 80),
            ("sizeOwner", "Size follows", 110),
            ("connected", "Connected", 80),
            ("action", "", 90),
        ], flexibleColumn: "pane")
        inboundTableView = incoming.table

        let outgoingLabel = makeSectionLabel("Outgoing — machines this Mac is viewing")
        let incomingLabel = makeSectionLabel("Incoming — machines viewing this Mac")
        sectionLabelHeight = outgoingLabel.intrinsicContentSize.height
        let container = contentView
        for view in [outgoingLabel, outgoing.scroll, incomingLabel, incoming.scroll] {
            container.addSubview(view)
        }
        // Siblings, not subviews: NSScrollView lays out its own subviews.
        outgoingPlaceholder = makePlaceholder(for: outgoing.table, in: outgoing.scroll)
        incomingPlaceholder = makePlaceholder(for: incoming.table, in: incoming.scroll)
        NSLayoutConstraint.activate([
            outgoingLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            outgoingLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            outgoing.scroll.topAnchor.constraint(equalTo: outgoingLabel.bottomAnchor, constant: 4),
            outgoing.scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            outgoing.scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            incomingLabel.topAnchor.constraint(equalTo: outgoing.scroll.bottomAnchor, constant: 10),
            incomingLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            incoming.scroll.topAnchor.constraint(equalTo: incomingLabel.bottomAnchor, constant: 4),
            incoming.scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            incoming.scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            incoming.scroll.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -8),
        ])
        outgoingHeight = outgoing.scroll.heightAnchor.constraint(equalToConstant: 0)
        incomingHeight = incoming.scroll.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([outgoingHeight, incomingHeight])
        updateHeights()
    }

    private func makeTable(
        columns: [(String, String, CGFloat)],
        flexibleColumn: String
    ) -> (scroll: NSScrollView, table: NSTableView) {
        let scroll = PageScrollingTableScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        let table = NSTableView()
        table.translatesAutoresizingMaskIntoConstraints = false
        table.style = .inset
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 28
        table.headerView = NSTableHeaderView()
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        for (id, title, width) in columns {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            col.minWidth = 40
            // Only one column absorbs spare width; otherwise the last one
            // does and stretches the Disconnect button across the table.
            col.resizingMask = id == flexibleColumn ? [.autoresizingMask, .userResizingMask] : [.userResizingMask]
            table.addTableColumn(col)
        }
        table.dataSource = self
        table.delegate = self
        scroll.documentView = table
        return (scroll, table)
    }

    private func makePlaceholder(for table: NSTableView, in scroll: NSScrollView) -> NSTextField {
        let label = NSTextField(labelWithString: "No connections")
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 12)
        label.textColor = .tertiaryLabelColor
        contentView.addSubview(label, positioned: .above, relativeTo: scroll)
        let headerHeight = table.headerView?.frame.height ?? 0
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: 18),
            label.topAnchor.constraint(equalTo: scroll.topAnchor, constant: headerHeight + 8),
        ])
        return label
    }

    /// Sizes each table to its rows (one placeholder row when empty) and
    /// publishes the total, so nothing inside the page scrolls vertically.
    private func updateHeights() {
        guard let tableView, let inboundTableView else { return }
        guard let outgoingScroll = tableView.enclosingScrollView,
              let incomingScroll = inboundTableView.enclosingScrollView else { return }
        let outgoing = Self.fittingHeight(of: tableView, in: outgoingScroll)
        let incoming = Self.fittingHeight(of: inboundTableView, in: incomingScroll)
        if outgoingHeight.constant != outgoing { outgoingHeight.constant = outgoing }
        if incomingHeight.constant != incoming { incomingHeight.constant = incoming }
        outgoingPlaceholder.isHidden = tableView.numberOfRows > 0
        incomingPlaceholder.isHidden = inboundTableView.numberOfRows > 0
        // Label and gap constants match installContent's constraints.
        let total = 10 + sectionLabelHeight + 4 + outgoing + 10 + sectionLabelHeight + 4 + incoming + 8
        if contentHeight != total { contentHeight = total }
    }

    static func fittingHeight(of table: NSTableView, in scroll: NSScrollView) -> CGFloat {
        let header = table.headerView?.frame.height ?? 0
        let rowPitch = table.rowHeight + table.intercellSpacing.height
        let rowsBottom = table.numberOfRows > 0
            ? table.rect(ofRow: table.numberOfRows - 1).maxY
            : rowPitch
        // The inset style leaves room under the last row; without it the
        // bottom row sits on the clip edge.
        return ceil(header + rowsBottom + 12) + ceil(horizontalScrollerSpace(in: scroll, table: table))
    }

    /// An overlay scroller floats over the rows, but a legacy one ("Show
    /// scroll bars: Always", or a mouse attached) takes its own strip and
    /// would cover the last row. It autohides, so it shows only when the
    /// columns are wider than the visible area.
    private static func horizontalScrollerSpace(in scroll: NSScrollView, table: NSTableView) -> CGFloat {
        guard scroll.hasHorizontalScroller, scroll.scrollerStyle == .legacy else { return 0 }
        let overflows = table.frame.width > scroll.contentView.bounds.width + 0.5
        guard overflows || !scroll.autohidesScrollers else { return 0 }
        return NSScroller.scrollerWidth(
            for: scroll.horizontalScroller?.controlSize ?? .regular,
            scrollerStyle: .legacy
        )
    }

    private func makeSectionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    // MARK: - Data

    private func reload() {
        rows = PeerClientCoordinator.shared.activeConnections()
#if DEBUG
        dlog("peer.connections.panel reload rows=\(rows.count)")
#endif
        tableView?.reloadData()
        updateHeights()
        reloadInbound()
    }

    private func reloadInbound() {
        inboundReloadGeneration += 1
        let generation = inboundReloadGeneration
        Task { @MainActor in
            let fetched = await PeerHostCoordinator.shared.inboundConnections()
            // A slower earlier fetch must not overwrite a newer one.
            guard generation == self.inboundReloadGeneration else { return }
            guard fetched != self.inboundRows else { return }
            self.inboundRows = fetched
            self.inboundTableView?.reloadData()
            self.updateHeights()
        }
    }
}

extension PeerConnectionsController: NSTableViewDataSource {
    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === inboundTableView ? inboundRows.count : rows.count
    }
}

extension PeerConnectionsController: NSTableViewDelegate {
    func tableView(_ tableView: NSTableView,
                   viewFor tableColumn: NSTableColumn?,
                   row: Int) -> NSView? {
        if tableView === inboundTableView {
            guard let column = tableColumn, row < inboundRows.count else { return nil }
            let isFirstOfMachine = row == 0 || inboundRows[row - 1].peerID != inboundRows[row].peerID
            return inboundCell(
                column: column.identifier.rawValue,
                row: inboundRows[row],
                isFirstOfMachine: isFirstOfMachine
            )
        }
        guard let column = tableColumn, row < rows.count else { return nil }
        let info = rows[row]
        switch column.identifier.rawValue {
        case "host":
            return makeLabel(info.hostDisplay)
        case "kind":
            return makeLabel(info.kind.rawValue)
        case "target":
            return makeLabel(info.targetTitle)
        case "attached":
            return makeLabel(formatRelative(info.connectedAt))
        case "action":
            return makeDisconnectButton(for: info)
        default:
            return nil
        }
    }

    private func inboundCell(
        column: String,
        row: PeerHostCoordinator.InboundConnectionRow,
        isFirstOfMachine: Bool
    ) -> NSView? {
        switch column {
        case "machine":
            return makeLabel(isFirstOfMachine ? row.machine : "")
        case "action":
            // One button per machine: a viewer holds a connection per pane
            // plus one per mirrored workspace, and ending only some of them
            // leaves the rest attached.
            guard isFirstOfMachine, !row.peerID.isEmpty else { return nil }
            let button = InboundDisconnectButton(title: "Disconnect", target: self,
                                                 action: #selector(inboundDisconnectClicked(_:)))
            button.peerID = row.peerID
            button.controlSize = .small
            button.bezelStyle = .rounded
            button.font = .systemFont(ofSize: 11)
            button.toolTip = "End every connection from \(row.machine). It stays disconnected until someone reconnects from that machine."
            return button
        case "workspace":
            return makeLabel(row.workspaceTitle ?? "—")
        case "pane":
            return makeLabel(row.paneTitle ?? "No pane attached")
        case "viewerSize":
            return makeLabel(row.viewerCols > 0 ? "\(row.viewerCols)×\(row.viewerRows)" : "—")
        case "sizeOwner":
            return makeLabel(Self.sizeOwnerLabel(row.sizeOwner))
        case "connected":
            return makeLabel(formatRelative(row.connectedAt))
        default:
            return nil
        }
    }

    static func sizeOwnerLabel(_ owner: SharedPTYSizeOwner?) -> String {
        switch owner {
        case .local: return "This Mac"
        case .remote: return "Viewer"
        case .smallest: return "Smaller of both"
        case nil: return "—"
        }
    }

    @objc private func inboundDisconnectClicked(_ sender: InboundDisconnectButton) {
        guard let peerID = sender.peerID else { return }
        Task { @MainActor in
            await PeerHostCoordinator.shared.disconnectInbound(peerID: peerID)
            reloadInbound()
        }
    }

    private func makeLabel(_ s: String) -> NSView {
        let f = NSTextField(labelWithString: s)
        f.lineBreakMode = .byTruncatingTail
        f.toolTip = s
        f.font = .systemFont(ofSize: 12)
        return f
    }

    private func makeDisconnectButton(for info: PeerRelayConnectionInfo) -> NSView {
        let btn = DisconnectButton(targetID: info.id)
        btn.target = self
        btn.action = #selector(disconnectClicked(_:))
        return btn
    }

    @objc private func disconnectClicked(_ sender: DisconnectButton) {
        // Resolve the stable id through the coordinator. A
        // closed-since-render controller produces a safe no-op
        // rather than mis-acting on the row at the same position.
        guard let id = sender.targetID else { return }
        PeerClientCoordinator.shared.disconnect(id: id)
        // The roster-changed notification will re-fire reload.
    }

    private func formatRelative(_ date: Date) -> String {
        let elapsed = Int(Date().timeIntervalSince(date))
        if elapsed < 60 { return "\(elapsed)s ago" }
        if elapsed < 3600 { return "\(elapsed / 60)m ago" }
        let h = elapsed / 3600
        let m = (elapsed % 3600) / 60
        return m == 0 ? "\(h)h ago" : "\(h)h \(m)m ago"
    }
}
