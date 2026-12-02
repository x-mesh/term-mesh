import AppKit
import UniformTypeIdentifiers
import SwiftUI

/// Starts an in-app drag (a tab transfer by default) as an AppKit dragging session.
///
/// Used instead of SwiftUI's `onDrag`, which reports neither where nor when a
/// drag ends outside the app (its mouse-up never reaches the app), and whose
/// item provider is published to other apps as a file promise, so Finder wrote
/// a "Bonsplit Tab Transfer" file. Put this view behind the dragged content: it
/// never takes a click, and begins the session once a left-button press on it
/// has moved past the drag threshold.
public struct DragSessionSourceView: NSViewRepresentable {
    let pasteboardType: NSPasteboard.PasteboardType
    let onBegin: () -> Data?
    let dragImage: () -> NSImage?
    /// Called once per started session with the end point in screen coordinates.
    let onEnd: (_ screenPoint: NSPoint, _ operation: NSDragOperation) -> Void

    /// `onBegin` returns the payload put on the pasteboard as `pasteboardType`
    /// (Bonsplit's tab transfer by default), or nil to not drag.
    public init(
        pasteboardType: NSPasteboard.PasteboardType = NSPasteboard.PasteboardType("com.splittabbar.tabtransfer"),
        onBegin: @escaping () -> Data?,
        dragImage: @escaping () -> NSImage?,
        onEnd: @escaping (_ screenPoint: NSPoint, _ operation: NSDragOperation) -> Void
    ) {
        self.pasteboardType = pasteboardType
        self.onBegin = onBegin
        self.dragImage = dragImage
        self.onEnd = onEnd
    }

    public func makeNSView(context: Context) -> DragSessionSourceNSView {
        let view = DragSessionSourceNSView()
        view.handlers = self
        return view
    }

    public func updateNSView(_ nsView: DragSessionSourceNSView, context: Context) {
        nsView.handlers = self
    }

    public static func dismantleNSView(_ nsView: DragSessionSourceNSView, coordinator: ()) {
        nsView.removeMonitor()
    }
}

public final class DragSessionSourceNSView: NSView, NSDraggingSource {
    var handlers: DragSessionSourceView?

    private static let dragThreshold: CGFloat = 4
    private var monitor: Any?
    private var pressLocation: NSPoint?
    private var sessionActive = false

    override public func hitTest(_ point: NSPoint) -> NSView? { nil }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeMonitor()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            self?.handle(event)
            return event
        }
    }

    func removeMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        pressLocation = nil
    }

    private func handle(_ event: NSEvent) {
        guard let window, event.window === window else { return }
        switch event.type {
        case .leftMouseDown:
            let local = convert(event.locationInWindow, from: nil)
            pressLocation = (bounds.contains(local) && !isHiddenOrHasHiddenAncestor) ? event.locationInWindow : nil
        case .leftMouseDragged:
            guard let start = pressLocation, !sessionActive else { return }
            let dx = event.locationInWindow.x - start.x
            let dy = event.locationInWindow.y - start.y
            guard dx * dx + dy * dy >= Self.dragThreshold * Self.dragThreshold else { return }
            pressLocation = nil
            beginSession(with: event)
        default:
            pressLocation = nil
        }
    }

    private func beginSession(with event: NSEvent) {
        guard let handlers, let data = handlers.onBegin() else { return }
        let item = NSPasteboardItem()
        item.setData(data, forType: handlers.pasteboardType)

        let draggingItem = NSDraggingItem(pasteboardWriter: item)
        let image = handlers.dragImage() ?? NSImage(size: bounds.size)
        let origin = convert(event.locationInWindow, from: nil)
        draggingItem.setDraggingFrame(
            NSRect(
                x: origin.x - image.size.width / 2,
                y: origin.y - image.size.height / 2,
                width: image.size.width,
                height: image.size.height
            ),
            contents: image
        )
        sessionActive = true
        let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
        // A drop outside every window becomes a new window, so the image must not fly back.
        session.animatesToStartingPositionsOnCancelOrFail = false
    }

    public func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        // Other applications get no operation, so none of them (Finder included)
        // can accept the tab or materialize its payload. Inside the app a drop
        // into another Bonsplit controller proposes .copy until it decodes the
        // payload (SplitViewController.pendingTabDropOperation), so allow both.
        context == .withinApplication ? [.move, .copy] : []
    }

    public func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        sessionActive = false
        handlers?.onEnd(screenPoint, operation)
    }
}
