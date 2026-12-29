import Foundation
import SwiftUI
import AppKit
import Metal
import QuartzCore
import Combine
import Darwin
import Sentry
import Bonsplit
import IOSurface
import os

struct GhosttyScrollbar {
    let total: UInt64
    let offset: UInt64
    let len: UInt64

    init(c: ghostty_action_scrollbar_s) {
        total = c.total
        offset = c.offset
        len = c.len
    }
}

enum GhosttyNotificationKey {
    static let scrollbar = "ghostty.scrollbar"
    static let cellSize = "ghostty.cellSize"
    static let tabId = "ghostty.tabId"
    static let surfaceId = "ghostty.surfaceId"
    static let title = "ghostty.title"
    static let backgroundColor = "ghostty.backgroundColor"
    static let backgroundOpacity = "ghostty.backgroundOpacity"
    static let backgroundEventId = "ghostty.backgroundEventId"
    static let backgroundSource = "ghostty.backgroundSource"
}

extension Notification.Name {
    static let ghosttyDidUpdateScrollbar = Notification.Name("ghosttyDidUpdateScrollbar")
    static let ghosttyDidUpdateCellSize = Notification.Name("ghosttyDidUpdateCellSize")
    static let ghosttySearchFocus = Notification.Name("ghosttySearchFocus")
    static let ghosttyConfigDidReload = Notification.Name("ghosttyConfigDidReload")
    static let ghosttyDefaultBackgroundDidChange = Notification.Name("ghosttyDefaultBackgroundDidChange")
    static let termMeshToggleIMEInputBar = Notification.Name("termMeshToggleIMEInputBar")
    static let termMeshBroadcastIMEText = Notification.Name("termMeshBroadcastIMEText")
    static let termMeshStopAllAgents = Notification.Name("termMeshStopAllAgents")
}

// MARK: - IME Bar Drag Handle

/// Thin drag handle between terminal and IME bar for height resizing.
/// Positioned at the top edge of the IME bar; dragging upward increases bar height.
private final class IMEBarDragHandle: NSView {
    var onHeightChange: ((CGFloat) -> Void)?
    private var dragStartY: CGFloat = 0
    private var dragStartHeight: CGFloat = 0
    var currentHeight: CGFloat = IMEInputBarSettings.height

    static let handleHeight: CGFloat = 8

    override var acceptsFirstResponder: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeUpDown)
    }

    override func mouseDown(with event: NSEvent) {
        dragStartY = event.locationInWindow.y
        dragStartHeight = currentHeight
    }

    override func mouseDragged(with event: NSEvent) {
        let delta = event.locationInWindow.y - dragStartY
        let maxHeight = max(120, (superview?.bounds.height ?? 400) * 0.6)
        let newHeight = min(max(60, dragStartHeight + delta), maxHeight)
        currentHeight = newHeight
        onHeightChange?(newHeight)
    }

    override func mouseUp(with event: NSEvent) {
        // Persist the custom height to UserDefaults
        UserDefaults.standard.set(Double(currentHeight), forKey: "imeBarHeight")
    }

    override func draw(_ dirtyRect: NSRect) {
        // Draw grip indicator (small centered pill)
        NSColor.white.withAlphaComponent(0.3).setFill()
        let gripWidth: CGFloat = 36
        let gripHeight: CGFloat = 3
        let gripRect = NSRect(
            x: bounds.midX - gripWidth / 2,
            y: bounds.midY - gripHeight / 2,
            width: gripWidth,
            height: gripHeight
        )
        NSBezierPath(roundedRect: gripRect, xRadius: 1.5, yRadius: 1.5).fill()
    }
}

// MARK: - Scroll View Wrapper (Ghostty-style scrollbar)

private final class GhosttyScrollView: NSScrollView {
    weak var surfaceView: GhosttyNSView?
    /// Set on peer relay panes (see `bindRemotePane`): lets the wheel
    /// steer a host-side scrollback browse once the local scrollback is
    /// exhausted, instead of dead-ending at the top of the snapshot.
    weak var scrollbackBrowseHandler: (any PeerScrollbackBrowseHandling)?

    override func scrollWheel(with event: NSEvent) {
        guard let surfaceView else {
            super.scrollWheel(with: event)
            return
        }

        // Peer scrollback browse — before mouse-capture routing on
        // purpose: while a browse window is displayed the wheel navigates
        // HOST history (tmux copy-mode), never the local view. Entry only
        // happens at the top of the local scrollback, so ordinary
        // scrolling is untouched until there is nowhere further to go.
        if let handler = scrollbackBrowseHandler, event.scrollingDeltaY != 0 {
            if handler.handleBrowseWheel(
                up: event.scrollingDeltaY > 0,
                localTop: surfaceView.localScrollbackTop
            ) {
                return
            }
        }

        if let surface = surfaceView.terminalSurface?.surface,
           ghostty_surface_mouse_captured(surface) {
            GhosttyNSView.focusLog("GhosttyScrollView.scrollWheel: mouseCaptured -> surface scroll")
            if window?.firstResponder !== surfaceView {
                window?.makeFirstResponder(surfaceView)
            }
            surfaceView.scrollWheel(with: event)
        } else {
            GhosttyNSView.focusLog("GhosttyScrollView.scrollWheel: super scroll")
            super.scrollWheel(with: event)
        }
    }
}

/// Phase 1 remote pane primitive: banner shown across the top of a
/// remote pane when its relay session disconnects. Lives in the AppKit
/// portal layer (a GhosttySurfaceScrollView subview) per the terminal
/// overlay layering contract — SwiftUI overlays mounted in the panel
/// container render UNDER the portal-hosted terminal view.
private final class PeerPaneDisconnectBanner: NSVisualEffectView {
    private let onReconnect: (() -> Void)?
    private let onClosePane: (() -> Void)?

    init(reason: String, onReconnect: (() -> Void)?, onClosePane: (() -> Void)?) {
        self.onReconnect = onReconnect
        self.onClosePane = onClosePane
        super.init(frame: .zero)
        blendingMode = .withinWindow
        material = .hudWindow
        state = .active

        let label = NSTextField(labelWithString: reason)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let reconnectButton = NSButton(
            title: "Reconnect", target: self, action: #selector(reconnectPressed)
        )
        reconnectButton.bezelStyle = .rounded
        reconnectButton.controlSize = .small
        let closeButton = NSButton(
            title: "Close Pane", target: self, action: #selector(closePressed)
        )
        closeButton.bezelStyle = .rounded
        closeButton.controlSize = .small

        // No Reconnect where nothing can reconnect (an exited shell, a retry
        // already running): a button that does nothing misleads.
        let stack = NSStackView(
            views: onReconnect == nil
                ? [label, NSView(), closeButton]
                : [label, NSView(), reconnectButton, closeButton]
        )
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func reconnectPressed() { onReconnect?() }
    @objc private func closePressed() { onClosePane?() }
}

/// Shown across the top of a mirrored pane whose terminal runs on a machine
/// this Mac could not attach to. Portal-layer hosted like
/// `PeerPaneDisconnectBanner`. It has no Close button: closing a mirrored pane
/// asks the host to close its own pane.
private final class PaneOriginBanner: NSVisualEffectView {
    private let handlers: [() -> Void]

    init(text: String, actions: [(title: String, run: () -> Void)]) {
        handlers = actions.map(\.run)
        super.init(frame: .zero)
        blendingMode = .withinWindow
        material = .hudWindow
        state = .active

        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var views: [NSView] = [label, NSView()]
        for (index, action) in actions.enumerated() {
            let button = NSButton(title: action.title, target: self, action: #selector(pressed(_:)))
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.tag = index
            views.append(button)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func pressed(_ sender: NSButton) {
        guard handlers.indices.contains(sender.tag) else { return }
        handlers[sender.tag]()
    }
}

/// Offer shown across the top of a local pane while an ssh login to a
/// registered host runs in it: open a relay pane with a new shell on that
/// host, which keeps running on the host when the connection drops. The
/// text says "new shell" so nobody expects this ssh session to move over. Portal-layer
/// hosted like `PeerPaneDisconnectBanner`, for the same layering reason.
private final class SSHRelaySuggestionBanner: NSVisualEffectView {
    private let onOpen: () -> Void
    private let onDismiss: () -> Void
    private var openButton: NSButton?
    private var dismissButton: NSButton?

    init(hostName: String, onOpen: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        self.onOpen = onOpen
        self.onDismiss = onDismiss
        super.init(frame: .zero)
        blendingMode = .withinWindow
        material = .hudWindow
        state = .active

        let label = NSTextField(labelWithString: String(
            format: LanguageSettings.localized("%@ is a registered host. A relay pane opens a new shell there, and it keeps running after you disconnect."),
            hostName
        ))
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let openButton = NSButton(
            title: LanguageSettings.localized("Open Relay Pane"), target: self, action: #selector(openPressed)
        )
        openButton.bezelStyle = .rounded
        openButton.controlSize = .small
        let dismissButton = NSButton(
            title: LanguageSettings.localized("Dismiss"), target: self, action: #selector(dismissPressed)
        )
        dismissButton.bezelStyle = .rounded
        dismissButton.controlSize = .small
        self.openButton = openButton
        self.dismissButton = dismissButton

        let stack = NSStackView(views: [label, NSView(), openButton, dismissButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func openPressed() { onOpen() }
    @objc private func dismissPressed() { onDismiss() }

    /// Click a button the way a person does, through its target-action.
    func press(open: Bool) {
        (open ? openButton : dismissButton)?.performClick(nil)
    }
}

/// Shown across the top of a new terminal that runs in the app because the
/// background service could not take it, with the reason. Portal-layer hosted
/// like `PeerPaneDisconnectBanner`, for the same layering reason.
private final class DaemonFallbackBanner: NSVisualEffectView {
    private let onDismiss: () -> Void
    private var dismissButton: NSButton?

    init(text: String, onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
        super.init(frame: .zero)
        blendingMode = .withinWindow
        material = .hudWindow
        state = .active

        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.toolTip = text

        let dismissButton = NSButton(
            title: LanguageSettings.localized("Dismiss"), target: self, action: #selector(dismissPressed)
        )
        dismissButton.bezelStyle = .rounded
        dismissButton.controlSize = .small
        self.dismissButton = dismissButton

        let stack = NSStackView(views: [label, NSView(), dismissButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func dismissPressed() { onDismiss() }

    /// Click Dismiss the way a person does, through its target-action.
    func pressDismiss() {
        dismissButton?.performClick(nil)
    }
}

/// Covers a pane whose shell is not attached yet. Clicks and keys go to the
/// terminal under it, which keeps what is typed.
private final class ShellWaitView: NSView {
    init(background: NSColor) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = background.cgColor
        appearance = NSAppearance(named: background.isLightColor ? .aqua : .darkAqua)

        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let label = NSTextField(labelWithString: LanguageSettings.localized("Connecting to the shell…"))
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [spinner, label])
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class GhosttyFlashOverlayView: NSView {
    override var acceptsFirstResponder: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

/// Brief, non-interactive feedback while a pasted image is copied to a peer.
/// It belongs in the AppKit portal layer so it remains above the Metal terminal
/// surface, including while the SwiftUI workspace hierarchy is changing.
private final class RemotePasteTransferIndicator: NSVisualEffectView {
    private let spinner = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "Sending image to peer…")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        isHidden = true

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)

        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [spinner, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 11)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Sending pasted image to peer")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class GhosttySurfaceScrollView: NSView {
    private let backgroundView: NSView
    private let scrollView: GhosttyScrollView

    /// Peer relay panes only (wired by `bindRemotePane`): the session that
    /// steers the tmux-style scrollback browse for this pane's wheel.
    var scrollbackBrowseHandler: (any PeerScrollbackBrowseHandling)? {
        get { scrollView.scrollbackBrowseHandler }
        set { scrollView.scrollbackBrowseHandler = newValue }
    }
    /// What the wheel reads to decide whether it enters the peer scrollback
    /// browse.
    var isAtLocalScrollbackTop: Bool { surfaceView.isAtLocalScrollbackTop }
    var localScrollbackTop: ScrollbackBrowse.LocalTop? { surfaceView.localScrollbackTop }
    #if DEBUG
    /// Test-only: run one Ghostty scroll binding on this pane's surface.
    func debugPerformScrollBinding(_ action: String) -> Bool {
        surfaceView.performBindingAction(action)
    }
    /// Test-only: the scrollbar Ghostty last reported for this pane.
    var debugScrollbar: GhosttyScrollbar? { surfaceView.scrollbar }
    /// Test-only: show the overlay scroller for a moment, so a screenshot
    /// taken right after it has the knob in it.
    func debugFlashScroller() {
        scrollView.flashScrollers()
    }
    /// Test-only: what the scroll view itself shows, to compare against
    /// `debugScrollbar`.
    var debugScrollGeometry: [String: Any] {
        let visible = scrollView.contentView.documentVisibleRect
        let scroller = scrollView.verticalScroller
        return [
            "document_height": Double(documentView.frame.height),
            "visible_y": Double(visible.origin.y),
            "visible_height": Double(visible.height),
            "cell_height": Double(surfaceView.cellSize.height),
            "knob_value": scroller?.doubleValue ?? -1,
            "knob_proportion": Double(scroller?.knobProportion ?? -1),
            "sync_pending": scrollbarSyncPending,
        ]
    }
    #endif
    private let documentView: NSView
    private let surfaceView: GhosttyNSView
    private let inactiveOverlayView: GhosttyFlashOverlayView
    private let dropZoneOverlayView: GhosttyFlashOverlayView
    /// Drawn in the portal host beside this view so it can cover the pane's
    /// tab bar and glow into the gap; see `CardRingView`.
    private let cardRingView = CardRingView(frame: .zero)
    private var lastLappedNotificationID: UUID?
    private let peerRingOverlayView: GhosttyFlashOverlayView
    private let peerRingLayer: CAShapeLayer
    /// Top-right pill showing how many peer-federation clients are
    /// currently attached to this pane. NSTextField (with a backing
    /// layer for the colored background) instead of CATextLayer so
    /// the number actually renders reliably.
    private let peerCountBadgeLabel: NSTextField = {
        let f = NSTextField(labelWithString: "")
        f.translatesAutoresizingMaskIntoConstraints = false
        f.alignment = .center
        f.font = NSFont.systemFont(ofSize: 9, weight: .semibold)
        f.textColor = .white
        f.backgroundColor = .clear
        f.drawsBackground = false
        f.isBordered = false
        f.isEditable = false
        f.isSelectable = false
        f.wantsLayer = true
        f.layer?.backgroundColor = NSColor.systemTeal.withAlphaComponent(0.55).cgColor
        f.layer?.cornerRadius = PeerRingStyle.badgeHeight / 2
        f.isHidden = true
        return f
    }()
    /// The peer ring stays up for a whole mirroring session, so it is a faint
    /// hairline that fits in Ghostty's default 2pt window padding instead of a
    /// bright frame over the first cell column.
    private enum PeerRingStyle {
        static let lineWidth: CGFloat = 1
        static let opacity: Float = 0.35
        static let inset: CGFloat = lineWidth / 2
        static let badgeHeight: CGFloat = 12
        static let badgeMargin: CGFloat = 2
    }
    private let flashOverlayView: GhosttyFlashOverlayView
    private let flashLayer: CAShapeLayer
    private let remotePasteTransferIndicator = RemotePasteTransferIndicator(frame: .zero)
    private var remotePasteTransferCount = 0
    private var searchOverlayHostingView: NSHostingView<TermMeshHostedRoot<SurfaceSearchOverlay>>?
    private var scrollToBottomHostingView: NSHostingView<TermMeshHostedRoot<ScrollToBottomButton>>?
    private var remoteSizeIndicatorHostingView: NSHostingView<TermMeshHostedRoot<RemoteSizeIndicatorPill>>?
    private var remoteSizeIndicator: RemoteSizeIndicator?
    private var pasteShelfContainerView: PasteShelfWindowContainerView?
    private let pasteShelfOverlayState = PasteShelfOverlayState()
    private var pasteShelfKeyMonitor: Any?
    private var imeInputBarHostingView: NSHostingView<TermMeshHostedRoot<IMEInputBar>>?
    private var imeBarDragHandle: IMEBarDragHandle?
    private static let imeMinBarHeight: CGFloat = 60
    private static let imeMinTerminalHeight: CGFloat = 40
    private var imeBarCurrentHeight: CGFloat = IMEInputBarSettings.height
    private var observers: [NSObjectProtocol] = []
	    private var windowObservers: [NSObjectProtocol] = []
	    private var isLiveScrolling = false
    private var lastSentRow: Int?
    /// When the scrollbar last moved the scroll view's geometry, and whether
    /// a trailing move is already scheduled. See `scheduleScrollbarSync`.
    private var lastScrollbarSyncTime: CFTimeInterval = -.infinity
    private var scrollbarSyncPending = false
    private var isActive = true
    /// A focus request made before the view had a window or a usable frame.
    /// A split slides its new pane open from zero width, so `ensureFocus`
    /// runs before the pane can take first responder; it runs again once the
    /// view is in a window, sized and visible.
    private var focusAwaitingGeometry: (tabId: UUID, surfaceId: UUID)?
    private var activeDropZone: DropZone?
    private var pendingDropZone: DropZone?
    private var dropZoneOverlayAnimationGeneration: UInt64 = 0
    private var transitionHeldTerminalSize: NSSize?
    // Intentionally no focus retry loops: rely on AppKit first-responder and bonsplit selection.
#if DEBUG
    private var lastDropZoneOverlayLogSignature: String?
	    private static var flashCounts: [UUID: Int] = [:]
	    private static var presentCounts: [UUID: Int] = [:]
    private static var dropOverlayShowCounts: [UUID: Int] = [:]
    private static var lastPresentTimes: [UUID: CFTimeInterval] = [:]
    private static var lastContentsKeys: [UUID: String] = [:]

    static func flashCount(for surfaceId: UUID) -> Int {
        flashCounts[surfaceId, default: 0]
    }

    static func resetFlashCounts() {
        flashCounts.removeAll()
    }

    private static func recordFlash(for surfaceId: UUID) {
        flashCounts[surfaceId, default: 0] += 1
    }

    private static func contentsKey(for layer: CALayer?) -> String {
        guard let modelLayer = layer else { return "nil" }
        // Prefer the presentation layer to better reflect what the user sees on screen.
        let layer = modelLayer.presentation() ?? modelLayer
        guard let contents = layer.contents else { return "nil" }
        // Prefer pointer identity for object/CFType contents.
        if let obj = contents as AnyObject? {
            let ptr = Unmanaged.passUnretained(obj).toOpaque()
            var key = "0x" + String(UInt(bitPattern: ptr), radix: 16)

            // For IOSurface-backed terminal layers, the IOSurface object can remain stable while
            // its contents change. Include the IOSurface seed so "new frame rendered" is visible
            // to debug/test tooling even when the pointer identity doesn't change.
            let cf = contents as CFTypeRef
            if CFGetTypeID(cf) == IOSurfaceGetTypeID() {
                let surfaceRef = (contents as! IOSurfaceRef)
                let seed = IOSurfaceGetSeed(surfaceRef)
                key += ":seed=\(seed)"
            }

            return key
        }
        return String(describing: contents)
    }

    private static func updatePresentStats(surfaceId: UUID, layer: CALayer?) -> (count: Int, last: CFTimeInterval, key: String) {
        let key = contentsKey(for: layer)
        if lastContentsKeys[surfaceId] != key {
            presentCounts[surfaceId, default: 0] += 1
            lastPresentTimes[surfaceId] = CACurrentMediaTime()
            lastContentsKeys[surfaceId] = key
        }
        return (presentCounts[surfaceId, default: 0], lastPresentTimes[surfaceId, default: 0], key)
    }

    private func recordDropOverlayShowAnimation() {
        guard let surfaceId = surfaceView.terminalSurface?.id else { return }
        Self.dropOverlayShowCounts[surfaceId, default: 0] += 1
    }

    func debugProbeDropOverlayAnimation(useDeferredPath: Bool) -> (before: Int, after: Int, bounds: CGSize) {
        guard let surfaceId = surfaceView.terminalSurface?.id else {
            return (0, 0, bounds.size)
        }

        let before = Self.dropOverlayShowCounts[surfaceId, default: 0]

        // Reset to a hidden baseline so each probe exercises an initial-show transition.
        dropZoneOverlayAnimationGeneration &+= 1
        activeDropZone = nil
        pendingDropZone = nil
        dropZoneOverlayView.layer?.removeAllAnimations()
        dropZoneOverlayView.isHidden = true
        dropZoneOverlayView.alphaValue = 1

        if useDeferredPath {
            pendingDropZone = .left
            synchronizeGeometryAndContent()
        } else {
            setDropZoneOverlay(zone: .left)
        }

        let after = Self.dropOverlayShowCounts[surfaceId, default: 0]
        setDropZoneOverlay(zone: nil)
        return (before, after, bounds.size)
    }

    var debugSurfaceId: UUID? {
        surfaceView.terminalSurface?.id
    }
#endif

    init(surfaceView: GhosttyNSView) {
        self.surfaceView = surfaceView
        backgroundView = NSView(frame: .zero)
        scrollView = GhosttyScrollView()
        inactiveOverlayView = GhosttyFlashOverlayView(frame: .zero)
        dropZoneOverlayView = GhosttyFlashOverlayView(frame: .zero)
        peerRingOverlayView = GhosttyFlashOverlayView(frame: .zero)
        peerRingLayer = CAShapeLayer()
        flashOverlayView = GhosttyFlashOverlayView(frame: .zero)
        flashLayer = CAShapeLayer()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = false
        scrollView.usesPredominantAxisScrolling = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.clipsToBounds = true
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.backgroundColor = .clear
        scrollView.surfaceView = surfaceView

        documentView = NSView(frame: .zero)
        scrollView.documentView = documentView
        documentView.addSubview(surfaceView)

        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        // The surface sits in the lower part of a rounded bonsplit card, one border
        // width inside it, so only its bottom corners follow the card's curve.
        layer?.cornerRadius = BonsplitCardMetrics.cornerRadius - BonsplitCardMetrics.borderWidth
        layer?.cornerCurve = .continuous
        layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]

        backgroundView.wantsLayer = true
        backgroundView.layer?.backgroundColor = {
            let theme = GhosttyTheme.current
            return theme.backgroundColor.withAlphaComponent(theme.backgroundOpacity).cgColor
        }()
        addSubview(backgroundView)
        addSubview(scrollView)
        inactiveOverlayView.wantsLayer = true
        inactiveOverlayView.layer?.backgroundColor = NSColor.clear.cgColor
        inactiveOverlayView.isHidden = true
        addSubview(inactiveOverlayView)
        dropZoneOverlayView.wantsLayer = true
        dropZoneOverlayView.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.25).cgColor
        dropZoneOverlayView.layer?.borderColor = NSColor.controlAccentColor.cgColor
        dropZoneOverlayView.layer?.borderWidth = 2
        dropZoneOverlayView.layer?.cornerRadius = 8
        dropZoneOverlayView.isHidden = true
        addSubview(dropZoneOverlayView)

        // Peer-attached ring: teal, drawn along the pane edge outside the
        // notification ring so both can be visible simultaneously
        // (notifications + active remote viewer).
        peerRingOverlayView.wantsLayer = true
        peerRingOverlayView.layer?.backgroundColor = NSColor.clear.cgColor
        peerRingOverlayView.layer?.masksToBounds = false
        peerRingOverlayView.autoresizingMask = [.width, .height]
        peerRingLayer.fillColor = NSColor.clear.cgColor
        peerRingLayer.strokeColor = NSColor.systemTeal.cgColor
        peerRingLayer.lineWidth = PeerRingStyle.lineWidth
        peerRingLayer.lineJoin = .round
        peerRingLayer.lineCap = .round
        peerRingLayer.opacity = 0
        peerRingOverlayView.layer?.addSublayer(peerRingLayer)

        peerRingOverlayView.addSubview(peerCountBadgeLabel)
        // Pin the badge into the top-right corner, sized just slightly
        // bigger than the digit so it covers as little of the first row
        // as a readable pill can.
        NSLayoutConstraint.activate([
            peerCountBadgeLabel.topAnchor.constraint(equalTo: peerRingOverlayView.topAnchor, constant: PeerRingStyle.badgeMargin),
            peerCountBadgeLabel.trailingAnchor.constraint(equalTo: peerRingOverlayView.trailingAnchor, constant: -PeerRingStyle.badgeMargin),
            peerCountBadgeLabel.heightAnchor.constraint(equalToConstant: PeerRingStyle.badgeHeight),
            peerCountBadgeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: PeerRingStyle.badgeHeight),
        ])

        peerRingOverlayView.isHidden = true
        addSubview(peerRingOverlayView)

        flashOverlayView.wantsLayer = true
        flashOverlayView.layer?.backgroundColor = NSColor.clear.cgColor
        flashOverlayView.layer?.masksToBounds = false
        flashOverlayView.autoresizingMask = [.width, .height]
        flashLayer.fillColor = NSColor.clear.cgColor
        flashLayer.strokeColor = NSColor.systemBlue.cgColor
        flashLayer.lineWidth = 3
        flashLayer.lineJoin = .round
        flashLayer.lineCap = .round
        flashLayer.shadowColor = NSColor.systemBlue.cgColor
        flashLayer.shadowOpacity = 0.6
        flashLayer.shadowRadius = 6
        flashLayer.shadowOffset = .zero
        flashLayer.opacity = 0
        flashOverlayView.layer?.addSublayer(flashLayer)
        addSubview(flashOverlayView)

        addSubview(remotePasteTransferIndicator, positioned: .above, relativeTo: nil)

        scrollView.contentView.postsBoundsChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            self?.handleScrollChange()
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            self?.isLiveScrolling = true
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            self?.isLiveScrolling = false
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.didLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            self?.handleLiveScroll()
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidUpdateScrollbar,
            object: surfaceView,
            queue: .main
        ) { [weak self] notification in
            self?.handleScrollbarUpdate(notification)
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidUpdateCellSize,
            object: surfaceView,
            queue: .main
        ) { [weak self] _ in
            self?.synchronizeScrollView()
            // The grid is snapped to whole rows of the old height.
            self?.needsLayout = true
        })

        // The pane padding shows `backgroundView`, which only the focused
        // pane used to repaint on a theme change; the others kept a band of
        // the previous theme's color above and below their grid.
        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDefaultBackgroundDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.surfaceView.applySurfaceBackground()
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: .termMeshToggleIMEInputBar,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self = self,
                  let surface = notification.object as? TerminalSurface,
                  surface === self.surfaceView.terminalSurface else { return }
            let cwd = notification.userInfo?["workingDirectory"] as? String
            self.toggleIMEInputBar(workingDirectory: cwd)
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: .pasteShelfToggleRequested,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let terminal = notification.object as? TerminalSurface,
                  terminal === self.surfaceView.terminalSurface
            else { return }
            MainActor.assumeIsolated {
                self.togglePasteShelfOverlay()
            }
        })
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    deinit {
        #if DEBUG
        dlog("deinit \(Self.self)")
        #endif
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        cancelFocusRequest()
        if let pasteShelfKeyMonitor {
            NSEvent.removeMonitor(pasteShelfKeyMonitor)
        }
    }

    override var safeAreaInsets: NSEdgeInsets { NSEdgeInsetsZero }

    // Avoid stealing focus on scroll; focus is managed explicitly by the surface view.
    override var acceptsFirstResponder: Bool { false }

    override func layout() {
        super.layout()
        synchronizeGeometryAndContent()
        resumeFocusAwaitingGeometry()
    }

    /// Reconcile AppKit geometry with ghostty surface geometry synchronously.
    /// Used after split topology mutations (close/split) to prevent a stale one-frame
    /// IOSurface size from being presented after pane expansion.
    func reconcileGeometryNow() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.reconcileGeometryNow()
            }
            return
        }

        synchronizeGeometryAndContent()
    }

    /// Request an immediate terminal redraw after geometry updates so stale IOSurface
    /// contents do not remain stretched during live resize churn.
    func refreshSurfaceNow() {
        surfaceView.terminalSurface?.forceRefresh()
    }

    private func synchronizeGeometryAndContent() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        // If IME bar is visible, dock it at the bottom and shrink the terminal area.
        let imeBarHeight: CGFloat
        if let imeView = imeInputBarHostingView {
            // Clamp IME bar height so the terminal always retains a minimum visible area.
            // When the window is too small to fit both the IME minimum and terminal minimum,
            // split the available space 50/50 rather than crushing one side to zero.
            let minBar = Self.imeMinBarHeight
            let minTerm = Self.imeMinTerminalHeight
            let clampedHeight: CGFloat
            if bounds.height <= 0 {
                clampedHeight = 0
            } else if bounds.height < minBar + minTerm {
                clampedHeight = bounds.height * 0.5
            } else {
                clampedHeight = min(imeBarCurrentHeight, bounds.height - minTerm)
            }
            if clampedHeight < imeBarCurrentHeight {
                imeBarCurrentHeight = clampedHeight
            }
            imeBarHeight = max(0, imeBarCurrentHeight)
            imeView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: imeBarHeight)
            // Position drag handle straddling the boundary between terminal and IME bar
            if let handle = imeBarDragHandle {
                let handleH = IMEBarDragHandle.handleHeight
                handle.frame = NSRect(x: 0, y: imeBarHeight - handleH / 2, width: bounds.width, height: handleH)
            }
        } else {
            imeBarHeight = 0
        }
        let terminalBounds = NSRect(
            x: bounds.origin.x,
            y: bounds.origin.y + imeBarHeight,
            width: bounds.width,
            height: max(0, bounds.height - imeBarHeight)
        )
        backgroundView.frame = terminalBounds
        // The background still fills the whole area, so the padding shows the
        // terminal's own color around the grid.
        scrollView.frame = paddedTerminalFrame(in: terminalBounds)
        let terminalSize = transitionHeldTerminalSize ?? scrollView.bounds.size
        surfaceView.frame.size = terminalSize
        documentView.frame.size.width = terminalSize.width
        inactiveOverlayView.frame = terminalBounds
        shellWaitView?.frame = terminalBounds
        // Banners stack down from the top edge, so two at once both show.
        var bannerTop = terminalBounds.maxY
        for banner in [peerDisconnectBannerView, paneOriginBannerView, daemonFallbackBannerView, claudeResumeBannerView, sshRelaySuggestionView] {
            guard let banner else { continue }
            let height: CGFloat = 32
            bannerTop -= height
            banner.frame = NSRect(
                x: terminalBounds.minX,
                y: bannerTop,
                width: terminalBounds.width,
                height: height
            )
        }
        if let zone = activeDropZone {
            dropZoneOverlayView.frame = dropZoneOverlayFrame(for: zone, in: bounds.size)
        }
        if let pending = pendingDropZone,
           bounds.width > 2,
           bounds.height > 2 {
            pendingDropZone = nil
#if DEBUG
            let frame = dropZoneOverlayFrame(for: pending, in: bounds.size)
            logDropZoneOverlay(event: "flushPending", zone: pending, frame: frame)
#endif
            // Reuse the normal show/update path so deferred overlays get the
            // same initial animation as direct drop-zone activation.
            setDropZoneOverlay(zone: pending)
        }
        // Anchored to terminalBounds, not bounds: that rect already excludes the
        // IME input bar, so the button rides above the bar when it opens instead
        // of overlapping it. Inset on the right by the scroller width so it sits
        // just left of the scrollbar — a fixed inset, because the scroller is
        // `.overlay` style and only appears while scrolling; deriving the inset
        // from its visibility would make the button jitter.
        if let scrollToBottom = scrollToBottomHostingView {
            let size = ScrollToBottomButton.size
            let margin = ScrollToBottomButton.margin
            let scrollerInset = NSScroller.scrollerWidth(
                for: .regular,
                scrollerStyle: .overlay
            )
            scrollToBottom.frame = NSRect(
                x: terminalBounds.maxX - scrollerInset - size - margin,
                y: terminalBounds.minY + margin,
                width: size,
                height: size
            )
        }
        if let indicator = remoteSizeIndicatorHostingView {
            let size = indicator.fittingSize
            let margin = RemoteSizeIndicatorPill.margin
            // Same right inset as the scroll-to-bottom button, which also
            // keeps the label clear of the unread badge in the corner.
            let scrollerInset = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay)
            indicator.frame = NSRect(
                x: max(terminalBounds.minX + margin, terminalBounds.maxX - scrollerInset - size.width - margin),
                y: terminalBounds.maxY - size.height - margin,
                width: min(size.width, max(0, terminalBounds.width - margin * 2)),
                height: size.height
            )
        }
        peerRingOverlayView.frame = bounds
        flashOverlayView.frame = bounds
        let transferIndicatorSize = remotePasteTransferIndicator.fittingSize
        remotePasteTransferIndicator.frame = NSRect(
            x: terminalBounds.midX - transferIndicatorSize.width / 2,
            y: terminalBounds.midY - transferIndicatorSize.height / 2,
            width: transferIndicatorSize.width,
            height: transferIndicatorSize.height
        )
        updatePeerRingPath()
        updateFlashPath()
        synchronizeScrollView()
        synchronizeSurfaceView()
        synchronizeCoreSurface()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let pasteShelfContainerView, pasteShelfContainerView.window !== window {
            dismissPasteShelfOverlay()
        }
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObservers.removeAll()
        guard let window else { return }
        windowObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.applyFirstResponderIfNeeded(isTransition: false)
        })
        windowObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            guard let self, let window = self.window else { return }
            // Losing key window does not always trigger first-responder resignation, so force
            // the focused terminal view to yield responder to keep Ghostty cursor/focus state in sync.
            if let fr = window.firstResponder as? NSView,
               fr === self.surfaceView || fr.isDescendant(of: self.surfaceView) {
                window.makeFirstResponder(nil)
            }
        })
        if window.isKeyWindow { applyFirstResponderIfNeeded(isTransition: false) }
        resumeFocusAwaitingGeometry()
    }

    func attachSurface(_ terminalSurface: TerminalSurface) {
        surfaceView.attachSurface(terminalSurface)
    }

    func setFocusHandler(_ handler: (() -> Void)?) {
        surfaceView.onFocus = handler
    }

    func setTriggerFlashHandler(_ handler: (() -> Void)?) {
        surfaceView.onTriggerFlash = handler
    }

    func setBackgroundColor(_ color: NSColor) {
        guard let layer = backgroundView.layer else { return }
        guard terminalBackgroundLayerNeedsUpdate(
            currentColor: layer.backgroundColor,
            currentOpaque: layer.isOpaque,
            targetColor: color.cgColor,
            targetOpaque: layer.isOpaque
        ) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = color.cgColor
        CATransaction.commit()
    }

    // MARK: - Remote paste transfer feedback

    /// Keeps the terminal's input focus intact while a clipboard image is
    /// copied to the peer. Multiple concurrent paste requests share one
    /// indicator, which stays visible until every transfer has completed.
    func beginRemotePasteTransfer() {
        dispatchPrecondition(condition: .onQueue(.main))
        remotePasteTransferCount += 1
        remotePasteTransferIndicator.isHidden = false
        needsLayout = true
#if DEBUG
        dlog("paste.remote.indicator show count=\(remotePasteTransferCount)")
#endif
    }

    func endRemotePasteTransfer() {
        dispatchPrecondition(condition: .onQueue(.main))
        remotePasteTransferCount = max(0, remotePasteTransferCount - 1)
        remotePasteTransferIndicator.isHidden = remotePasteTransferCount == 0
#if DEBUG
        dlog("paste.remote.indicator hide count=\(remotePasteTransferCount)")
#endif
    }

    // MARK: - Peer disconnect banner (Phase 1 remote pane primitive)

    private var peerDisconnectBannerView: NSView?

    /// The banner's text and buttons while it shows; for socket tests.
    private(set) var peerDisconnectBannerState: (text: String, buttons: [String])?

    /// Show (or replace) the remote-pane disconnect banner. Portal-layer
    /// hosted so it renders above the Metal surface; see the layering
    /// contract in the banner class comment.
    func showPeerDisconnectBanner(
        reason: String,
        onReconnect: (() -> Void)?,
        onClosePane: (() -> Void)?
    ) {
        hidePeerDisconnectBanner()
        let banner = PeerPaneDisconnectBanner(
            reason: reason,
            onReconnect: onReconnect,
            onClosePane: onClosePane
        )
        addSubview(banner, positioned: .above, relativeTo: nil)
        peerDisconnectBannerView = banner
        peerDisconnectBannerState = (
            reason,
            (onReconnect == nil ? [] : ["Reconnect"]) + ["Close Pane"]
        )
        needsLayout = true
    }

    func hidePeerDisconnectBanner() {
        peerDisconnectBannerView?.removeFromSuperview()
        peerDisconnectBannerView = nil
        peerDisconnectBannerState = nil
    }

    // MARK: - Origin cell banner (a mirrored pane whose terminal is elsewhere)

    private var paneOriginBannerView: NSView?

    /// The banner's text and buttons while it shows; for socket tests.
    private(set) var paneOriginBannerState: (text: String, buttons: [String])?

    func showPaneOriginBanner(text: String, actions: [(title: String, run: () -> Void)]) {
        hidePaneOriginBanner()
        let banner = PaneOriginBanner(text: text, actions: actions)
        addSubview(banner, positioned: .above, relativeTo: nil)
        paneOriginBannerView = banner
        paneOriginBannerState = (text, actions.map(\.title))
        needsLayout = true
    }

    func hidePaneOriginBanner() {
        paneOriginBannerView?.removeFromSuperview()
        paneOriginBannerView = nil
        paneOriginBannerState = nil
    }

    // MARK: - Relay pane offer for an ssh login (local panes)

    private var sshRelaySuggestionView: NSView?

    /// Whether the relay pane offer is on screen; for socket tests.
    var isShowingSSHRelaySuggestion: Bool { sshRelaySuggestionView != nil }

    /// Show (or replace) the offer to open `hostName` as a relay pane.
    func showSSHRelaySuggestion(
        hostName: String,
        onOpen: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        hideSSHRelaySuggestion()
        let banner = SSHRelaySuggestionBanner(hostName: hostName, onOpen: onOpen, onDismiss: onDismiss)
        addSubview(banner, positioned: .above, relativeTo: nil)
        sshRelaySuggestionView = banner
        needsLayout = true
    }

    /// Test hook: click the banner's open (`open: true`) or dismiss button.
    /// False when no banner is showing.
    func pressSSHRelaySuggestion(open: Bool) -> Bool {
        guard let banner = sshRelaySuggestionView as? SSHRelaySuggestionBanner else { return false }
        banner.press(open: open)
        return true
    }

    func hideSSHRelaySuggestion() {
        sshRelaySuggestionView?.removeFromSuperview()
        sshRelaySuggestionView = nil
    }

    // MARK: - A pane whose shell is not attached yet

    private var shellWaitView: ShellWaitView?
    private var shellWaitTimer: DispatchWorkItem?

    var showsShellWait: Bool { shellWaitView != nil }

    /// Cover the pane with a spinner until `hideShellWait`, at once or `after`
    /// a delay.
    func showShellWait(after delay: DispatchTimeInterval? = nil) {
        hideShellWait()
        guard let delay else {
            let view = ShellWaitView(background: GhosttyApp.shared.defaultBackgroundColor)
            addSubview(view, positioned: .above, relativeTo: nil)
            shellWaitView = view
            needsLayout = true
            return
        }
        let timer = DispatchWorkItem { [weak self] in self?.showShellWait() }
        shellWaitTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: timer)
    }

    func hideShellWait() {
        shellWaitTimer?.cancel()
        shellWaitTimer = nil
        shellWaitView?.removeFromSuperview()
        shellWaitView = nil
    }

    // MARK: - A new terminal the background service could not take

    private var daemonFallbackBannerView: NSView?

    /// The banner's reason code and text while it shows; for socket tests.
    private(set) var daemonFallbackBannerState: (code: String, text: String)?

    func showDaemonFallbackBanner(code: String, text: String, onDismiss: @escaping () -> Void) {
        hideDaemonFallbackBanner()
        let banner = DaemonFallbackBanner(text: text, onDismiss: onDismiss)
        addSubview(banner, positioned: .above, relativeTo: nil)
        daemonFallbackBannerView = banner
        daemonFallbackBannerState = (code, text)
        needsLayout = true
    }

    /// Test hook: click the banner's Dismiss. False when no banner shows.
    func pressDaemonFallbackDismiss() -> Bool {
        guard let banner = daemonFallbackBannerView as? DaemonFallbackBanner else { return false }
        banner.pressDismiss()
        return true
    }

    func hideDaemonFallbackBanner() {
        daemonFallbackBannerView?.removeFromSuperview()
        daemonFallbackBannerView = nil
        daemonFallbackBannerState = nil
        needsLayout = true
    }

    // MARK: - A restored shell and the Claude session it ran

    private var claudeResumeBannerView: NSView?
    private var claudeResumeBannerTimer: DispatchWorkItem?

    /// The banner's restore state and text while it shows; for socket tests.
    private(set) var claudeResumeBannerState: (state: String, text: String)?

    /// Say what a restore did with the Claude session this pane's shell ran.
    /// A reopened session needs no answer, so that banner goes by itself.
    func showClaudeResumeBanner(state: String, text: String, dismissAfter: DispatchTimeInterval?) {
        hideClaudeResumeBanner()
        let banner = DaemonFallbackBanner(text: text, onDismiss: { [weak self] in self?.hideClaudeResumeBanner() })
        addSubview(banner, positioned: .above, relativeTo: nil)
        claudeResumeBannerView = banner
        claudeResumeBannerState = (state, text)
        needsLayout = true
        if let dismissAfter {
            let timer = DispatchWorkItem { [weak self] in self?.hideClaudeResumeBanner() }
            claudeResumeBannerTimer = timer
            DispatchQueue.main.asyncAfter(deadline: .now() + dismissAfter, execute: timer)
        }
    }

    func hideClaudeResumeBanner() {
        claudeResumeBannerTimer?.cancel()
        claudeResumeBannerTimer = nil
        claudeResumeBannerView?.removeFromSuperview()
        claudeResumeBannerView = nil
        claudeResumeBannerState = nil
        needsLayout = true
    }

    func setInactiveOverlay(color: NSColor, opacity: CGFloat, visible: Bool) {
        let clampedOpacity = max(0, min(1, opacity))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        inactiveOverlayView.layer?.backgroundColor = color.withAlphaComponent(clampedOpacity).cgColor
        inactiveOverlayView.isHidden = !(visible && clampedOpacity > 0.0001)
        CATransaction.commit()
    }

    func setNotificationRing(visible: Bool, latestUnreadID: UUID?) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.setNotificationRing(visible: visible, latestUnreadID: latestUnreadID)
            }
            return
        }

        let decision = NotificationLapPolicy.decide(
            hasUnread: visible,
            latestUnreadID: latestUnreadID,
            lastLappedID: lastLappedNotificationID,
            isVisibleInUI: surfaceView.isVisibleInUI && window != nil,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
        lastLappedNotificationID = decision.lastLappedID
        syncCardRing()
        cardRingView.apply(ring: decision.ring)
        if decision.playLap {
            cardRingView.playLap()
        }
    }

    func cursorRectInWindow() -> NSRect? {
        surfaceView.cursorRectInWindow()
    }

    func playTransitionGlow(delay: CFTimeInterval) {
        syncCardRing()
        cardRingView.playTransitionGlow(delay: delay)
    }

    /// Keeps the terminal grid at the size this view has now while its frame
    /// slides. The scroll view clips the grid while the frame is smaller and
    /// shows the terminal background beside it while the frame is larger.
    func holdTerminalSizeForTransition() {
        transitionHeldTerminalSize = nil
        synchronizeGeometryAndContent()
        guard scrollView.bounds.width > 1, scrollView.bounds.height > 1 else { return }
        transitionHeldTerminalSize = scrollView.bounds.size
    }

    /// Keeps the terminal grid at the size it will have once this view is
    /// `hostedSize`, for a slide that ends there. The grid takes that size now
    /// and stays at it while the frame slides toward it.
    func holdTerminalSize(forHostedSize hostedSize: NSSize) {
        let imeBarHeight = imeInputBarHostingView == nil ? 0 : max(0, imeBarCurrentHeight)
        let terminalBounds = NSRect(
            x: 0, y: 0,
            width: hostedSize.width,
            height: max(0, hostedSize.height - imeBarHeight)
        )
        let terminalSize = paddedTerminalFrame(in: terminalBounds).size
        guard terminalSize.width > 1, terminalSize.height > 1 else { return }
        transitionHeldTerminalSize = terminalSize
        synchronizeGeometryAndContent()
    }

    func releaseTerminalSizeHold() {
        guard transitionHeldTerminalSize != nil else { return }
        transitionHeldTerminalSize = nil
        synchronizeGeometryAndContent()
    }

    func holdNotificationRing(for duration: CFTimeInterval) {
        cardRingView.holdNotificationRing(for: duration)
    }

    override var isHidden: Bool {
        didSet { syncCardRing() }
    }

    private func paddedTerminalFrame(in terminalBounds: NSRect) -> NSRect {
        // The sides are Ghostty's `window-padding-x` (see the pane padding override),
        // so the app insets only the top and bottom.
        let padded = PanePaddingSettings.contentRect(
            in: terminalBounds,
            horizontal: 0,
            top: PanePaddingSettings.currentTop,
            bottom: PanePaddingSettings.currentBottom
        )
        guard let surface = surfaceView.surface else { return padded }
        let size = ghostty_surface_size(surface)
        let scale = window?.backingScaleFactor ?? layer?.contentsScale ?? 1
        return PanePaddingSettings.gridSnapped(padded, cellHeightPx: CGFloat(size.cell_height_px), scale: scale)
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        syncCardRing()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncCardRing()
        resumeFocusAwaitingGeometry()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        syncCardRing()
    }

    /// Keeps the card ring beside this view in the portal host: same parent,
    /// directly above it, framed to the whole card, hidden with it. Outside the
    /// portal host (no bonsplit card around the surface) the ring is detached.
    private func syncCardRing() {
        guard let host = superview as? WindowTerminalHostView else {
            if cardRingView.superview != nil { cardRingView.removeFromSuperview() }
            return
        }
        if cardRingView.superview !== host {
            host.addSubview(cardRingView, positioned: .above, relativeTo: self)
        } else if let ringIndex = host.subviews.firstIndex(of: cardRingView),
                  let selfIndex = host.subviews.firstIndex(of: self),
                  ringIndex < selfIndex {
            host.addSubview(cardRingView, positioned: .above, relativeTo: self)
        }
        let gap = PaneGapSettings.current
        cardRingView.glowPadding = CardRingGeometry.glowPadding(gap: gap)
        cardRingView.frame = CardRingGeometry.ringViewFrame(forSurfaceFrame: frame, gap: gap)
        cardRingView.alphaValue = isHidden ? 0 : 1
    }

    /// Indicates whether one or more peer-federation clients are
    /// currently attached to this pane. Drawn as a teal ring around
    /// the surface; orthogonal to the (blue) notification ring so
    /// both can be lit at once.
    func setPeerRing(visible: Bool) {
        setPeerRing(visible: visible, count: visible ? 1 : 0)
    }

    /// Show / hide the teal peer-attached ring. When attached, a
    /// small numbered badge ("1", "2", … "9+") is drawn in the
    /// top-right of the surface so the host can see at a glance how
    /// many clients are mirroring this pane.
    func setPeerRing(visible: Bool, count: Int) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.setPeerRing(visible: visible, count: count)
            }
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        peerRingOverlayView.isHidden = !visible
        peerRingLayer.opacity = visible ? PeerRingStyle.opacity : 0
        let showBadge = visible && count >= 1
        if showBadge {
            let label = count > 9 ? "9+" : "\(count)"
            // Pad with NBSP on each side so the pill has a bit of
            // visual breathing room around the digit.
            peerCountBadgeLabel.stringValue = "\u{00A0}\(label)\u{00A0}"
            peerCountBadgeLabel.isHidden = false
        } else {
            peerCountBadgeLabel.isHidden = true
        }
        CATransaction.commit()
    }

    /// Mount or remove the bottom-right scroll-to-bottom button.
    ///
    /// Mirrors `setSearchOverlay`'s contract: main-thread guard, idempotent
    /// re-entry (swap `rootView` instead of rebuilding, or the SwiftUI `@State`
    /// hover flag is lost on every `updateNSView`), and a superview-repair
    /// branch so the button survives portal reparenting.
    ///
    /// Mounted with `positioned: .above, relativeTo: nil` — unlike the search
    /// overlay, which uses a plain `addSubview` and therefore sits *under*
    /// anything added later (peer disconnect banner, peer host strip, IME bar).
    /// Frame is assigned in `synchronizeGeometryAndContent`.
    func setScrollToBottomOverlay(visible: Bool) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.setScrollToBottomOverlay(visible: visible)
            }
            return
        }

        guard visible, let terminalSurface = surfaceView.terminalSurface else {
            scrollToBottomHostingView?.removeFromSuperview()
            scrollToBottomHostingView = nil
            return
        }

        let rootView = ScrollToBottomButton { [weak terminalSurface] in
            _ = terminalSurface?.performBindingAction("scroll_to_bottom")
        }

        if let overlay = scrollToBottomHostingView {
            overlay.rootView = TermMeshHostedRoot(rootView)
            if overlay.superview !== self {
                overlay.removeFromSuperview()
                addSubview(overlay, positioned: .above, relativeTo: nil)
            }
            needsLayout = true
            return
        }

        let overlay = NSHostingView(rootView: TermMeshHostedRoot(rootView))
        addSubview(overlay, positioned: .above, relativeTo: nil)
        scrollToBottomHostingView = overlay
        needsLayout = true
    }

    /// Names the viewer whose size this pane is following while it is drawn
    /// smaller than its own bounds, and why; nil removes the label.
    func setRemoteSizeIndicator(_ indicator: RemoteSizeIndicator?, onTakeBack: @escaping () -> Void) {
        guard indicator != remoteSizeIndicator else { return }
        remoteSizeIndicator = indicator
        guard let indicator else {
            remoteSizeIndicatorHostingView?.removeFromSuperview()
            remoteSizeIndicatorHostingView = nil
            return
        }
        let rootView = RemoteSizeIndicatorPill(indicator: indicator, onTap: onTakeBack)
        if let overlay = remoteSizeIndicatorHostingView {
            overlay.rootView = TermMeshHostedRoot(rootView)
        } else {
            let overlay = NSHostingView(rootView: TermMeshHostedRoot(rootView))
            addSubview(overlay, positioned: .above, relativeTo: nil)
            remoteSizeIndicatorHostingView = overlay
        }
        needsLayout = true
    }

    func setSearchOverlay(searchState: TerminalSurface.SearchState?) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.setSearchOverlay(searchState: searchState)
            }
            return
        }

        // Layering contract: keep terminal Cmd+F UI inside this portal-hosted AppKit view.
        // SwiftUI panel-level overlays can fall behind portal-hosted terminal surfaces.
        guard let terminalSurface = surfaceView.terminalSurface,
              let searchState else {
            searchOverlayHostingView?.removeFromSuperview()
            searchOverlayHostingView = nil
            return
        }

        let tabId = terminalSurface.tabId
        let surfaceId = terminalSurface.id
        let rootView = SurfaceSearchOverlay(
            tabId: tabId,
            surfaceId: surfaceId,
            searchState: searchState,
            onMoveFocusToTerminal: { [weak self] in
                self?.moveFocus()
            },
            onNavigateSearch: { [weak terminalSurface] action in
                _ = terminalSurface?.performBindingAction(action)
            },
            onClose: { [weak self, weak terminalSurface] in
                terminalSurface?.searchState = nil
                self?.moveFocus()
            }
        )

        if let overlay = searchOverlayHostingView {
            overlay.rootView = TermMeshHostedRoot(rootView)
            if overlay.superview !== self {
                overlay.removeFromSuperview()
                addSubview(overlay)
                NSLayoutConstraint.activate([
                    overlay.topAnchor.constraint(equalTo: topAnchor),
                    overlay.bottomAnchor.constraint(equalTo: bottomAnchor),
                    overlay.leadingAnchor.constraint(equalTo: leadingAnchor),
                    overlay.trailingAnchor.constraint(equalTo: trailingAnchor),
                ])
            }
            return
        }

        let overlay = NSHostingView(rootView: TermMeshHostedRoot(rootView))
        overlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: topAnchor),
            overlay.bottomAnchor.constraint(equalTo: bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        searchOverlayHostingView = overlay
    }

    // MARK: - IME Input Bar

    func toggleIMEInputBar(workingDirectory: String? = nil) {
        if imeInputBarHostingView != nil {
            dismissIMEInputBar()
            return
        }

        let rootView = IMEInputBar(
            onSubmit: { [weak self] text -> Bool in
                guard let self = self else { return false }
                let shelfImagePaths = self.findIMETextView()?.shelfImageAttachmentPaths() ?? []
                if !shelfImagePaths.isEmpty,
                   let surface = self.surfaceView.terminalSurface {
                    surface.sendShelfIMEText(text, replacing: shelfImagePaths)
                    return true
                }
                // Image paths (from IME paste) must go through bracketed paste
                // (ghostty_surface_text) so Claude Code recognizes them as images
                // ([Image #1]) instead of treating the path as typed text.
                if text.range(of: #"/tmp/clipboard-\d+\.png"#, options: .regularExpression) != nil,
                   let surface = self.surfaceView.terminalSurface {
                    surface.sendText(text)
                    surface.sendSurfaceKeyPress(keycode: 0x24, text: "\r")
                    return true
                } else if self.surfaceView.surface != nil {
                    self.surfaceView.sendIMETextResult(text) { result in
                        if case .failure = result { NSSound.beep() }
                    }
                    return true
                } else {
                    // Surface temporarily nil (pane re-creation) — retry once after 50ms
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                        guard let self, self.surfaceView.surface != nil else {
                            NSSound.beep()
                            return
                        }
                        self.surfaceView.sendIMETextResult(text) { result in
                            if case .failure = result { NSSound.beep() }
                        }
                    }
                    // Return false since the actual send is deferred; caller should not clear text
                    return false
                }
            },
            onBroadcast: { text in
                NotificationCenter.default.post(
                    name: .termMeshBroadcastIMEText,
                    object: nil,
                    userInfo: ["text": text]
                )
            },
            onClose: { [weak self] in
                self?.dismissIMEInputBar()
            },
            onCtrlC: { [weak self] in
                guard let self, let surface = self.surfaceView.surface else { return }
                // Send Ctrl+C as key event (enables Claude double Ctrl+C exit detection)
                var keyEvent = ghostty_input_key_s()
                keyEvent.action = GHOSTTY_ACTION_PRESS
                keyEvent.keycode = 8  // 'c' key
                keyEvent.mods = GHOSTTY_MODS_CTRL
                keyEvent.consumed_mods = GHOSTTY_MODS_NONE
                keyEvent.unshifted_codepoint = 0x63  // 'c'
                keyEvent.composing = false
                keyEvent.text = nil
                _ = ghostty_surface_key(surface, keyEvent)
                keyEvent.action = GHOSTTY_ACTION_RELEASE
                _ = ghostty_surface_key(surface, keyEvent)
            },
            onStopAllAgents: {
                NotificationCenter.default.post(
                    name: .termMeshStopAllAgents,
                    object: nil
                )
            },
            agentMentions: self.imeAgentMentions(),
            onAgentMentionSend: { [weak self] mention, text in
                self?.sendIMEAgentMention(mention: mention, text: text) ?? false
            },
            onSendKey: { [weak self] keycode, mods in
                guard let self, let surface = self.surfaceView.surface else { return }
                // Map virtual keycode → unshifted Unicode codepoint.
                // Ctrl+key combos (Ctrl+U, Ctrl+L, etc.) need the codepoint
                // for Ghostty to derive the correct control character (codepoint & 0x1F).
                let codepoint: UInt32 = {
                    switch keycode {
                    case 0x00: return 0x61  // a
                    case 0x08: return 0x63  // c
                    case 0x09: return 0x76  // v
                    case 0x0D: return 0x77  // w
                    case 0x0E: return 0x65  // e
                    case 0x0F: return 0x72  // r
                    case 0x20: return 0x75  // u
                    case 0x25: return 0x6C  // l
                    case 0x26: return 0x6A  // j
                    case 0x28: return 0x6B  // k
                    case 0x30: return 0x09  // tab
                    case 0x33: return 0x08  // backspace
                    case 0x35: return 0x1B  // escape
                    case 0x75: return 0x7F  // forward delete
                    default:   return 0     // arrows, etc.
                    }
                }()
                var keyEvent = ghostty_input_key_s()
                keyEvent.action = GHOSTTY_ACTION_PRESS
                keyEvent.keycode = UInt32(keycode)
                keyEvent.mods = ghostty_input_mods_e(rawValue: mods)
                keyEvent.consumed_mods = GHOSTTY_MODS_NONE
                keyEvent.unshifted_codepoint = codepoint
                keyEvent.composing = false
                keyEvent.text = nil
                _ = ghostty_surface_key(surface, keyEvent)
                keyEvent.action = GHOSTTY_ACTION_RELEASE
                _ = ghostty_surface_key(surface, keyEvent)
            },
            workingDirectory: workingDirectory,
            slashCommandAliases: self.imeSlashCommandAliases()
        )

        let overlay = NSHostingView(rootView: TermMeshHostedRoot(rootView))
        addSubview(overlay)
        imeInputBarHostingView = overlay

        // Reset height to persisted value, clamped to leave the terminal visible.
        let minBar = Self.imeMinBarHeight
        let minTerm = Self.imeMinTerminalHeight
        let maxInitialBarHeight = bounds.height < minBar + minTerm
            ? bounds.height * 0.5
            : bounds.height - minTerm
        imeBarCurrentHeight = min(IMEInputBarSettings.height, max(0, maxInitialBarHeight))

        // Add drag handle for resizing
        let handle = IMEBarDragHandle()
        handle.currentHeight = imeBarCurrentHeight
        handle.onHeightChange = { [weak self] newHeight in
            guard let self else { return }
            self.imeBarCurrentHeight = newHeight
            handle.currentHeight = newHeight
            self.needsLayout = true
        }
        addSubview(handle, positioned: .above, relativeTo: overlay)
        imeBarDragHandle = handle

        // Trigger layout to position the bar at the bottom and shrink the terminal
        needsLayout = true

        // Explicitly move focus to IMETextView after the next layout pass.
        // Without this, applyFirstResponderIfNeeded fires before SwiftUI materializes
        // the IMETextView, finds nil, and steals focus back to the terminal — causing
        // the "first open input dropped" bug.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            if let imeTextView = self.findIMETextView() {
                window.makeFirstResponder(imeTextView)
            }
        }
    }

    private func imeTeamLocation() -> (teamName: String, panelId: UUID, workspaceId: UUID, tabManager: TabManager)? {
        guard let located = AppDelegate.shared?.locateGhosttySurface(surfaceView.surface),
              let teamName = TeamOrchestrator.shared.teamName(
                containingPanelId: located.panelId,
                workspaceId: located.workspaceId
              ) else { return nil }
        return (teamName, located.panelId, located.workspaceId, located.tabManager)
    }

    private func imeAgentMentions() -> [IMEAgentMention] {
        guard let located = AppDelegate.shared?.locateGhosttySurface(surfaceView.surface) else { return [] }
        let targets = TeamOrchestrator.shared.agentMentionTargets(
            containingPanelId: located.panelId,
            workspaceId: located.workspaceId
        )
        guard !targets.isEmpty else { return [] }

        var mentions: [IMEAgentMention] = [
            IMEAgentMention(
                mention: "all",
                title: "@all",
                subtitle: "Route to all agents",
                isBroadcast: true
            )
        ]
        mentions.append(contentsOf: targets.map { target in
            let detail = [target.agentType, target.cli, target.model]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            return IMEAgentMention(
                mention: target.name,
                title: "@\(target.name)",
                subtitle: detail.isEmpty ? target.teamName : detail,
                isBroadcast: false
            )
        })
        return mentions
    }

    private func imeSlashCommandAliases() -> [String: String] {
        guard isCodexLikePane() else { return [:] }
        return [
            "/team": "~/.codex/prompts/team.md",
            "/team-up": "~/.codex/prompts/team-up.md",
            "/tm": "~/.codex/prompts/tm.md",
            "/tm-op": "~/.codex/prompts/tm-op.md",
            "/tm-bench": "~/.codex/prompts/tm-bench.md",
            "/watch": "~/.codex/prompts/watch.md",
            "/release": "~/.codex/prompts/release.md",
            "/rc": "~/.codex/prompts/rc.md",
        ]
    }

    private func isCodexLikePane() -> Bool {
        guard let located = AppDelegate.shared?.locateGhosttySurface(surfaceView.surface) else {
            return false
        }

        let panelId = located.panelId
        let orchestrator = TeamOrchestrator.shared

        for team in orchestrator.teams.values {
            if team.leaderPanelId == panelId {
                // Check if it's a codex leader (non-adopted mode)
                if team.leaderMode.lowercased() == "codex" {
                    return true
                }
                // Check if it's an adopted codex leader (detected via leaderCli)
                if team.leaderMode == "adopted" && team.leaderCli?.lowercased() == "codex" {
                    return true
                }
            }
            if team.agents.contains(where: {
                $0.panelId == panelId &&
                    ($0.cli.lowercased() == "codex" || $0.launchCommand.lowercased().contains("codex"))
            }) {
                return true
            }
        }

        guard let workspace = located.tabManager.tabs.first(where: { $0.id == located.workspaceId }),
              let panel = workspace.panels[panelId] as? TerminalPanel else {
            return false
        }
        let title = panel.displayTitle.lowercased()
        return title.contains("codex") || title.contains("gpt-")
    }

    private enum IMEAgentDispatchKind {
        case message(String)
        case task(String)
        case ping(String)
    }

    private func classifyIMEAgentDispatch(_ raw: String) -> IMEAgentDispatchKind {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        let taskPrefixes = ["task ", "delegate ", "작업 ", "일감 "]
        if trimmed.hasPrefix(":") {
            let body = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            return .task(body.isEmpty ? trimmed : body)
        }
        for prefix in taskPrefixes where lower.hasPrefix(prefix) {
            let body = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return .task(body.isEmpty ? trimmed : body)
        }

        if lower == "ping" || lower.contains("ping") || lower.contains("pong") ||
            lower.contains("핑") || lower.contains("퐁") {
            return .ping(trimmed)
        }
        return .message(trimmed)
    }

    private func imeAgentDispatchLabel(_ mode: IMEAgentDispatchKind) -> String {
        switch mode {
        case .message: return "MESSAGE"
        case .task: return "TASK"
        case .ping: return "PING"
        }
    }

    private func imeLeaderRoutingRequest(
        teamName: String,
        mention: String,
        body: String,
        mode: IMEAgentDispatchKind,
        targets: [TeamOrchestrator.AgentMentionTarget]
    ) -> String {
        let targetNames = targets.map(\.name)
        let targetLine = mention.lowercased() == "all" || mention.lowercased() == "team"
            ? "@all (\(targetNames.joined(separator: ", ")))"
            : "@\(mention)"
        let commandHint: String
        switch mode {
        case .ping:
            commandHint = Self.imeCorrelatedRoutingHint(
                mention: mention, targetCount: targetNames.count, isPing: true
            )
        case .message:
            commandHint = Self.imeCorrelatedRoutingHint(
                mention: mention, targetCount: targetNames.count, isPing: false
            )
        case .task:
            commandHint = targetNames.count > 1
                ? "Create/delegate a trackable task for each listed target with `tm-agent delegate`, then wait/collect and summarize results."
                : "Create/delegate a trackable task for @\(mention) with `tm-agent delegate`, then wait/collect and summarize the result."
        }

        return """
        IME ROUTING REQUEST
        TEAM: \(teamName)
        TARGET: \(targetLine)
        MODE: \(imeAgentDispatchLabel(mode))
        USER_TEXT:
        \(body)

        ACTION:
        \(commandHint)
        Keep the leader in the loop. Do not treat this as already completed just because the IME box sent it.
        """
    }

    /// MESSAGE is conversational, so its completion is the response rather
    /// than a task-board transition. A plain `send` only submits the turn; a
    /// native pane's answer then remains in its transcript and result file.
    /// Require the CLI's one-shot correlation mailbox so the answer returns
    /// to the leader process that issued the send.
    static func imeCorrelatedRoutingHint(
        mention: String,
        targetCount: Int,
        isPing: Bool
    ) -> String {
        let target = targetCount > 1 ? "each target" : "@\(mention)"
        let action = isPing
            ? "Send the ping to \(target) with"
            : "Forward this as a leader-mediated message to \(target) with"
        let fanout = targetCount > 1
            ? " Run one correlated command per roster instance concurrently and apply a 300-second bounded deadline to each; summarize completed replies and explicit timeouts."
            : ""
        return "\(action) "
            + "`tm-agent send <target> '<USER_TEXT>' --expect-reply --reply-timeout 300` "
            + "(for a duplicated name, read its durable ID from the supplied roster or "
            + "`tm-agent status` and include `--agent-instance-id <id>`), then summarize "
            + "the correlated reply returned by each command. Do not use plain `send` plus "
            + "`tm-agent msg list`: plain sends do not publish native-pane turn results to "
            + "the leader message channel." + fanout
    }

    private func sendIMEAgentMention(mention: String, text: String) -> Bool {
        guard let location = imeTeamLocation() else {
            NSSound.beep()
            return false
        }
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            NSSound.beep()
            return false
        }

        let dispatch = classifyIMEAgentDispatch(normalized)
        let messageBody: String
        switch dispatch {
        case .message(let body), .task(let body), .ping(let body):
            messageBody = body
        }
        guard !messageBody.isEmpty else {
            NSSound.beep()
            return false
        }

        let allTargets = TeamOrchestrator.shared.agentMentionTargets(
            containingPanelId: location.panelId,
            workspaceId: location.workspaceId
        )
        let resolvedTargets: [TeamOrchestrator.AgentMentionTarget]
        switch mention.lowercased() {
        case "all", "team":
            resolvedTargets = allTargets
        default:
            resolvedTargets = allTargets.filter { $0.name.lowercased() == mention.lowercased() }
        }
        guard !resolvedTargets.isEmpty else {
            NSSound.beep()
            return false
        }

        let request = imeLeaderRoutingRequest(
            teamName: location.teamName,
            mention: mention,
            body: messageBody,
            mode: dispatch,
            targets: resolvedTargets
        )
        let sent = TeamOrchestrator.shared.sendToLeader(
            teamName: location.teamName,
            text: request,
            tabManager: location.tabManager
        )
        if !sent { NSSound.beep() }
        return sent
    }

    private func dismissIMEInputBar() {
        imeBarDragHandle?.removeFromSuperview()
        imeBarDragHandle = nil
        imeInputBarHostingView?.removeFromSuperview()
        imeInputBarHostingView = nil
        // Re-layout to restore terminal to full size
        needsLayout = true
        // Only restore focus if the surface view is still in a valid window hierarchy.
        // During window close or tab switch, moveFocus would target a detached view.
        guard window != nil, surfaceView.window != nil else { return }
        moveFocus()
    }

    /// Finds the IMETextView inside the IME input bar hosting view (if active).
    func findIMETextView() -> IMETextView? {
        guard let hostingView = imeInputBarHostingView else { return nil }
        return Self.findSubview(of: IMETextView.self, in: hostingView)
    }

    /// The Shelf spans the whole window, so a pane that is no longer on screen
    /// must not leave it up as a paste target the user cannot see.
    override func viewDidHide() {
        super.viewDidHide()
        dismissPasteShelfOverlay()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        resumeFocusAwaitingGeometry()
    }

    private func togglePasteShelfOverlay() {
        if pasteShelfContainerView != nil {
            dismissPasteShelfOverlay()
        } else {
            showPasteShelfOverlay()
        }
    }

    private func showPasteShelfOverlay() {
        guard let window else { return }
        // One Shelf per window: a Shelf another pane opened closes first,
        // taking its key monitor with it.
        PasteShelfWindowContainerView.installed(in: window)?.dismiss?()
        PasteShelfStore.shared.sweepExpired()
        // Images cannot be selected from a terminal in the same way text can.
        // Import a freshly copied system image as the user opens Shelf instead;
        // it joins the list once it is processed off the main thread.
        Task { await PasteShelfStore.shared.captureImageIfNeeded() }
        pasteShelfOverlayState.resetForPresentation()
        let rootView = PasteShelfOverlay(
            store: .shared,
            state: pasteShelfOverlayState,
            onPaste: { [weak self] item in
                self?.insertPasteShelfItem(item)
                self?.dismissPasteShelfOverlay()
            },
            onClose: { [weak self] in self?.dismissPasteShelfOverlay() }
        )
        guard let container = PasteShelfWindowContainerView.install(
            NSHostingView(rootView: TermMeshHostedRoot(rootView)),
            in: window,
            dismiss: { [weak self] in self?.dismissPasteShelfOverlay() }
        ) else { return }
        pasteShelfContainerView = container
        installPasteShelfKeyMonitor()
        focusPasteShelfSearchField()
    }

    /// SwiftUI creates the search field's NSTextField during the hosting
    /// view's first layout pass, so the lookup can miss right after install.
    /// Returns whether the field holds focus now; a miss schedules a retry.
    @discardableResult
    private func focusPasteShelfSearchField(retriesRemaining: Int = 3) -> Bool {
        guard let container = pasteShelfContainerView, let window = container.window else { return false }
        if let field = Self.findSubview(of: NSTextField.self, in: container) {
            return window.makeFirstResponder(field)
        }
        guard retriesRemaining > 0 else { return false }
        DispatchQueue.main.async { [weak self] in
            self?.focusPasteShelfSearchField(retriesRemaining: retriesRemaining - 1)
        }
        return false
    }

    private func dismissPasteShelfOverlay() {
        let shelfHadFocus = pasteShelfContainerView.map { container in
            (window?.firstResponder as? NSView)?.isDescendant(of: container) == true
        } ?? false
        pasteShelfContainerView?.removeFromSuperview()
        pasteShelfContainerView = nil
        if let pasteShelfKeyMonitor {
            NSEvent.removeMonitor(pasteShelfKeyMonitor)
            self.pasteShelfKeyMonitor = nil
        }
        // Removing the search field leaves focus with the window; hand it back
        // to the pane the Shelf pastes into.
        guard shelfHadFocus, window != nil, surfaceView.window != nil, !isHiddenOrHasHiddenAncestor else { return }
        moveFocus()
    }

    private func installPasteShelfKeyMonitor() {
        pasteShelfKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  let container = self.pasteShelfContainerView,
                  event.window === self.window
            else { return event }

            // A content-view or theme-frame swap can detach the Shelf while
            // this pane stays in the window; a Shelf that is off screen must
            // not keep taking keys.
            guard container.window === event.window else {
                self.dismissPasteShelfOverlay()
                return event
            }

            // Focus moved off both the Shelf and its target pane (keyboard pane
            // navigation, for one): the key belongs to the newly focused view,
            // and Enter would otherwise paste into the pane the user left.
            if let responder = event.window?.firstResponder as? NSView,
               !responder.isDescendant(of: container),
               !responder.isDescendant(of: self) {
                self.dismissPasteShelfOverlay()
                return event
            }

            let items = PasteShelfStore.shared.filteredItems(matching: self.pasteShelfOverlayState.searchQuery)

            // Let the native text field receive typing, cursor movement, and
            // deletion while a search query is being edited — but keep the
            // navigation keys, so a user can search and then pick a result
            // with the keyboard, as the footer hint promises.
            if let responder = event.window?.firstResponder as? NSView,
               responder.isDescendant(of: container) {
                // Return, Esc and the arrows commit or cancel an IME
                // composition; taking them here would paste or close on a
                // query the user has not finished typing.
                if let textView = responder as? NSTextView, textView.hasMarkedText() {
                    return event
                }
                switch event.keyCode {
                case 126: // Up
                    self.pasteShelfOverlayState.moveSelection(by: -1, itemCount: items.count)
                case 125: // Down
                    self.pasteShelfOverlayState.moveSelection(by: 1, itemCount: items.count)
                case 36: // Return
                    guard items.indices.contains(self.pasteShelfOverlayState.selectedIndex) else { return nil }
                    self.insertPasteShelfItem(items[self.pasteShelfOverlayState.selectedIndex])
                    self.dismissPasteShelfOverlay()
                case 53: // Escape
                    self.dismissPasteShelfOverlay()
                default:
                    return event
                }
                return nil
            }
            switch event.keyCode {
            case 126: // Up
                self.pasteShelfOverlayState.moveSelection(by: -1, itemCount: items.count)
            case 125: // Down
                self.pasteShelfOverlayState.moveSelection(by: 1, itemCount: items.count)
            case 36: // Return
                if items.indices.contains(self.pasteShelfOverlayState.selectedIndex) {
                    self.insertPasteShelfItem(items[self.pasteShelfOverlayState.selectedIndex])
                    self.dismissPasteShelfOverlay()
                }
            case 53: // Escape
                self.dismissPasteShelfOverlay()
            case 9 where event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .shift]: // Cmd+Shift+V
                self.dismissPasteShelfOverlay()
            default:
                // Focus can land back on the terminal while the Shelf is up
                // (the window becoming key again restores it). Plain typing
                // belongs in the search field, never in the shell: when the
                // field cannot take focus, the key is dropped instead.
                if event.modifierFlags.intersection([.command, .control]).isEmpty {
                    return self.focusPasteShelfSearchField() ? event : nil
                }
                return event
            }
            return nil
        }
    }

    private func insertPasteShelfItem(_ item: PasteShelfStore.Item) {
        if let imeTextView = findIMETextView() {
            switch item.kind {
            case .text:
                imeTextView.insertShelfText(item.text ?? "")
            case .image:
                if let url = PasteShelfStore.shared.imageURL(for: item) {
                    _ = imeTextView.insertImageAttachment(at: url)
                }
            }
            return
        }

        guard let terminal = surfaceView.terminalSurface else { return }
        switch item.kind {
        case .text:
            terminal.sendText(item.text ?? "")
        case .image:
            if let url = PasteShelfStore.shared.imageURL(for: item) {
                terminal.pasteShelfImage(at: url.path)
            }
        }
    }

    private static func findSubview<T: NSView>(of type: T.Type, in view: NSView) -> T? {
        for sub in view.subviews {
            if let match = sub as? T { return match }
            if let match = findSubview(of: type, in: sub) { return match }
        }
        return nil
    }

    private func dropZoneOverlayFrame(for zone: DropZone, in size: CGSize) -> CGRect {
        let padding: CGFloat = 4
        switch zone {
        case .center:
            return CGRect(x: padding, y: padding, width: size.width - padding * 2, height: size.height - padding * 2)
        case .left:
            return CGRect(x: padding, y: padding, width: size.width / 2 - padding, height: size.height - padding * 2)
        case .right:
            return CGRect(x: size.width / 2, y: padding, width: size.width / 2 - padding, height: size.height - padding * 2)
        case .top:
            return CGRect(x: padding, y: size.height / 2, width: size.width - padding * 2, height: size.height / 2 - padding)
        case .bottom:
            return CGRect(x: padding, y: padding, width: size.width - padding * 2, height: size.height / 2 - padding)
        }
    }

    private static func rectApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect, epsilon: CGFloat = 0.5) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= epsilon &&
            abs(lhs.origin.y - rhs.origin.y) <= epsilon &&
            abs(lhs.size.width - rhs.size.width) <= epsilon &&
            abs(lhs.size.height - rhs.size.height) <= epsilon
    }

    func setDropZoneOverlay(zone: DropZone?) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.setDropZoneOverlay(zone: zone)
            }
            return
        }

        if let zone, (bounds.width <= 2 || bounds.height <= 2) {
            pendingDropZone = zone
#if DEBUG
            logDropZoneOverlay(event: "deferZeroBounds", zone: zone, frame: nil)
#endif
            return
        }

        let previousZone = activeDropZone
        activeDropZone = zone
        pendingDropZone = nil

        let previousFrame = dropZoneOverlayView.frame

        if let zone {
#if DEBUG
            if window == nil {
                logDropZoneOverlay(event: "showNoWindow", zone: zone, frame: nil)
            }
#endif
            let targetFrame = dropZoneOverlayFrame(for: zone, in: bounds.size)
            let isSameFrame = Self.rectApproximatelyEqual(previousFrame, targetFrame)
            let needsFrameUpdate = !isSameFrame
            let zoneChanged = previousZone != zone

            if !dropZoneOverlayView.isHidden && !needsFrameUpdate && !zoneChanged {
                return
            }

            dropZoneOverlayAnimationGeneration &+= 1
            dropZoneOverlayView.layer?.removeAllAnimations()

            if dropZoneOverlayView.isHidden {
                dropZoneOverlayView.frame = targetFrame
                dropZoneOverlayView.alphaValue = 0
                dropZoneOverlayView.isHidden = false
#if DEBUG
                recordDropOverlayShowAnimation()
#endif
#if DEBUG
                logDropZoneOverlay(event: "show", zone: zone, frame: targetFrame)
#endif

                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    dropZoneOverlayView.animator().alphaValue = 1
                } completionHandler: { [weak self] in
#if DEBUG
                    guard let self else { return }
                    guard self.activeDropZone == zone else { return }
                    self.logDropZoneOverlay(event: "showComplete", zone: zone, frame: targetFrame)
#endif
                }
                return
            }

#if DEBUG
            if needsFrameUpdate || zoneChanged {
                logDropZoneOverlay(event: "update", zone: zone, frame: targetFrame)
            }
#endif
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                if needsFrameUpdate {
                    dropZoneOverlayView.animator().frame = targetFrame
                }
                if dropZoneOverlayView.alphaValue < 1 {
                    dropZoneOverlayView.animator().alphaValue = 1
                }
            }
        } else {
            guard !dropZoneOverlayView.isHidden else { return }
            dropZoneOverlayAnimationGeneration &+= 1
            let animationGeneration = dropZoneOverlayAnimationGeneration
            dropZoneOverlayView.layer?.removeAllAnimations()
#if DEBUG
            logDropZoneOverlay(event: "hide", zone: nil, frame: nil)
#endif

            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                dropZoneOverlayView.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                guard let self else { return }
                guard self.dropZoneOverlayAnimationGeneration == animationGeneration else { return }
                guard self.activeDropZone == nil else { return }
                self.dropZoneOverlayView.isHidden = true
                self.dropZoneOverlayView.alphaValue = 1
#if DEBUG
                self.logDropZoneOverlay(event: "hideComplete", zone: nil, frame: nil)
#endif
            }
        }
    }

#if DEBUG
    private func logDropZoneOverlay(event: String, zone: DropZone?, frame: CGRect?) {
        let surface = surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil"
        let zoneText = zone.map { String(describing: $0) } ?? "none"
        let boundsText = String(format: "%.1fx%.1f", bounds.width, bounds.height)
        let frameText: String
        if let frame {
            frameText = String(
                format: "%.1f,%.1f %.1fx%.1f",
                frame.origin.x, frame.origin.y, frame.width, frame.height
            )
        } else {
            frameText = "-"
        }
        let signature = "\(event)|\(surface)|\(zoneText)|\(boundsText)|\(frameText)|\(dropZoneOverlayView.isHidden ? 1 : 0)"
        guard lastDropZoneOverlayLogSignature != signature else { return }
        lastDropZoneOverlayLogSignature = signature
        dlog(
            "terminal.dropOverlay event=\(event) surface=\(surface) zone=\(zoneText) " +
            "hidden=\(dropZoneOverlayView.isHidden ? 1 : 0) bounds=\(boundsText) frame=\(frameText)"
        )
    }
#endif

    func triggerFlash() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
#if DEBUG
            if let surfaceId = self.surfaceView.terminalSurface?.id {
                Self.recordFlash(for: surfaceId)
            }
#endif
            self.updateFlashPath()
            self.flashLayer.removeAllAnimations()
            self.flashLayer.opacity = 0
            let animation = CAKeyframeAnimation(keyPath: "opacity")
            animation.values = FocusFlashPattern.values.map { NSNumber(value: $0) }
            animation.keyTimes = FocusFlashPattern.keyTimes.map { NSNumber(value: $0) }
            animation.duration = FocusFlashPattern.duration
            animation.timingFunctions = FocusFlashPattern.curves.map { curve in
                switch curve {
                case .easeIn:
                    return CAMediaTimingFunction(name: .easeIn)
                case .easeOut:
                    return CAMediaTimingFunction(name: .easeOut)
                }
            }
            self.flashLayer.add(animation, forKey: "term-mesh.flash")
        }
    }

    func setVisibleInUI(_ visible: Bool) {
        let wasVisible = surfaceView.isVisibleInUI
        surfaceView.setVisibleInUI(visible)
        if wasVisible != visible, let terminalSurface = surfaceView.terminalSurface {
            // Occlusion is the lightweight, immediate pause: Ghostty stops the surface's
            // CVDisplayLink and ignores wakeup-driven draws while a workspace is hidden.
            // GPU unrealize remains debounced below so quick workspace switches do not
            // churn the swap chain. Keep focus ownership in the existing active-pane path.
            if visible {
                terminalSurface.setSurfaceVisibleForRenderer(true)
                terminalSurface.setOcclusion(true)
            } else {
                terminalSurface.setOcclusion(false)
                terminalSurface.setSurfaceVisibleForRenderer(false)
            }
        }
        isHidden = !visible
#if DEBUG
        if wasVisible != visible {
            debugLogWorkspaceSwitchTiming(
                event: "ws.term.visible",
                suffix: "surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") value=\(visible ? 1 : 0)"
            )
        }
#endif
        if !visible {
            // If we were focused, yield first responder.
            if let window, let fr = window.firstResponder as? NSView,
               fr === surfaceView || fr.isDescendant(of: surfaceView) {
                window.makeFirstResponder(nil)
            }
        } else {
            applyFirstResponderIfNeeded(isTransition: !wasVisible)
        }
    }

    /// SwiftUI re-runs `updateNSView` on unrelated redraws, and the window
    /// regaining key or the portal reparenting re-enter this path too. None
    /// of those may take focus from a text field the user is typing in; only
    /// becoming visible or active may.
    static func shouldReclaimFocus(
        isTransition: Bool,
        firstResponder: NSResponder?
    ) -> Bool {
        if isTransition { return true }
        guard let editor = firstResponder as? NSTextView else { return true }
        return !editor.isFieldEditor
    }

    /// Send a synthetic key press/release directly to the surface NSView.
    /// Bypasses ghostty_surface_text (and thus bracketed paste mode).
    func sendSyntheticKeyPress(keycode: UInt16, characters: String) {
        guard let window = surfaceView.window else { return }
        let ts = ProcessInfo.processInfo.systemUptime
        if let down = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ts, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: keycode
        ) {
            surfaceView.keyDown(with: down)
        }
        if let up = NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: [],
            timestamp: ts + 0.001, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: keycode
        ) {
            surfaceView.keyUp(with: up)
        }
    }

    func setActive(_ active: Bool) {
        let wasActive = isActive
        isActive = active
#if DEBUG
        if wasActive != active {
            debugLogWorkspaceSwitchTiming(
                event: "ws.term.active",
                suffix: "surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") value=\(active ? 1 : 0)"
            )
        }
#endif
        if !active { focusAwaitingGeometry = nil }
        if active {
            applyFirstResponderIfNeeded(isTransition: !wasActive)
        } else if let window,
                  let fr = window.firstResponder as? NSView,
                  fr === surfaceView || fr.isDescendant(of: surfaceView) {
            window.makeFirstResponder(nil)
        }
    }

#if DEBUG
    private func debugLogWorkspaceSwitchTiming(event: String, suffix: String) {
        guard let snapshot = AppDelegate.shared?.tabManager?.debugCurrentWorkspaceSwitchSnapshot() else {
            dlog("\(event) id=none \(suffix)")
            return
        }
        let dtMs = (CACurrentMediaTime() - snapshot.startedAt) * 1000
        dlog("\(event) id=\(snapshot.id) dt=\(String(format: "%.2fms", dtMs)) \(suffix)")
    }
#endif

    func moveFocus(from previous: GhosttySurfaceScrollView? = nil, delay: TimeInterval? = nil) {
#if DEBUG
        dlog("focus.moveFocus to=\(self.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil")")
#endif
        let work = { [weak self] in
            guard let self else { return }
            guard let window = self.window else { return }
            if let previous, previous !== self {
                _ = previous.surfaceView.resignFirstResponder()
            }
            // If IME bar is active in this pane, redirect focus to IMETextView.
            // findIMETextView() may return nil right after toggleIMEInputBar because
            // SwiftUI hasn't materialized the NSView subtree yet.  In that case,
            // schedule a retry so we don't accidentally send focus to the terminal.
            if self.imeInputBarHostingView != nil {
                if let imeTextView = self.findIMETextView() {
                    window.makeFirstResponder(imeTextView)
                } else {
                    // SwiftUI view not yet materialized — retry after layout pass
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let window = self.window else { return }
                        if let imeTextView = self.findIMETextView() {
                            window.makeFirstResponder(imeTextView)
                        }
                        // If still nil, IME bar was dismissed in the meantime — no-op
                    }
                }
            } else {
                window.makeFirstResponder(self.surfaceView)
            }
        }

        if let delay, delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { work() }
        } else {
            if Thread.isMainThread {
                work()
            } else {
                DispatchQueue.main.async { work() }
            }
        }
    }

#if DEBUG
    @discardableResult
    func debugSimulateFileDrop(paths: [String]) -> Bool {
        surfaceView.debugSimulateFileDrop(paths: paths)
    }

    func debugRegisteredDropTypes() -> [String] {
        surfaceView.debugRegisteredDropTypes()
    }

    func debugInactiveOverlayState() -> (isHidden: Bool, alpha: CGFloat) {
        (
            inactiveOverlayView.isHidden,
            inactiveOverlayView.layer?.backgroundColor.flatMap { NSColor(cgColor: $0)?.alphaComponent } ?? 0
        )
    }

    func debugNotificationRingState() -> (isHidden: Bool, lastLappedID: UUID?) {
        (cardRingView.isHidden, lastLappedNotificationID)
    }

    func debugHasSearchOverlay() -> Bool {
        guard let overlay = searchOverlayHostingView else { return false }
        return overlay.superview === self && !overlay.isHidden
    }

#endif

    /// Handle file/URL drops, forwarding to the terminal as shell-escaped paths.
    func handleDroppedURLs(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty else { return false }
        let content = urls
            .map { GhosttyNSView.escapeDropForShell($0.path) }
            .joined(separator: " ")
        #if DEBUG
        dlog("terminal.swiftUIDrop surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") urls=\(urls.map(\.lastPathComponent))")
        #endif
        surfaceView.terminalSurface?.sendText(content)
        return true
    }

    func terminalViewForDrop(at point: NSPoint) -> GhosttyNSView? {
        guard bounds.contains(point), !isHidden else { return nil }
        return surfaceView
    }

#if DEBUG
    /// Sends a synthetic Ctrl+D key press directly to the surface view.
    /// This exercises the same key path as real keyboard input (ghostty_surface_key),
    /// unlike `sendText`, which bypasses key translation.
    @discardableResult
    func sendSyntheticCtrlDForUITest(modifierFlags: NSEvent.ModifierFlags = [.control]) -> Bool {
        guard let window else { return false }
        window.makeFirstResponder(surfaceView)

        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let keyDown = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: timestamp,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{04}",
            charactersIgnoringModifiers: "d",
            isARepeat: false,
            keyCode: 2
        ) else { return false }

        guard let keyUp = NSEvent.keyEvent(
            with: .keyUp,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: timestamp + 0.001,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{04}",
            charactersIgnoringModifiers: "d",
            isARepeat: false,
            keyCode: 2
        ) else { return false }

        surfaceView.keyDown(with: keyDown)
        surfaceView.keyUp(with: keyUp)
        return true
    }
    #endif

    func ensureFocus(for tabId: UUID, surfaceId: UUID, attemptsRemaining: Int = 3) {
        func retry() {
            guard attemptsRemaining > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                self?.ensureFocus(for: tabId, surfaceId: surfaceId, attemptsRemaining: attemptsRemaining - 1)
            }
        }

        let hasUsablePortalGeometry: Bool = {
            let size = bounds.size
            return size.width > 1 && size.height > 1
        }()
        let isHiddenForFocus = isHiddenOrHasHiddenAncestor || surfaceView.isHiddenOrHasHiddenAncestor

        guard isActive else { return }
        guard surfaceView.terminalSurface?.searchState == nil else { return }
        // If IME bar is active, redirect focus there instead of the terminal surface.
        if let imeTextView = findIMETextView() {
            if let window { window.makeFirstResponder(imeTextView) }
            return
        }
        guard let window else {
            focusAwaitingGeometry = (tabId, surfaceId)
            return
        }
        guard surfaceView.isVisibleInUI else {
            retry()
            return
        }
        guard !isHiddenForFocus, hasUsablePortalGeometry else {
#if DEBUG
            dlog(
                "focus.ensure.defer surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
                "reason=hidden_or_tiny hidden=\(isHiddenForFocus ? 1 : 0) " +
                "frame=\(String(format: "%.1fx%.1f", bounds.width, bounds.height)) attempts=\(attemptsRemaining)"
            )
#endif
            focusAwaitingGeometry = (tabId, surfaceId)
            return
        }
        focusAwaitingGeometry = nil

        guard let delegate = AppDelegate.shared,
              let tabManager = delegate.tabManagerFor(tabId: tabId) ?? delegate.tabManager,
              tabManager.selectedTabId == tabId else {
            retry()
            return
        }

        guard let tab = tabManager.tabs.first(where: { $0.id == tabId }),
              let tabIdForSurface = tab.surfaceIdFromPanelId(surfaceId),
              let paneId = tab.bonsplitController.allPaneIds.first(where: { paneId in
                  tab.bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == tabIdForSurface })
              }) else {
            retry()
            return
        }

        guard tab.bonsplitController.selectedTab(inPane: paneId)?.id == tabIdForSurface,
              tab.bonsplitController.focusedPaneId == paneId else {
            retry()
            return
        }

        if let fr = window.firstResponder as? NSView,
           fr === surfaceView || fr.isDescendant(of: surfaceView) {
            return
        }

        // A window a socket command opened, or a session restore reopened,
        // stays out of key until something else makes it key; its surface
        // still takes first responder below.
        if !window.isKeyWindow,
           AppDelegate.shared?.isWindowAwaitingKey(window) != true {
            window.makeKeyAndOrderFront(nil)
        }
        // Suppress onFocus to prevent the same re-entrant layout loop as
        // applyFirstResponderIfNeeded (see comment there for full chain).
        let savedOnFocus = surfaceView.onFocus
        surfaceView.onFocus = nil
        defer { surfaceView.onFocus = savedOnFocus }
        _ = window.makeFirstResponder(surfaceView)

        if !isSurfaceViewFirstResponder() {
            retry()
        }
    }

    /// The portal is about to hide this view because its frame collapsed, as
    /// the inner pane of a nested split does while it slides open. Hiding
    /// takes first responder away and nothing gives it back once the frame
    /// grows, so focus resumes then, while this pane is still the focused one.
    func holdFocusAcrossCollapse() {
        guard isSurfaceViewFirstResponder(),
              let surface = surfaceView.terminalSurface else { return }
        focusAwaitingGeometry = (surface.tabId, surface.id)
    }

    /// Runs on the next main-loop turn: layout and frame changes must not move
    /// first responder from inside the pass that reported them.
    private func resumeFocusAwaitingGeometry() {
        guard focusAwaitingGeometry != nil, window != nil,
              bounds.width > 1, bounds.height > 1,
              !isHiddenOrHasHiddenAncestor else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let request = self.focusAwaitingGeometry else { return }
#if DEBUG
            dlog(
                "focus.ensure.resume surface=\(self.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
                "frame=\(String(format: "%.1fx%.1f", self.bounds.width, self.bounds.height))"
            )
#endif
            self.ensureFocus(for: request.tabId, surfaceId: request.surfaceId)
        }
    }

    /// Suppress the surface view's onFocus callback and ghostty_surface_set_focus during
    /// SwiftUI reparenting (programmatic splits). Call clearSuppressReparentFocus() after layout settles.
    func suppressReparentFocus() {
        surfaceView.suppressingReparentFocus = true
    }

    func clearSuppressReparentFocus() {
        surfaceView.suppressingReparentFocus = false
    }

    /// Returns true if the terminal's actual Ghostty surface view is (or contains) the window first responder.
    /// This is stricter than checking `hostedView` descendants, since the scroll view can sometimes become
    /// first responder transiently while focus is being applied.
    func isSurfaceViewFirstResponder() -> Bool {
        guard let window, let fr = window.firstResponder as? NSView else { return false }
        return fr === surfaceView || fr.isDescendant(of: surfaceView)
    }

    private func applyFirstResponderIfNeeded(isTransition: Bool) {
        let hasUsablePortalGeometry: Bool = {
            let size = bounds.size
            return size.width > 1 && size.height > 1
        }()
        let isHiddenForFocus = isHiddenOrHasHiddenAncestor || surfaceView.isHiddenOrHasHiddenAncestor

        guard isActive else { return }
        guard surfaceView.isVisibleInUI else { return }
        guard !isHiddenForFocus, hasUsablePortalGeometry else {
#if DEBUG
            dlog(
                "focus.apply.skip surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
                "reason=hidden_or_tiny hidden=\(isHiddenForFocus ? 1 : 0) frame=\(String(format: "%.1fx%.1f", bounds.width, bounds.height))"
            )
#endif
            return
        }
        guard surfaceView.terminalSurface?.searchState == nil else { return }
        guard imeInputBarHostingView == nil else { return }
        guard let window, window.isKeyWindow else { return }
        if let fr = window.firstResponder as? NSView,
           fr === surfaceView || fr.isDescendant(of: surfaceView) {
            return
        }
        guard Self.shouldReclaimFocus(isTransition: isTransition, firstResponder: window.firstResponder) else {
            return
        }
        // Temporarily remove the onFocus callback to prevent re-entrant layout loop:
        // makeFirstResponder → becomeFirstResponder → onFocus → focusPanel →
        // state mutation → SwiftUI re-evaluate → updateNSView → makeFirstResponder → ...
        // The workspace already knows about this focus (it set isActive/isVisibleInUI).
        // We must NOT use suppressingReparentFocus because it early-returns from
        // becomeFirstResponder before ensureSurfaceReadyForInput() runs.
        let savedOnFocus = surfaceView.onFocus
        surfaceView.onFocus = nil
        defer { surfaceView.onFocus = savedOnFocus }
        window.makeFirstResponder(surfaceView)
    }

#if DEBUG
    struct DebugRenderStats {
        let metalDrawableCount: Int
        let metalLastDrawableTime: CFTimeInterval
        let presentCount: Int
        let lastPresentTime: CFTimeInterval
        let layerClass: String
        let layerContentsKey: String
        let inWindow: Bool
        let windowIsKey: Bool
        let windowOcclusionVisible: Bool
        let appIsActive: Bool
        let isActive: Bool
        let desiredFocus: Bool
        let isFirstResponder: Bool
        let resizeLayoutCalls: UInt64
        let resizeDrawableCandidates: UInt64
        let resizeDrawableWrites: UInt64
    }

    func debugRenderStats() -> DebugRenderStats {
        let layerClass = surfaceView.layer.map { String(describing: type(of: $0)) } ?? "nil"
        let (metalCount, metalLast) = (surfaceView.layer as? GhosttyMetalLayer)?.debugStats() ?? (0, 0)
        let (presentCount, lastPresent, contentsKey): (Int, CFTimeInterval, String) = surfaceView.terminalSurface.map { terminalSurface in
            let stats = Self.updatePresentStats(surfaceId: terminalSurface.id, layer: surfaceView.layer)
            return (stats.count, stats.last, stats.key)
        } ?? (0, 0, Self.contentsKey(for: surfaceView.layer))
        let inWindow = (window != nil)
        let windowIsKey = window?.isKeyWindow ?? false
        let windowOcclusionVisible = (window?.occlusionState.contains(.visible) ?? false) || (window?.isKeyWindow ?? false)
        let appIsActive = NSApp.isActive
        let fr = window?.firstResponder as? NSView
        let isFirstResponder = fr == surfaceView || (fr?.isDescendant(of: surfaceView) ?? false)
        let resize = surfaceView.debugResizeWriteStats()
        return DebugRenderStats(
            metalDrawableCount: metalCount,
            metalLastDrawableTime: metalLast,
            presentCount: presentCount,
            lastPresentTime: lastPresent,
            layerClass: layerClass,
            layerContentsKey: contentsKey,
            inWindow: inWindow,
            windowIsKey: windowIsKey,
            windowOcclusionVisible: windowOcclusionVisible,
            appIsActive: appIsActive,
            isActive: isActive,
            desiredFocus: surfaceView.desiredFocus,
            isFirstResponder: isFirstResponder,
            resizeLayoutCalls: resize.layoutCalls,
            resizeDrawableCandidates: resize.drawableCandidates,
            resizeDrawableWrites: resize.drawableWrites
        )
    }
#endif

#if DEBUG
    struct DebugFrameSample {
        let sampleCount: Int
        let uniqueQuantized: Int
        let lumaStdDev: Double
        let modeFraction: Double
        let fingerprint: UInt64
        let iosurfaceWidthPx: Int
        let iosurfaceHeightPx: Int
        let expectedWidthPx: Int
        let expectedHeightPx: Int
        let layerClass: String
        let layerContentsGravity: String
        let layerContentsKey: String

        var isProbablyBlank: Bool {
            (lumaStdDev < 3.5 && modeFraction > 0.985) ||
            (uniqueQuantized <= 6 && modeFraction > 0.95)
        }
    }

    /// Create a CGImage from the terminal's IOSurface-backed layer contents.
    ///
    /// This avoids Screen Recording permissions (unlike CGWindowListCreateImage) and is therefore
    /// suitable for debug socket tests running in headless/VM contexts.
    func debugCopyIOSurfaceCGImage() -> CGImage? {
        guard let modelLayer = surfaceView.layer else { return nil }
        let layer = modelLayer.presentation() ?? modelLayer
        guard let contents = layer.contents else { return nil }

        let cf = contents as CFTypeRef
        guard CFGetTypeID(cf) == IOSurfaceGetTypeID() else { return nil }
        let surfaceRef = (contents as! IOSurfaceRef)

        let width = Int(IOSurfaceGetWidth(surfaceRef))
        let height = Int(IOSurfaceGetHeight(surfaceRef))
        let bytesPerRow = Int(IOSurfaceGetBytesPerRow(surfaceRef))
        guard width > 0, height > 0, bytesPerRow > 0 else { return nil }

        IOSurfaceLock(surfaceRef, [], nil)
        defer { IOSurfaceUnlock(surfaceRef, [], nil) }

        let base = IOSurfaceGetBaseAddress(surfaceRef)
        let size = bytesPerRow * height
        let data = Data(bytes: base, count: size)

        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
        )

        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    /// Sample the IOSurface backing the terminal layer (if any) to detect a transient blank frame
    /// without using screenshots/screen recording permissions.
    func debugSampleIOSurface(normalizedCrop: CGRect) -> DebugFrameSample? {
        guard let modelLayer = surfaceView.layer else { return nil }
        // Prefer the presentation layer to better match what the user sees on screen.
        let layer = modelLayer.presentation() ?? modelLayer
        let layerClass = String(describing: type(of: layer))
        let layerContentsGravity = layer.contentsGravity.rawValue
        let contentsKey = Self.contentsKey(for: layer)
        let presentationScale = max(1.0, layer.contentsScale)
        let expectedWidthPx = Int((layer.bounds.width * presentationScale).rounded(.toNearestOrAwayFromZero))
        let expectedHeightPx = Int((layer.bounds.height * presentationScale).rounded(.toNearestOrAwayFromZero))

        // Ghostty uses a CoreAnimation layer whose `contents` is an IOSurface-backed object.
        // The concrete layer class is often `IOSurfaceLayer` (private), so avoid referencing it directly.
        guard let anySurface = layer.contents else {
            // Treat "no contents" as a blank frame: this is the visual regression we're guarding.
            return DebugFrameSample(
                sampleCount: 0,
                uniqueQuantized: 0,
                lumaStdDev: 0,
                modeFraction: 1,
                fingerprint: 0,
                iosurfaceWidthPx: 0,
                iosurfaceHeightPx: 0,
                expectedWidthPx: expectedWidthPx,
                expectedHeightPx: expectedHeightPx,
                layerClass: layerClass,
                layerContentsGravity: layerContentsGravity,
                layerContentsKey: contentsKey
            )
        }

        // IOSurfaceLayer.contents is usually an IOSurface, but during mitigation we may
        // temporarily replace contents with a CGImage snapshot to avoid blank flashes.
        // Treat non-IOSurface contents as "non-blank" and avoid unsafe casts.
        let cf = anySurface as CFTypeRef
        guard CFGetTypeID(cf) == IOSurfaceGetTypeID() else {
            var fnv: UInt64 = 1469598103934665603
            for b in contentsKey.utf8 {
                fnv ^= UInt64(b)
                fnv &*= 1099511628211
            }
            return DebugFrameSample(
                sampleCount: 1,
                uniqueQuantized: 1,
                lumaStdDev: 999,
                modeFraction: 0,
                fingerprint: fnv,
                iosurfaceWidthPx: 0,
                iosurfaceHeightPx: 0,
                expectedWidthPx: expectedWidthPx,
                expectedHeightPx: expectedHeightPx,
                layerClass: layerClass,
                layerContentsGravity: layerContentsGravity,
                layerContentsKey: contentsKey
            )
        }

        let surfaceRef = (anySurface as! IOSurfaceRef)

        let width = Int(IOSurfaceGetWidth(surfaceRef))
        let height = Int(IOSurfaceGetHeight(surfaceRef))
        if width <= 0 || height <= 0 { return nil }

        let cropPx = CGRect(
            x: max(0, min(CGFloat(width - 1), normalizedCrop.origin.x * CGFloat(width))),
            y: max(0, min(CGFloat(height - 1), normalizedCrop.origin.y * CGFloat(height))),
            width: max(1, min(CGFloat(width), normalizedCrop.width * CGFloat(width))),
            height: max(1, min(CGFloat(height), normalizedCrop.height * CGFloat(height)))
        ).integral

        let x0 = Int(cropPx.minX)
        let y0 = Int(cropPx.minY)
        let x1 = Int(min(CGFloat(width), cropPx.maxX))
        let y1 = Int(min(CGFloat(height), cropPx.maxY))
        if x1 <= x0 || y1 <= y0 { return nil }

        IOSurfaceLock(surfaceRef, [], nil)
        defer { IOSurfaceUnlock(surfaceRef, [], nil) }

        let base = IOSurfaceGetBaseAddress(surfaceRef)
        let bytesPerRow = IOSurfaceGetBytesPerRow(surfaceRef)
        if bytesPerRow <= 0 { return nil }

        // Assume 4 bytes/pixel BGRA (common for IOSurfaceLayer contents).
        let bytesPerPixel = 4
        let step = 6

        var hist = [UInt16: Int]()
        hist.reserveCapacity(256)

        var lumas = [Double]()
        lumas.reserveCapacity(((x1 - x0) / step) * ((y1 - y0) / step))

        var count = 0
        var fnv: UInt64 = 1469598103934665603

        for y in stride(from: y0, to: y1, by: step) {
            let row = base.advanced(by: y * bytesPerRow)
            for x in stride(from: x0, to: x1, by: step) {
                let p = row.advanced(by: x * bytesPerPixel)
                let b = Double(p.load(fromByteOffset: 0, as: UInt8.self))
                let g = Double(p.load(fromByteOffset: 1, as: UInt8.self))
                let r = Double(p.load(fromByteOffset: 2, as: UInt8.self))
                let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                lumas.append(luma)

                let rq = UInt16(UInt8(r) >> 4)
                let gq = UInt16(UInt8(g) >> 4)
                let bq = UInt16(UInt8(b) >> 4)
                let key = (rq << 8) | (gq << 4) | bq
                hist[key, default: 0] += 1
                count += 1

                let lq = UInt8(max(0, min(63, Int(luma / 4.0))))
                fnv ^= UInt64(lq)
                fnv &*= 1099511628211
            }
        }

        guard count > 0 else { return nil }
        let mean = lumas.reduce(0.0, +) / Double(lumas.count)
        let variance = lumas.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(lumas.count)
        let stddev = sqrt(variance)

        let modeCount = hist.values.max() ?? 0
        let modeFrac = Double(modeCount) / Double(count)

        return DebugFrameSample(
            sampleCount: count,
            uniqueQuantized: hist.count,
            lumaStdDev: stddev,
            modeFraction: modeFrac,
            fingerprint: fnv,
            iosurfaceWidthPx: width,
            iosurfaceHeightPx: height,
            expectedWidthPx: expectedWidthPx,
            expectedHeightPx: expectedHeightPx,
            layerClass: layerClass,
            layerContentsGravity: layerContentsGravity,
            layerContentsKey: contentsKey
        )
    }
#endif

    func cancelFocusRequest() {
        // Intentionally no-op (no retry loops).
    }

    private func synchronizeSurfaceView() {
        let visibleRect = scrollView.contentView.documentVisibleRect
        surfaceView.frame.origin = visibleRect.origin
    }

    /// Match upstream Ghostty behavior: use content area width (excluding non-content
    /// regions such as scrollbar space) when telling libghostty the terminal size.
    private func synchronizeCoreSurface() {
        let scrollerWidth = max(0, scrollView.bounds.width - scrollView.contentSize.width)
        let width = transitionHeldTerminalSize.map { $0.width - scrollerWidth } ?? scrollView.contentSize.width
        let height = surfaceView.frame.height
        guard width > 0, height > 0 else { return }
        surfaceView.pushTargetSurfaceSize(CGSize(width: width, height: height))
    }

    private func updatePeerRingPath() {
        updateOverlayRingPath(
            layer: peerRingLayer,
            bounds: peerRingOverlayView.bounds,
            inset: PeerRingStyle.inset,
            radius: 5
        )
    }

    private func updateFlashPath() {
        updateOverlayRingPath(
            layer: flashLayer,
            bounds: flashOverlayView.bounds,
            inset: CGFloat(FocusFlashPattern.ringInset),
            radius: CGFloat(FocusFlashPattern.ringCornerRadius)
        )
    }

    private func updateOverlayRingPath(
        layer: CAShapeLayer,
        bounds: CGRect,
        inset: CGFloat,
        radius: CGFloat
    ) {
        layer.frame = bounds
        guard bounds.width > inset * 2, bounds.height > inset * 2 else {
            layer.path = nil
            return
        }
        let rect = bounds.insetBy(dx: inset, dy: inset)
        layer.path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    /// `onlyIfChanged` is for the scrollbar path, which runs once per line of
    /// output: setting the document height or the clip origin to the value it
    /// already has still makes AppKit recompute every tracking area in the
    /// window on the next display cycle.
    private func synchronizeScrollView(onlyIfChanged: Bool = false) {
        var changed = false
        let height = documentHeight()
        if !onlyIfChanged || documentView.frame.size.height != height {
            documentView.frame.size.height = height
            changed = true
        }

        if !isLiveScrolling {
            let cellHeight = surfaceView.cellSize.height
            if cellHeight > 0, let scrollbar = surfaceView.scrollbar {
                let offsetY =
                    CGFloat(scrollbar.total - scrollbar.offset - scrollbar.len) * cellHeight
                let target = CGPoint(x: 0, y: offsetY)
                if !onlyIfChanged || scrollView.contentView.bounds.origin != target {
                    scrollView.contentView.scroll(to: target)
                    changed = true
                }
                lastSentRow = Int(scrollbar.offset)
            }
        }

        if changed {
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    /// The fewest seconds between two scrollbar-driven geometry updates.
    ///
    /// The scroll view only draws the scroller: ghostty renders the viewport
    /// itself, so a scroll view that trails the scrollbar by a frame or two
    /// shows the same terminal. Each update costs a window-wide tracking-area
    /// pass, and streaming output sends one per line.
    static let scrollbarSyncInterval: CFTimeInterval = 1.0 / 30.0

    /// Seconds to wait before applying a scrollbar update that arrives at
    /// `now`: 0 when the last update is at least `interval` old, so an
    /// isolated update (a keystroke's echo, a single scroll) is not delayed.
    static func scrollbarSyncDelay(
        now: CFTimeInterval, lastSync: CFTimeInterval, interval: CFTimeInterval = scrollbarSyncInterval
    ) -> CFTimeInterval {
        max(0, lastSync + interval - now)
    }

    /// Apply the latest scrollbar at most once per `scrollbarSyncInterval`.
    /// A burst ends with a trailing update, so the final state always lands.
    private func scheduleScrollbarSync() {
        guard !scrollbarSyncPending else { return }
        let delay = Self.scrollbarSyncDelay(now: CACurrentMediaTime(), lastSync: lastScrollbarSyncTime)
        guard delay > 0 else {
            applyScrollbarSync()
            return
        }
        scrollbarSyncPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.scrollbarSyncPending = false
            self.applyScrollbarSync()
        }
    }

    private func applyScrollbarSync() {
        lastScrollbarSyncTime = CACurrentMediaTime()
        synchronizeScrollView(onlyIfChanged: true)
    }

    private func handleScrollChange() {
        synchronizeSurfaceView()
    }

    private func handleLiveScroll() {
        let cellHeight = surfaceView.cellSize.height
        guard cellHeight > 0 else { return }

        let visibleRect = scrollView.contentView.documentVisibleRect
        let documentHeight = documentView.frame.height
        let scrollOffset = documentHeight - visibleRect.origin.y - visibleRect.height
        let row = Int(scrollOffset / cellHeight)

        guard row != lastSentRow else { return }
        lastSentRow = row
        _ = surfaceView.performBindingAction("scroll_to_row:\(row)")
    }

    private func handleScrollbarUpdate(_ notification: Notification) {
        guard let scrollbar = notification.userInfo?[GhosttyNotificationKey.scrollbar] as? GhosttyScrollbar else {
            return
        }
        surfaceView.scrollbar = scrollbar
        publishScrollToBottomVisibility(for: scrollbar)
        scheduleScrollbarSync()
    }

    /// Rows still below the viewport before a scroll-to-bottom button appears.
    static let scrollToBottomRowThreshold = 4

    /// Collapse the scrollbar reading to the single Bool the overlay needs.
    ///
    /// This runs on every scrollbar action — `handleScrollbarUpdate` is not
    /// throttled — so the assignment is guarded: re-publishing an unchanged
    /// value would drive a SwiftUI re-render per scroll tick.
    private func publishScrollToBottomVisibility(for scrollbar: GhosttyScrollbar) {
        guard let terminalSurface = surfaceView.terminalSurface else { return }
        // Stay in UInt64 for the whole comparison. These fields cross the
        // libghostty ABI as u64, so converting to Int would trap on any value
        // above Int.max — including a sentinel like UInt64.max from an
        // uninitialized or error reading, which no scrollback size argument
        // rules out. The guard also covers the unsigned underflow that
        // `total - offset - len` would hit when the viewport is taller than
        // the scrollback.
        let consumed = scrollbar.offset.addingReportingOverflow(scrollbar.len)
        let remainingRows: UInt64 =
            (consumed.overflow || scrollbar.total < consumed.partialValue)
            ? 0
            : scrollbar.total - consumed.partialValue
        let shouldShow = remainingRows >= UInt64(Self.scrollToBottomRowThreshold)
        if terminalSurface.shouldShowScrollToBottom != shouldShow {
            terminalSurface.shouldShowScrollToBottom = shouldShow
        }
    }

    private func documentHeight() -> CGFloat {
        let contentHeight = scrollView.contentSize.height
        let cellHeight = surfaceView.cellSize.height
        if cellHeight > 0, let scrollbar = surfaceView.scrollbar {
            let documentGridHeight = CGFloat(scrollbar.total) * cellHeight
            let padding = contentHeight - (CGFloat(scrollbar.len) * cellHeight)
            return documentGridHeight + padding
        }
        return contentHeight
    }
}

/// The label over a pane that a remote viewer's size has shrunk. Clicking it
/// does what clicking the pane does: this window takes the grid back, unless
/// the smallest-viewer rule holds the size.
struct RemoteSizeIndicatorPill: View {
    static let margin: CGFloat = 8

    let indicator: RemoteSizeIndicator
    let onTap: () -> Void

    static func label(for indicator: RemoteSizeIndicator) -> String {
        switch indicator.reason {
        case .viewerUsedLast:
            "Sized for \(indicator.viewerName) · Click to use this window"
        case .unused:
            "Sized to fit \(indicator.viewerName) · Click to use this window"
        case .smallestRule:
            "Sized to fit \(indicator.viewerName) · Smallest viewer rule"
        }
    }

    static func help(for indicator: RemoteSizeIndicator) -> String {
        switch indicator.reason {
        case .viewerUsedLast:
            "This pane is drawn at \(indicator.viewerName)'s size because that viewer was used last. Click to size it for this window."
        case .unused:
            "This pane is drawn small enough for \(indicator.viewerName) because neither window has been used yet. Click to size it for this window."
        case .smallestRule:
            "Shared terminal size is set to Smallest viewer on this Mac or on \(indicator.viewerName), so this pane stays small enough for every window that shows it. Change it in Settings › Peer Federation."
        }
    }

    @State private var isHovering = false

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 5) {
                Image(systemName: "rectangle.compress.vertical")
                    .font(.system(size: 10, weight: .semibold))
                Text(Self.label(for: indicator))
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(.primary.opacity(isHovering ? 0.95 : 0.75))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(.regularMaterial)
                    .overlay(Capsule().strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .disabled(indicator.reason == .smallestRule)
        .help(Self.help(for: indicator))
        .accessibilityLabel(Self.label(for: indicator))
    }
}
