import SwiftUI
import UniformTypeIdentifiers
import AppKit
import Bonsplit

enum SidebarCommandHintPolicy {
    static let intentionalHoldDelay: TimeInterval = 0.30

    static func shouldShowHints(for modifierFlags: NSEvent.ModifierFlags) -> Bool {
        modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command]
    }

    static func isCurrentWindow(
        hostWindowNumber: Int?,
        hostWindowIsKey: Bool,
        eventWindowNumber: Int?,
        keyWindowNumber: Int?
    ) -> Bool {
        guard let hostWindowNumber, hostWindowIsKey else { return false }
        if let eventWindowNumber {
            return eventWindowNumber == hostWindowNumber
        }
        return keyWindowNumber == hostWindowNumber
    }

    static func shouldShowHints(
        for modifierFlags: NSEvent.ModifierFlags,
        hostWindowNumber: Int?,
        hostWindowIsKey: Bool,
        eventWindowNumber: Int?,
        keyWindowNumber: Int?
    ) -> Bool {
        shouldShowHints(for: modifierFlags) &&
            isCurrentWindow(
                hostWindowNumber: hostWindowNumber,
                hostWindowIsKey: hostWindowIsKey,
                eventWindowNumber: eventWindowNumber,
                keyWindowNumber: keyWindowNumber
            )
    }
}

enum ShortcutHintDebugSettings {
    static let sidebarHintXKey = "shortcutHintSidebarXOffset"
    static let sidebarHintYKey = "shortcutHintSidebarYOffset"
    static let titlebarHintXKey = "shortcutHintTitlebarXOffset"
    static let titlebarHintYKey = "shortcutHintTitlebarYOffset"
    static let paneHintXKey = "shortcutHintPaneTabXOffset"
    static let paneHintYKey = "shortcutHintPaneTabYOffset"
    static let alwaysShowHintsKey = "shortcutHintAlwaysShow"

    static let defaultSidebarHintX = 0.0
    static let defaultSidebarHintY = 0.0
    static let defaultTitlebarHintX = 4.0
    static let defaultTitlebarHintY = 0.0
    static let defaultPaneHintX = 0.0
    static let defaultPaneHintY = 0.0
    static let defaultAlwaysShowHints = false

    static let offsetRange: ClosedRange<Double> = -20...20

    static func clamped(_ value: Double) -> Double {
        min(max(value, offsetRange.lowerBound), offsetRange.upperBound)
    }
}

enum SidebarDragLifecycleNotification {
    static let stateDidChange = Notification.Name("term-mesh.sidebarDragStateDidChange")
    static let requestClear = Notification.Name("term-mesh.sidebarDragRequestClear")
    static let tabIdKey = "tabId"
    static let reasonKey = "reason"

    static func postStateDidChange(tabId: UUID?, reason: String) {
        var userInfo: [AnyHashable: Any] = [reasonKey: reason]
        if let tabId {
            userInfo[tabIdKey] = tabId
        }
        NotificationCenter.default.post(
            name: stateDidChange,
            object: nil,
            userInfo: userInfo
        )
    }

    static func postClearRequest(reason: String) {
        NotificationCenter.default.post(
            name: requestClear,
            object: nil,
            userInfo: [reasonKey: reason]
        )
    }

    static func tabId(from notification: Notification) -> UUID? {
        notification.userInfo?[tabIdKey] as? UUID
    }

    static func reason(from notification: Notification) -> String {
        notification.userInfo?[reasonKey] as? String ?? "unknown"
    }
}

enum SidebarOutsideDropResetPolicy {
    static func shouldResetDrag(draggedTabId: UUID?, hasSidebarDragPayload: Bool) -> Bool {
        draggedTabId != nil && hasSidebarDragPayload
    }
}

enum SidebarDragFailsafePolicy {
    static let pollInterval: TimeInterval = 0.05
    static let clearDelay: TimeInterval = 0.15

    static func shouldRequestClear(isDragActive: Bool, isLeftMouseButtonDown: Bool) -> Bool {
        isDragActive && !isLeftMouseButtonDown
    }
}

@MainActor
final class SidebarDragFailsafeMonitor: ObservableObject {
    private static let escapeKeyCode: UInt16 = 53
    private var timer: Timer?
    private var pendingClearWorkItem: DispatchWorkItem?
    private var appResignObserver: NSObjectProtocol?
    private var keyDownMonitor: Any?
    private var onRequestClear: ((String) -> Void)?

    deinit {
        MainActor.assumeIsolated { stop() }
    }

    func start(onRequestClear: @escaping (String) -> Void) {
        self.onRequestClear = onRequestClear
        if timer == nil {
            let timer = Timer(timeInterval: SidebarDragFailsafePolicy.pollInterval, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tick()
                }
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        if appResignObserver == nil {
            appResignObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.requestClearSoon(reason: "app_resign_active")
                }
            }
        }
        if keyDownMonitor == nil {
            keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                if event.keyCode == Self.escapeKeyCode {
                    self?.requestClearSoon(reason: "escape_cancel")
                }
                return event
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        pendingClearWorkItem?.cancel()
        pendingClearWorkItem = nil
        if let appResignObserver {
            NotificationCenter.default.removeObserver(appResignObserver)
            self.appResignObserver = nil
        }
        if let keyDownMonitor {
            NSEvent.removeMonitor(keyDownMonitor)
            self.keyDownMonitor = nil
        }
        onRequestClear = nil
    }

    private func tick() {
        let isLeftMouseButtonDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
        guard SidebarDragFailsafePolicy.shouldRequestClear(
            isDragActive: true, // Monitor only runs while drag is active.
            isLeftMouseButtonDown: isLeftMouseButtonDown
        ) else { return }
        requestClearSoon(reason: "mouse_up_failsafe")
    }

    private func requestClearSoon(reason: String) {
        guard pendingClearWorkItem == nil else { return }
#if DEBUG
        dlog("sidebar.dragFailsafe.schedule reason=\(reason)")
#endif
        let workItem = DispatchWorkItem { [weak self] in
#if DEBUG
            dlog("sidebar.dragFailsafe.fire reason=\(reason)")
#endif
            self?.pendingClearWorkItem = nil
            self?.onRequestClear?(reason)
        }
        pendingClearWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + SidebarDragFailsafePolicy.clearDelay, execute: workItem)
    }
}

struct SidebarExternalDropOverlay: View {
    let draggedTabId: UUID?

    var body: some View {
        let dragPasteboardTypes = NSPasteboard(name: .drag).types
        let shouldCapture = DragOverlayRoutingPolicy.shouldCaptureSidebarExternalOverlay(
            draggedTabId: draggedTabId,
            pasteboardTypes: dragPasteboardTypes
        )
        Group {
            if shouldCapture {
                Color.clear
                    .contentShape(Rectangle())
                    .allowsHitTesting(true)
                    .onDrop(
                        of: [SidebarTabDragPayload.typeIdentifier],
                        delegate: SidebarExternalDropDelegate(draggedTabId: draggedTabId)
                    )
            } else {
                Color.clear
                    .contentShape(Rectangle())
                    .allowsHitTesting(false)
            }
        }
    }
}

struct SidebarExternalDropDelegate: DropDelegate {
    let draggedTabId: UUID?

    func validateDrop(info: DropInfo) -> Bool {
        let hasSidebarPayload = info.hasItemsConforming(to: [SidebarTabDragPayload.typeIdentifier])
        let shouldReset = SidebarOutsideDropResetPolicy.shouldResetDrag(
            draggedTabId: draggedTabId,
            hasSidebarDragPayload: hasSidebarPayload
        )
#if DEBUG
        dlog(
            "sidebar.dropOutside.validate tab=\(debugShortSidebarTabId(draggedTabId)) " +
            "hasType=\(hasSidebarPayload) allowed=\(shouldReset)"
        )
#endif
        return shouldReset
    }

    func dropEntered(info: DropInfo) {
#if DEBUG
        dlog("sidebar.dropOutside.entered tab=\(debugShortSidebarTabId(draggedTabId))")
#endif
    }

    func dropExited(info: DropInfo) {
#if DEBUG
        dlog("sidebar.dropOutside.exited tab=\(debugShortSidebarTabId(draggedTabId))")
#endif
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info) else { return nil }
#if DEBUG
        dlog("sidebar.dropOutside.updated tab=\(debugShortSidebarTabId(draggedTabId)) op=move")
#endif
        // Explicit move proposal avoids AppKit showing a copy (+) cursor.
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard validateDrop(info: info) else { return false }
#if DEBUG
        dlog("sidebar.dropOutside.perform tab=\(debugShortSidebarTabId(draggedTabId))")
#endif
        SidebarDragLifecycleNotification.postClearRequest(reason: "outside_sidebar_drop")
        return true
    }

    private func debugShortSidebarTabId(_ id: UUID?) -> String {
        guard let id else { return "nil" }
        return String(id.uuidString.prefix(5))
    }
}

@MainActor
final class SidebarCommandKeyMonitor: ObservableObject {
    @Published private(set) var isCommandPressed = false

    private weak var hostWindow: NSWindow?
    private var hostWindowDidBecomeKeyObserver: NSObjectProtocol?
    private var hostWindowDidResignKeyObserver: NSObjectProtocol?
    private var flagsMonitor: Any?
    private var keyDownMonitor: Any?
    private var appResignObserver: NSObjectProtocol?
    private var pendingShowWorkItem: DispatchWorkItem?

    deinit {
        MainActor.assumeIsolated { stop() }
    }

    func setHostWindow(_ window: NSWindow?) {
        guard hostWindow !== window else { return }
        removeHostWindowObservers()
        hostWindow = window
        guard let window else {
            cancelPendingHintShow(resetVisible: true)
            return
        }

        hostWindowDidBecomeKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.update(from: NSEvent.modifierFlags, eventWindow: nil)
            }
        }

        hostWindowDidResignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cancelPendingHintShow(resetVisible: true)
            }
        }

        update(from: NSEvent.modifierFlags, eventWindow: nil)
    }

    func start() {
        guard flagsMonitor == nil else {
            update(from: NSEvent.modifierFlags, eventWindow: nil)
            return
        }

        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.update(from: event.modifierFlags, eventWindow: event.window)
            return event
        }

        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKeyDown(event)
            return event
        }

        appResignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cancelPendingHintShow(resetVisible: true)
            }
        }

        update(from: NSEvent.modifierFlags, eventWindow: nil)
    }

    func stop() {
        if let flagsMonitor {
            NSEvent.removeMonitor(flagsMonitor)
            self.flagsMonitor = nil
        }
        if let keyDownMonitor {
            NSEvent.removeMonitor(keyDownMonitor)
            self.keyDownMonitor = nil
        }
        if let appResignObserver {
            NotificationCenter.default.removeObserver(appResignObserver)
            self.appResignObserver = nil
        }
        removeHostWindowObservers()
        cancelPendingHintShow(resetVisible: true)
    }

    private func handleKeyDown(_ event: NSEvent) {
        guard isCurrentWindow(eventWindow: event.window) else { return }
        cancelPendingHintShow(resetVisible: true)
    }

    private func isCurrentWindow(eventWindow: NSWindow?) -> Bool {
        SidebarCommandHintPolicy.isCurrentWindow(
            hostWindowNumber: hostWindow?.windowNumber,
            hostWindowIsKey: hostWindow?.isKeyWindow ?? false,
            eventWindowNumber: eventWindow?.windowNumber,
            keyWindowNumber: NSApp.keyWindow?.windowNumber
        )
    }

    private func update(from modifierFlags: NSEvent.ModifierFlags, eventWindow: NSWindow?) {
        guard SidebarCommandHintPolicy.shouldShowHints(
            for: modifierFlags,
            hostWindowNumber: hostWindow?.windowNumber,
            hostWindowIsKey: hostWindow?.isKeyWindow ?? false,
            eventWindowNumber: eventWindow?.windowNumber,
            keyWindowNumber: NSApp.keyWindow?.windowNumber
        ) else {
            cancelPendingHintShow(resetVisible: true)
            return
        }

        queueHintShow()
    }

    private func queueHintShow() {
        guard !isCommandPressed else { return }
        guard pendingShowWorkItem == nil else { return }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingShowWorkItem = nil
            guard SidebarCommandHintPolicy.shouldShowHints(
                for: NSEvent.modifierFlags,
                hostWindowNumber: self.hostWindow?.windowNumber,
                hostWindowIsKey: self.hostWindow?.isKeyWindow ?? false,
                eventWindowNumber: nil,
                keyWindowNumber: NSApp.keyWindow?.windowNumber
            ) else { return }
            self.isCommandPressed = true
        }

        pendingShowWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + SidebarCommandHintPolicy.intentionalHoldDelay, execute: workItem)
    }

    private func cancelPendingHintShow(resetVisible: Bool) {
        pendingShowWorkItem?.cancel()
        pendingShowWorkItem = nil
        if resetVisible {
            isCommandPressed = false
        }
    }

    private func removeHostWindowObservers() {
        if let hostWindowDidBecomeKeyObserver {
            NotificationCenter.default.removeObserver(hostWindowDidBecomeKeyObserver)
            self.hostWindowDidBecomeKeyObserver = nil
        }
        if let hostWindowDidResignKeyObserver {
            NotificationCenter.default.removeObserver(hostWindowDidResignKeyObserver)
            self.hostWindowDidResignKeyObserver = nil
        }
    }
}

#if DEBUG
struct SidebarDevFooter: View {
    @ObservedObject var updateViewModel: UpdateViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            UpdatePill(model: updateViewModel)
            Text("THIS IS A DEV BUILD")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.red)
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }
}
#endif

struct SidebarScrollViewResolver: NSViewRepresentable {
    let onResolve: (NSScrollView?) -> Void

    func makeNSView(context: Context) -> SidebarScrollViewResolverView {
        let view = SidebarScrollViewResolverView()
        view.onResolve = onResolve
        return view
    }

    func updateNSView(_ nsView: SidebarScrollViewResolverView, context: Context) {
        nsView.onResolve = onResolve
        nsView.resolveScrollView()
    }
}

final class SidebarScrollViewResolverView: NSView {
    var onResolve: ((NSScrollView?) -> Void)?

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        resolveScrollView()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        resolveScrollView()
    }

    func resolveScrollView() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            onResolve?(self.enclosingScrollView)
        }
    }
}

enum SidebarAutoScrollDirection: Equatable {
    case up
    case down
}

struct SidebarAutoScrollPlan: Equatable {
    let direction: SidebarAutoScrollDirection
    let pointsPerTick: CGFloat
}

enum SidebarDragAutoScrollPlanner {
    static let edgeInset: CGFloat = 44
    static let minStep: CGFloat = 2
    static let maxStep: CGFloat = 12

    static func plan(
        distanceToTop: CGFloat,
        distanceToBottom: CGFloat,
        edgeInset: CGFloat = SidebarDragAutoScrollPlanner.edgeInset,
        minStep: CGFloat = SidebarDragAutoScrollPlanner.minStep,
        maxStep: CGFloat = SidebarDragAutoScrollPlanner.maxStep
    ) -> SidebarAutoScrollPlan? {
        guard edgeInset > 0, maxStep >= minStep else { return nil }
        if distanceToTop <= edgeInset {
            let normalized = max(0, min(1, (edgeInset - distanceToTop) / edgeInset))
            let step = minStep + ((maxStep - minStep) * normalized)
            return SidebarAutoScrollPlan(direction: .up, pointsPerTick: step)
        }
        if distanceToBottom <= edgeInset {
            let normalized = max(0, min(1, (edgeInset - distanceToBottom) / edgeInset))
            let step = minStep + ((maxStep - minStep) * normalized)
            return SidebarAutoScrollPlan(direction: .down, pointsPerTick: step)
        }
        return nil
    }
}

@MainActor
final class SidebarDragAutoScrollController: ObservableObject {
    private weak var scrollView: NSScrollView?
    private var timer: Timer?
    private var activePlan: SidebarAutoScrollPlan?

    func attach(scrollView: NSScrollView?) {
        self.scrollView = scrollView
    }

    func updateFromDragLocation() {
        guard let scrollView else {
            stop()
            return
        }
        guard let plan = plan(for: scrollView) else {
            stop()
            return
        }
        activePlan = plan
        startTimerIfNeeded()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        activePlan = nil
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .eventTracking)
    }

    private func tick() {
        guard NSEvent.pressedMouseButtons != 0 else {
            stop()
            return
        }
        guard let scrollView else {
            stop()
            return
        }

        // AppKit drag/drop autoscroll guidance recommends autoscroll(with:)
        // when periodic drag updates are available; use it first.
        if applyNativeAutoscroll(to: scrollView) {
            activePlan = plan(for: scrollView)
            if activePlan == nil {
                stop()
            }
            return
        }

        activePlan = self.plan(for: scrollView)
        guard let plan = activePlan else {
            stop()
            return
        }
        _ = apply(plan: plan, to: scrollView)
    }

    private func applyNativeAutoscroll(to scrollView: NSScrollView) -> Bool {
        guard let event = NSApp.currentEvent else { return false }
        switch event.type {
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            break
        default:
            return false
        }

        let clipView = scrollView.contentView
        let didScroll = clipView.autoscroll(with: event)
        if didScroll {
            scrollView.reflectScrolledClipView(clipView)
        }
        return didScroll
    }

    private func distancesToEdges(mousePoint: CGPoint, viewportHeight: CGFloat, isFlipped: Bool) -> (top: CGFloat, bottom: CGFloat) {
        if isFlipped {
            return (top: mousePoint.y, bottom: viewportHeight - mousePoint.y)
        }
        return (top: viewportHeight - mousePoint.y, bottom: mousePoint.y)
    }

    private func planForMousePoint(_ mousePoint: CGPoint, in clipView: NSClipView) -> SidebarAutoScrollPlan? {
        let viewportHeight = clipView.bounds.height
        guard viewportHeight > 0 else { return nil }

        let distances = distancesToEdges(mousePoint: mousePoint, viewportHeight: viewportHeight, isFlipped: clipView.isFlipped)
        return SidebarDragAutoScrollPlanner.plan(distanceToTop: distances.top, distanceToBottom: distances.bottom)
    }

    private func mousePoint(in clipView: NSClipView) -> CGPoint {
        let mouseInWindow = clipView.window?.convertPoint(fromScreen: NSEvent.mouseLocation) ?? .zero
        return clipView.convert(mouseInWindow, from: nil)
    }

    private func currentPlan(for scrollView: NSScrollView) -> SidebarAutoScrollPlan? {
        let clipView = scrollView.contentView
        let mouse = mousePoint(in: clipView)
        return planForMousePoint(mouse, in: clipView)
    }

    private func plan(for scrollView: NSScrollView) -> SidebarAutoScrollPlan? {
        currentPlan(for: scrollView)
    }

    private func apply(plan: SidebarAutoScrollPlan, to scrollView: NSScrollView) -> Bool {
        guard let documentView = scrollView.documentView else { return false }
        let clipView = scrollView.contentView
        let maxOriginY = max(0, documentView.bounds.height - clipView.bounds.height)
        guard maxOriginY > 0 else { return false }

        let directionMultiplier: CGFloat = (plan.direction == .down) ? 1 : -1
        let flippedMultiplier: CGFloat = documentView.isFlipped ? 1 : -1
        let delta = directionMultiplier * flippedMultiplier * plan.pointsPerTick
        let currentY = clipView.bounds.origin.y
        let targetY = min(max(currentY + delta, 0), maxOriginY)
        guard abs(targetY - currentY) > 0.01 else { return false }

        clipView.scroll(to: CGPoint(x: clipView.bounds.origin.x, y: targetY))
        scrollView.reflectScrolledClipView(clipView)
        return true
    }
}

/// The workspace being dragged, app-wide, and the end of that drag.
///
/// Each window owns its own `draggedTabId` @State, so a drop delegate in
/// another window sees nil and rejects the drop — which is why a sidebar row
/// could only ever be reordered within its own window. The payload already
/// carries the workspace id, but `performDrop` must answer synchronously and
/// `loadDataRepresentation` is async, so the source is recorded here at drag
/// start instead. Same process, so this is simply the fact both windows need.
///
/// It owns the failsafe rather than leaving that to a window, because a drag
/// can end without any drop — escape, app deactivation, mouse-up over
/// something that takes no drop. The window that started it clears its own
/// @State on those, but nothing was clearing this; the next drop in any window
/// would then read a stale id here and move whatever had been dragged last.
/// A window's `draggedTabId` also cannot gate the watch: rows outside the
/// Local Workspaces list (peer mirrors) never set it.
@MainActor
final class SidebarActiveDrag: ObservableObject {
    struct PeerWorkspaceDrag: Equatable {
        let hostID: String
        let workspaceID: Data
        /// The `TabManager` of the window whose sidebar the drag began in.
        let sourceWindow: ObjectIdentifier
    }

    static let shared = SidebarActiveDrag()

    /// Published so a row can dim itself while it is the one in flight. Rows
    /// outside this window observe it too, which is the point: the row and the
    /// drag no longer have to live in the same window.
    @Published private(set) var tabId: UUID?
    /// Set while a row under Peer Hosts is dragged. Its `tabId` is nil when the
    /// workspace has no open mirror: that row can only change its place.
    @Published private(set) var peerWorkspace: PeerWorkspaceDrag?
    private let failsafe = SidebarDragFailsafeMonitor()

    func begin(tabId: UUID?, peerWorkspace: PeerWorkspaceDrag? = nil) {
        self.tabId = tabId
        self.peerWorkspace = peerWorkspace
        failsafe.start { [weak self] reason in
            self?.end(reason: reason)
        }
    }

    func end(reason: String) {
        guard tabId != nil || peerWorkspace != nil else { return }
#if DEBUG
        dlog("sidebar.activeDrag.end tab=\(tabId.map { String($0.uuidString.prefix(5)) } ?? "nil") reason=\(reason)")
#endif
        tabId = nil
        peerWorkspace = nil
        failsafe.stop()
    }
}

/// The state-changing part of a cross-window drop, kept independent of
/// SwiftUI's DropInfo so the exact detach/attach lifecycle is regression
/// testable without synthesizing an AppKit drag session.
@MainActor
enum SidebarWorkspaceWindowMover {
    static func move(
        tabId: UUID,
        from source: TabManager,
        to destination: TabManager,
        at index: Int? = nil
    ) -> Bool {
        guard source !== destination,
              !destination.tabs.contains(where: { $0.id == tabId }),
              let workspace = source.detachWorkspace(tabId: tabId)
        else { return false }

        destination.attachWorkspace(workspace, at: index, select: true)
        return true
    }
}

enum SidebarTabDragPayload {
    static let typeIdentifier = "com.termmesh.sidebar-tab-reorder"
    private static let prefix = "term-mesh.sidebar-tab."

    @MainActor
    static func provider(for tabId: UUID) -> NSItemProvider {
        let payload = payload(for: tabId)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: typeIdentifier, visibility: .ownProcess) { completion in
            completion(payload, nil)
            return nil
        }
        return provider
    }

    /// Records the drag app-wide and returns the bytes put on the pasteboard.
    @MainActor
    static func payload(for tabId: UUID) -> Data {
        SidebarActiveDrag.shared.begin(tabId: tabId)
        return Data("\(prefix)\(tabId.uuidString)".utf8)
    }

    /// The same for a row under Peer Hosts, with the mirror it has open, if any.
    @MainActor
    static func payload(for peerWorkspace: SidebarActiveDrag.PeerWorkspaceDrag, mirrorId: UUID?) -> Data {
        SidebarActiveDrag.shared.begin(tabId: mirrorId, peerWorkspace: peerWorkspace)
        return Data("\(prefix)\(mirrorId?.uuidString ?? "peer")".utf8)
    }
}

struct SidebarTabDropDelegate: DropDelegate {
    let targetTabId: UUID?
    let tabManager: TabManager
    @Binding var draggedTabId: UUID?
    @Binding var selectedTabIds: Set<UUID>
    @Binding var lastSidebarSelectionIndex: Int?
    let targetRowHeight: CGFloat?
    let dragAutoScrollController: SidebarDragAutoScrollController
    @Binding var dropIndicator: SidebarDropIndicator?

    /// The workspace being dragged, from this window's own state when the drag
    /// started here, otherwise from the app-wide source recorded at drag start.
    /// Without the fallback a drag can never leave the window it began in.
    @MainActor
    private var sourceTabId: UUID? {
        draggedTabId ?? SidebarActiveDrag.shared.tabId
    }

    func validateDrop(info: DropInfo) -> Bool {
        let hasType = info.hasItemsConforming(to: [SidebarTabDragPayload.typeIdentifier])
        let hasDrag = MainActor.assumeIsolated { sourceTabId != nil }
        #if DEBUG
        dlog("sidebar.validateDrop target=\(targetTabId?.uuidString.prefix(5) ?? "end") hasType=\(hasType) hasDrag=\(hasDrag)")
        #endif
        return hasType && hasDrag
    }

    func dropEntered(info: DropInfo) {
        #if DEBUG
        dlog("sidebar.dropEntered target=\(targetTabId?.uuidString.prefix(5) ?? "end")")
        #endif
        dragAutoScrollController.updateFromDragLocation()
        updateDropIndicator(for: info)
    }

    func dropExited(info: DropInfo) {
#if DEBUG
        dlog("sidebar.dropExited target=\(targetTabId?.uuidString.prefix(5) ?? "end")")
#endif
        if dropIndicator?.tabId == targetTabId {
            dropIndicator = nil
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        dragAutoScrollController.updateFromDragLocation()
        updateDropIndicator(for: info)
#if DEBUG
        dlog(
            "sidebar.dropUpdated target=\(targetTabId?.uuidString.prefix(5) ?? "end") " +
            "indicator=\(debugIndicator(dropIndicator))"
        )
#endif
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        defer {
            draggedTabId = nil
            SidebarActiveDrag.shared.end(reason: "drop")
            dropIndicator = nil
            dragAutoScrollController.stop()
        }
        #if DEBUG
        dlog("sidebar.drop target=\(targetTabId?.uuidString.prefix(5) ?? "end")")
        #endif
        guard let draggedTabId = sourceTabId else {
#if DEBUG
            dlog("sidebar.drop.abort reason=missingDraggedTab")
#endif
            return false
        }
        guard let fromIndex = tabManager.tabs.firstIndex(where: { $0.id == draggedTabId }) else {
            // Not one of this window's rows — the drag came from another
            // window, so this is a move rather than a reorder. A peer mirror
            // survives the move: its registration is keyed by lease and host
            // workspace id and holds no TabManager reference
            // (PeerClientCoordinator.mirroredWorkspace), while detach/attach
            // only rewrites the tabs array.
            return moveWorkspaceFromAnotherWindow(draggedTabId)
        }
        let tabIds = tabManager.tabs.map(\.id)
        guard let targetIndex = SidebarDropPlanner.targetIndex(
            draggedTabId: draggedTabId,
            targetTabId: targetTabId,
            indicator: dropIndicator,
            tabIds: tabIds
        ) else {
#if DEBUG
            dlog(
                "sidebar.drop.abort reason=noTargetIndex tab=\(draggedTabId.uuidString.prefix(5)) " +
                "target=\(targetTabId?.uuidString.prefix(5) ?? "end") indicator=\(debugIndicator(dropIndicator))"
            )
#endif
            return false
        }

        guard fromIndex != targetIndex else {
#if DEBUG
            dlog("sidebar.drop.noop from=\(fromIndex) to=\(targetIndex)")
#endif
            syncSidebarSelection()
            return true
        }

#if DEBUG
        dlog("sidebar.drop.commit tab=\(draggedTabId.uuidString.prefix(5)) from=\(fromIndex) to=\(targetIndex)")
#endif
        _ = tabManager.reorderWorkspace(tabId: draggedTabId, toIndex: targetIndex)
        if let selectedId = tabManager.selectedTabId {
            selectedTabIds = [selectedId]
            syncSidebarSelection(preferredSelectedTabId: selectedId)
        } else {
            selectedTabIds = []
            syncSidebarSelection()
        }
        return true
    }

    /// Move a workspace here from the window that currently owns it.
    ///
    /// The one-view rule for peer mirrors stays intact: this relocates the
    /// single view rather than cloning it, so nothing starts competing over
    /// the shell's size the way two windows onto one shell would.
    @MainActor
    private func moveWorkspaceFromAnotherWindow(_ tabId: UUID) -> Bool {
        guard let source = AppDelegate.shared?.tabManagerFor(tabId: tabId),
              source !== tabManager
        else {
#if DEBUG
            dlog("sidebar.drop.abort reason=draggedTabMissing tab=\(tabId.uuidString.prefix(5))")
#endif
            return false
        }

        // Resolve the insertion point against this window's rows, so the
        // indicator the person is looking at is the position they get.
        // `SidebarDropPlanner.targetIndex` cannot serve here: it plans a
        // reorder and assumes the dragged row is already among these tabs.
        let insertIndex = SidebarDropPlanner.incomingInsertionIndex(
            indicator: dropIndicator,
            targetTabId: targetTabId,
            tabIds: tabManager.tabs.map(\.id)
        )

        guard SidebarWorkspaceWindowMover.move(
            tabId: tabId,
            from: source,
            to: tabManager,
            at: insertIndex
        ) else {
#if DEBUG
            dlog("sidebar.drop.abort reason=detachFailed tab=\(tabId.uuidString.prefix(5))")
#endif
            return false
        }
#if DEBUG
        dlog("sidebar.drop.moveWindow tab=\(tabId.uuidString.prefix(5)) to=\(insertIndex)")
#endif
        selectedTabIds = [tabId]
        syncSidebarSelection(preferredSelectedTabId: tabId)
        return true
    }

    private func updateDropIndicator(for info: DropInfo) {
        let tabIds = tabManager.tabs.map(\.id)
        let source = MainActor.assumeIsolated { sourceTabId }
        if let source, !tabIds.contains(source) {
            dropIndicator = SidebarDropPlanner.incomingIndicator(
                targetTabId: targetTabId,
                tabIds: tabIds,
                pointerY: targetTabId == nil ? nil : info.location.y,
                targetHeight: targetRowHeight
            )
            return
        }
        dropIndicator = SidebarDropPlanner.indicator(
            draggedTabId: source,
            targetTabId: targetTabId,
            tabIds: tabIds,
            pointerY: targetTabId == nil ? nil : info.location.y,
            targetHeight: targetRowHeight
        )
    }

    private func syncSidebarSelection(preferredSelectedTabId: UUID? = nil) {
        let selectedId = preferredSelectedTabId ?? tabManager.selectedTabId
        if let selectedId {
            lastSidebarSelectionIndex = tabManager.tabs.firstIndex { $0.id == selectedId }
        } else {
            lastSidebarSelectionIndex = nil
        }
    }

    private func debugIndicator(_ indicator: SidebarDropIndicator?) -> String {
        guard let indicator else { return "nil" }
        let tabText = indicator.tabId.map { String($0.uuidString.prefix(5)) } ?? "end"
        return "\(tabText):\(indicator.edge == .top ? "top" : "bottom")"
    }
}

/// Catches a workspace dropped anywhere on the sidebar that no row claimed,
/// and moves it into this window.
///
/// The row and empty-area delegates only cover the Local Workspaces list; the
/// Projects axis and the Remote Hosts section take no drop at all, and the
/// empty area collapses to nothing once the list is full — which is exactly
/// the window a person is most likely to be dragging work into.
///
/// It deliberately does not place the row. Position is only stored for the
/// Local Workspaces list, which is `tabManager.tabs` itself, and per host for
/// the Remote Hosts section, whose rows take their own reorder drags. The
/// Projects axis sorts by project label. A workspace from another window has no
/// place in either, so this appends and lets the receiving window present it
/// under its own rules.
struct SidebarWindowMoveDropDelegate: DropDelegate {
    let tabManager: TabManager
    @Binding var selectedTabIds: Set<UUID>
    @Binding var lastSidebarSelectionIndex: Int?

    /// Only a drag that started in another window. A drag from this window is
    /// left to the row delegates, which can also reorder.
    @MainActor
    private var incomingTabId: UUID? {
        guard let id = SidebarActiveDrag.shared.tabId else { return nil }
        guard !tabManager.tabs.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    func validateDrop(info: DropInfo) -> Bool {
        let hasType = info.hasItemsConforming(to: [SidebarTabDragPayload.typeIdentifier])
        let incoming = MainActor.assumeIsolated { incomingTabId != nil }
#if DEBUG
        dlog("sidebar.windowMove.validate hasType=\(hasType) incoming=\(incoming)")
#endif
        return hasType && incoming
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { SidebarActiveDrag.shared.end(reason: "window_move_drop") }
        guard let tabId = incomingTabId else { return false }
        guard let source = AppDelegate.shared?.tabManagerFor(tabId: tabId),
              source !== tabManager
        else {
#if DEBUG
            dlog("sidebar.windowMove.abort reason=sourceMissing tab=\(tabId.uuidString.prefix(5))")
#endif
            return false
        }
        guard SidebarWorkspaceWindowMover.move(
            tabId: tabId,
            from: source,
            to: tabManager
        ) else {
#if DEBUG
            dlog("sidebar.windowMove.abort reason=detachFailed tab=\(tabId.uuidString.prefix(5))")
#endif
            return false
        }
#if DEBUG
        dlog("sidebar.drop.moveWindow tab=\(tabId.uuidString.prefix(5)) to=end source=fallback")
#endif
        selectedTabIds = [tabId]
        lastSidebarSelectionIndex = tabManager.tabs.firstIndex { $0.id == tabId }
        return true
    }
}

/// Finder-style spring-loading for pane drags: holding a dragged pane over a
/// workspace row opens that workspace, so the pane can land in its splits.
/// The row itself never takes the pane.
struct SidebarPaneSpringLoadDropDelegate: DropDelegate {
    /// Bonsplit's tab-transfer type, which every pane and tab drag carries.
    static let paneDragTypeIdentifier = "com.splittabbar.tabtransfer"
    static let paneDragType = UTType(exportedAs: paneDragTypeIdentifier, conformingTo: .data)
    static let delay: TimeInterval = 0.5

    let open: @MainActor () -> Void

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [Self.paneDragType])
    }

    func dropEntered(info: DropInfo) {
#if DEBUG
        dlog("sidebar.paneDrag.entered")
#endif
        MainActor.assumeIsolated { SidebarPaneSpringLoadTimer.shared.start(after: Self.delay, open) }
    }

    func dropExited(info: DropInfo) {
        MainActor.assumeIsolated { SidebarPaneSpringLoadTimer.shared.cancel() }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    /// Released on the row before the timer fired: open the workspace now,
    /// but report no drop so the pane is not consumed.
    func performDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated {
            SidebarPaneSpringLoadTimer.shared.cancel()
            open()
        }
        return false
    }
}

/// A workspace row takes both sidebar reorders and pane drags through one
/// `onDrop`: a second `onDrop` on the row was never called during a pane drag.
struct SidebarRowDropDelegate: DropDelegate {
    let reorder: SidebarTabDropDelegate
    let springLoad: SidebarPaneSpringLoadDropDelegate

    private func isPaneDrag(_ info: DropInfo) -> Bool {
        !info.hasItemsConforming(to: [SidebarTabDragPayload.typeIdentifier])
            && info.hasItemsConforming(to: [SidebarPaneSpringLoadDropDelegate.paneDragType])
    }

    func validateDrop(info: DropInfo) -> Bool {
        isPaneDrag(info) ? springLoad.validateDrop(info: info) : reorder.validateDrop(info: info)
    }

    func dropEntered(info: DropInfo) {
        if isPaneDrag(info) { springLoad.dropEntered(info: info) } else { reorder.dropEntered(info: info) }
    }

    func dropExited(info: DropInfo) {
        if isPaneDrag(info) { springLoad.dropExited(info: info) } else { reorder.dropExited(info: info) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        isPaneDrag(info) ? springLoad.dropUpdated(info: info) : reorder.dropUpdated(info: info)
    }

    func performDrop(info: DropInfo) -> Bool {
        isPaneDrag(info) ? springLoad.performDrop(info: info) : reorder.performDrop(info: info)
    }
}

@MainActor
final class SidebarPaneSpringLoadTimer {
    static let shared = SidebarPaneSpringLoadTimer()
    private var pending: DispatchWorkItem?

    func start(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        pending?.cancel()
        let item = DispatchWorkItem { MainActor.assumeIsolated { action() } }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func cancel() {
        pending?.cancel()
        pending = nil
    }
}
