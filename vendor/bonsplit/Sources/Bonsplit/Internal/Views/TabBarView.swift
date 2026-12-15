import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum TabBarStyling {
    static func showsPaneTools(isFocused: Bool, isHovered: Bool) -> Bool {
        isFocused || isHovered
    }

    /// Below this width the row of tools leaves the tab too little room to show
    /// its title, so they fold into one menu.
    static let foldedToolsBarWidth: CGFloat = 340

    static func foldsPaneTools(barWidth: CGFloat) -> Bool {
        barWidth > 0 && barWidth < foldedToolsBarWidth
    }

    /// Before the strip is measured the width is zero; fall back to the
    /// regular maximum rather than collapsing every tab to its minimum.
    static func tabMaxWidth(containerWidth: CGFloat) -> CGFloat {
        guard containerWidth > 0 else { return TabBarMetrics.tabMaxWidth }
        return max(TabBarMetrics.tabMinWidth, min(TabBarMetrics.tabMaxWidth, containerWidth))
    }
}

struct TabContextMenuState {
    let isPinned: Bool
    let isUnread: Bool
    let isBrowser: Bool
    let isTerminal: Bool
    let hasCustomTitle: Bool
    let canCloseToLeft: Bool
    let canCloseToRight: Bool
    let canCloseOthers: Bool
    let canMoveToLeftPane: Bool
    let canMoveToRightPane: Bool
    let isZoomed: Bool
    let hasSplits: Bool
    let shortcuts: [TabContextAction: KeyboardShortcut]

    var canMarkAsUnread: Bool {
        !isUnread
    }

    var canMarkAsRead: Bool {
        isUnread
    }
}

/// Tab bar view with scrollable tabs, drag/drop support, and split buttons
struct TabBarView: View {
    @Environment(BonsplitController.self) private var controller
    @Environment(SplitViewController.self) private var splitViewController
    
    @Bindable var pane: PaneState
    let isFocused: Bool
    var showSplitButtons: Bool = true

    @State private var dropTargetIndex: Int?
    @State private var dropLifecycle: TabDropLifecycle = .idle
    @State private var scrollOffset: CGFloat = 0
    @State private var contentWidth: CGFloat = 0
    /// The strip's width changes on every frame of a pane resize. Holding it
    /// as view state re-evaluated the whole bar on each of those frames, so
    /// only what the bar draws from it is state: `tabMaxWidth`,
    /// `canScrollRight`, and `foldsTools` for the bar's own width.
    @State private var stripWidth = StripWidth()
    @State private var tabMaxWidth = TabBarMetrics.tabMaxWidth
    @State private var canScrollRight = false
    @State private var isBarHovered = false
    @State private var foldsTools = false
    @StateObject private var controlKeyMonitor = TabControlShortcutKeyMonitor()

    private var canScrollLeft: Bool {
        scrollOffset > 1
    }

    private final class StripWidth {
        var value: CGFloat = 0
    }

    private func stripWidthChanged(to width: CGFloat) {
        stripWidth.value = width
        let maxWidth = TabBarStyling.tabMaxWidth(containerWidth: width)
        if maxWidth != tabMaxWidth { tabMaxWidth = maxWidth }
        updateCanScrollRight(scrollOffset: scrollOffset, contentWidth: contentWidth)
    }

    private func stripContentChanged(to frame: CGRect) {
        scrollOffset = -frame.minX
        contentWidth = frame.width
        updateCanScrollRight(scrollOffset: -frame.minX, contentWidth: frame.width)
    }

    private func updateCanScrollRight(scrollOffset: CGFloat, contentWidth: CGFloat) {
        let width = stripWidth.value
        let scrolls = contentWidth > width && scrollOffset < contentWidth - width - 1
        if scrolls != canScrollRight { canScrollRight = scrolls }
    }

    /// Whether this tab bar should show full saturation (focused or drag source)
    private var shouldShowFullSaturation: Bool {
        isFocused || splitViewController.dragSourcePaneId == pane.id
    }

    private var tabBarSaturation: Double {
        shouldShowFullSaturation ? 1.0 : 0.0
    }

    private var appearance: BonsplitConfiguration.Appearance {
        controller.configuration.appearance
    }

    private var showsControlShortcutHints: Bool {
        isFocused && controlKeyMonitor.isShortcutHintVisible
    }

    var body: some View {
        HStack(spacing: 0) {
            // Scrollable tabs with fade overlays
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: TabBarMetrics.tabSpacing) {
                        ForEach(Array(pane.tabs.enumerated()), id: \.element.id) { index, tab in
                            tabItem(for: tab, at: index)
                                .id(tab.id)
                        }

                        // Unified drop zone after the last tab. This is at least a small hit
                        // target (so the user can always drop "after the last tab") and it
                        // supports dropping after the last tab.
                        dropZoneAfterTabs
                    }
                    .padding(.horizontal, TabBarMetrics.barPadding)
                    // Keep tab insert/remove/reorder instant without suppressing unrelated
                    // subtree animations (for example, shortcut-hint fades).
                    .animation(nil, value: pane.tabs.map(\.id))
                    .background(
                        GeometryReader { contentGeo in
                            Color.clear
                                .onChange(of: contentGeo.frame(in: .named("tabScroll"))) { _, newFrame in
                                    stripContentChanged(to: newFrame)
                                }
                                .onAppear {
                                    stripContentChanged(to: contentGeo.frame(in: .named("tabScroll")))
                                }
                        }
                    )
                }
                // When the tab strip is shorter than the visible area, allow dropping in the
                // empty trailing space without forcing tabs to stretch. The reader is an
                // overlay so that a width change re-evaluates this drop target alone.
                .overlay {
                    GeometryReader { stripGeo in
                        let trailing = max(0, stripGeo.size.width - contentWidth)
                        if trailing >= 1 {
                            Color.clear
                                .frame(width: trailing, height: TabBarMetrics.tabHeight)
                                .contentShape(Rectangle())
                                .onDrop(of: [.tabTransfer], delegate: TabDropDelegate(
                                    targetIndex: pane.tabs.count,
                                    pane: pane,
                                    bonsplitController: controller,
                                    controller: splitViewController,
                                    dropTargetIndex: $dropTargetIndex,
                                    dropLifecycle: $dropLifecycle
                                ))
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                        }
                    }
                }
                .coordinateSpace(name: "tabScroll")
                .background(
                    GeometryReader { stripGeo in
                        Color.clear
                            .onAppear { stripWidthChanged(to: stripGeo.size.width) }
                            .onChange(of: stripGeo.size.width) { _, newWidth in
                                stripWidthChanged(to: newWidth)
                            }
                    }
                )
                .onAppear {
                    if let tabId = pane.selectedTabId {
                        proxy.scrollTo(tabId, anchor: .center)
                    }
                }
                .onChange(of: pane.selectedTabId) { _, newTabId in
                    if let tabId = newTabId {
                        // Keep tab selection changes instant; scrolling to the focused tab should
                        // not animate (avoids feeling like tabs "linger" during drag/drop).
                        withTransaction(Transaction(animation: nil)) {
                            proxy.scrollTo(tabId, anchor: .center)
                        }
                    }
                }
            }
            .frame(height: TabBarMetrics.barHeight)
            .overlay(fadeOverlays)

            // The badge stays when the tools hide: it reports state, and
            // state matters most for a pane nobody is looking at.
            paneBadge

            // Hidden tools give their width back: a narrow pane cannot spare the
            // row of buttons, and keeping their space truncated and scrolled
            // its own tab.
            if showSplitButtons,
               TabBarStyling.showsPaneTools(isFocused: isFocused, isHovered: isBarHovered) {
                Group {
                    if foldsTools {
                        foldedToolsMenu
                    } else {
                        splitButtons
                    }
                }
                .saturation(tabBarSaturation)
            }
        }
        .padding(.leading, TabBarMetrics.barLeadingInset)
        .background(
            GeometryReader { geometry in
                Color.clear
                    .onAppear { foldsTools = TabBarStyling.foldsPaneTools(barWidth: geometry.size.width) }
                    .onChange(of: geometry.size.width) { _, width in
                        let folds = TabBarStyling.foldsPaneTools(barWidth: width)
                        if folds != foldsTools { foldsTools = folds }
                    }
            }
        )
        .frame(height: TabBarMetrics.barHeight)
        .coordinateSpace(name: "tabBar")
        .contentShape(Rectangle())
        .onHover { hovering in
            isBarHovered = hovering
        }
        .background(tabBarBackground)
        .background(
            TabBarHostWindowReader { window in
                controlKeyMonitor.setHostWindow(window)
            }
            .frame(width: 0, height: 0)
        )
        // Clear drop state when drag ends elsewhere (cancelled, dropped in another pane, etc.)
        .onChange(of: splitViewController.draggingTab) { _, newValue in
#if DEBUG
            dlog(
                "tab.dragState pane=\(pane.id.id.uuidString.prefix(5)) " +
                "draggingTab=\(newValue != nil ? 1 : 0) " +
                "activeDragTab=\(splitViewController.activeDragTab != nil ? 1 : 0)"
            )
#endif
            if newValue == nil {
                dropTargetIndex = nil
                dropLifecycle = .idle
            }
        }
        .onAppear {
            controlKeyMonitor.start()
        }
        .onDisappear {
            controlKeyMonitor.stop()
        }
    }

    // MARK: - Tab Item

    @ViewBuilder
    private func tabItem(for tab: TabItem, at index: Int) -> some View {
        let contextMenuState = contextMenuState(for: tab, at: index)
        let showsZoomIndicator = splitViewController.zoomedPaneId == pane.id && pane.selectedTabId == tab.id
        TabItemView(
            tab: tab,
            isSelected: pane.selectedTabId == tab.id,
            showsZoomIndicator: showsZoomIndicator,
            appearance: appearance,
            saturation: tabBarSaturation,
            titleEmphasis: TabItemStyling.titleEmphasis(
                isEnabled: appearance.emphasizesFocusedTabTitle,
                isPaneFocused: isFocused,
                isSelected: pane.selectedTabId == tab.id
            ),
            controlShortcutDigit: tabControlShortcutDigit(for: index, tabCount: pane.tabs.count),
            showsControlShortcutHint: showsControlShortcutHints,
            shortcutModifierSymbol: controlKeyMonitor.shortcutModifierSymbol,
            contextMenuState: contextMenuState,
            onSelect: {
                // Tab selection must be instant. Animating this transaction causes the pane
                // content (often swapped via opacity) to crossfade, which is undesirable for
                // terminal/browser surfaces.
#if DEBUG
                dlog("tab.select pane=\(pane.id.id.uuidString.prefix(5)) tab=\(tab.id.uuidString.prefix(5)) title=\"\(tab.title)\"")
#endif
                withTransaction(Transaction(animation: nil)) {
                    pane.selectTab(tab.id)
                    controller.focusPane(pane.id)
                }
            },
            onClose: {
                guard !tab.isPinned else { return }
                // Close should be instant (no fade-out/removal animation).
#if DEBUG
                dlog("tab.close pane=\(pane.id.id.uuidString.prefix(5)) tab=\(tab.id.uuidString.prefix(5)) title=\"\(tab.title)\"")
#endif
                withTransaction(Transaction(animation: nil)) {
                    controller.onTabCloseRequest?(TabID(id: tab.id), pane.id)
                    _ = controller.closeTab(TabID(id: tab.id), inPane: pane.id)
                }
            },
            onZoomToggle: {
                // Route through the delegate (same path as the context-menu
                // action) so the host app can run its portal visibility logic;
                // toggling the internal controller directly bypasses it.
                controller.requestTabContextAction(.toggleZoom, for: TabID(id: tab.id), inPane: pane.id)
            },
            onContextAction: { action in
                controller.requestTabContextAction(action, for: TabID(id: tab.id), inPane: pane.id)
            }
        )
        // The tab strip scrolls, so nothing caps a tab at the pane's width; a
        // tab wider than its pane scrolled its icon out of view. Truncate the
        // title instead.
        .frame(maxWidth: tabMaxWidth)
        .background(
            DragSessionSourceView(
                onBegin: { beginTabDrag(for: tab) },
                dragImage: { tabDragImage(for: tab) },
                outsideDragImage: { controller.tabDragPreviewImage?(TabID(id: tab.id), true) },
                onEnd: { point, operation in endTabDrag(for: tab, screenPoint: point, operation: operation) }
            )
        )
        .onDrop(of: [.tabTransfer], delegate: TabDropDelegate(
            targetIndex: index,
            pane: pane,
            bonsplitController: controller,
            controller: splitViewController,
            dropTargetIndex: $dropTargetIndex,
            dropLifecycle: $dropLifecycle
        ))
        .overlay(alignment: .leading) {
            if dropTargetIndex == index {
                dropIndicator
                    .saturation(tabBarSaturation)
            }
        }
    }

    private func contextMenuState(for tab: TabItem, at index: Int) -> TabContextMenuState {
        let leftTabs = pane.tabs.prefix(index)
        let canCloseToLeft = leftTabs.contains(where: { !$0.isPinned })
        let canCloseToRight: Bool
        if (index + 1) < pane.tabs.count {
            canCloseToRight = pane.tabs.suffix(from: index + 1).contains(where: { !$0.isPinned })
        } else {
            canCloseToRight = false
        }
        let canCloseOthers = pane.tabs.enumerated().contains { itemIndex, item in
            itemIndex != index && !item.isPinned
        }
        return TabContextMenuState(
            isPinned: tab.isPinned,
            isUnread: tab.showsNotificationBadge,
            isBrowser: tab.kind == "browser",
            isTerminal: tab.kind == "terminal",
            hasCustomTitle: tab.hasCustomTitle,
            canCloseToLeft: canCloseToLeft,
            canCloseToRight: canCloseToRight,
            canCloseOthers: canCloseOthers,
            canMoveToLeftPane: controller.adjacentPane(to: pane.id, direction: .left) != nil,
            canMoveToRightPane: controller.adjacentPane(to: pane.id, direction: .right) != nil,
            isZoomed: splitViewController.zoomedPaneId == pane.id,
            hasSplits: splitViewController.rootNode.allPaneIds.count > 1,
            shortcuts: controller.contextMenuShortcuts
        )
    }

    // MARK: - Item Provider

    /// Records the drag in both observable and non-observable state, and returns
    /// the payload the AppKit dragging session puts on the pasteboard.
    private func beginTabDrag(for tab: TabItem) -> Data? {
#if DEBUG
        dlog("tab.dragStart pane=\(pane.id.id.uuidString.prefix(5)) tab=\(tab.id.uuidString.prefix(5)) title=\"\(tab.title)\"")
#endif
        guard let data = try? JSONEncoder().encode(TabTransferData(tab: tab, sourcePaneId: pane.id.id)) else {
            return nil
        }
        // Clear any stale drop indicator from previous incomplete drag
        dropTargetIndex = nil
        dropLifecycle = .idle

        // Set drag source for visual feedback (observable) and drop delegates (non-observable).
        splitViewController.dragGeneration += 1
        splitViewController.draggingTab = tab
        splitViewController.dragSourcePaneId = pane.id
        splitViewController.activeDragTab = tab
        splitViewController.activeDragSourcePaneId = pane.id
        return data
    }

    /// The session ended: AppKit has already delivered any in-app drop, so the
    /// drag state can be cleared, and the host learns where the tab was let go.
    private func endTabDrag(for tab: TabItem, screenPoint: NSPoint, operation: NSDragOperation) {
        let controller = splitViewController
        let dragGen = controller.dragGeneration
        let end = BonsplitController.TabDragEnd(
            tabId: TabID(id: tab.id),
            sourcePaneId: pane.id,
            screenPoint: screenPoint,
            wasAccepted: !operation.isEmpty
        )
        let host = self.controller
        // Use async to avoid mutating @Observable state during the drag callback.
        DispatchQueue.main.async {
            if controller.dragGeneration == dragGen,
               controller.draggingTab != nil || controller.activeDragTab != nil {
#if DEBUG
                dlog("tab.dragEnd cleared accepted=\(end.wasAccepted) point=\(Int(screenPoint.x)),\(Int(screenPoint.y))")
#endif
                controller.draggingTab = nil
                controller.dragSourcePaneId = nil
                controller.activeDragTab = nil
                controller.activeDragSourcePaneId = nil
            }
            host.onTabDragEnded?(end)
        }
    }

    @MainActor
    private func tabDragImage(for tab: TabItem) -> NSImage? {
        if let image = controller.tabDragPreviewImage?(TabID(id: tab.id), false) {
            return image
        }
        let renderer = ImageRenderer(content: TabDragPreview(tab: tab, appearance: appearance))
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        return renderer.nsImage
    }

    private func tabControlShortcutDigit(for index: Int, tabCount: Int) -> Int? {
        for digit in 1...9 {
            if tabIndexForControlShortcutDigit(digit, tabCount: tabCount) == index {
                return digit
            }
        }
        return nil
    }

    private func tabIndexForControlShortcutDigit(_ digit: Int, tabCount: Int) -> Int? {
        guard tabCount > 0, digit >= 1, digit <= 9 else { return nil }
        if digit == 9 {
            return tabCount - 1
        }
        let index = digit - 1
        return index < tabCount ? index : nil
    }

    // MARK: - Drop Zone at End

    @ViewBuilder
    private var dropZoneAfterTabs: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 30, height: TabBarMetrics.tabHeight)
            .contentShape(Rectangle())
            .onDrop(of: [.tabTransfer], delegate: TabDropDelegate(
                targetIndex: pane.tabs.count,
                pane: pane,
                bonsplitController: controller,
                controller: splitViewController,
                dropTargetIndex: $dropTargetIndex,
                dropLifecycle: $dropLifecycle
            ))
            .overlay(alignment: .leading) {
                if dropTargetIndex == pane.tabs.count {
                    dropIndicator
                        .saturation(tabBarSaturation)
                }
            }
    }

    // MARK: - Drop Indicator

    @ViewBuilder
    private var dropIndicator: some View {
        Capsule()
            .fill(TabBarColors.dropIndicator(for: appearance))
            .frame(width: TabBarMetrics.dropIndicatorWidth, height: TabBarMetrics.dropIndicatorHeight)
            .offset(x: -1)
    }

    // MARK: - Pane Badge

    @ViewBuilder
    private var paneBadge: some View {
        let _ = pane.headerActionsRevision
        if let badge = controller.paneHeaderBadge?(
            pane.id,
            pane.selectedTabId.map { TabID(id: $0) }
        ) {
            Text(badge.text)
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .foregroundStyle(Self.badgeColor(badge.tone))
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Self.badgeColor(badge.tone).opacity(0.15))
                )
                .fixedSize()
                .padding(.trailing, 6)
                .safeHelp(badge.help)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(badge.text)
                .accessibilityIdentifier("paneHeaderBadge")
        }
    }

    private static func badgeColor(_ tone: BonsplitController.PaneHeaderBadge.Tone) -> Color {
        switch tone {
        case .neutral: return .secondary
        case .active: return .accentColor
        case .attention: return .orange
        case .success: return .green
        }
    }

    // MARK: - Split Buttons

    @ViewBuilder
    private var splitButtons: some View {
        let tooltips = controller.configuration.appearance.splitButtonTooltips
        // Read it so this header observes its own pane's revision. Without the
        // read there is no dependency, and a host that changes what its
        // closure returns has no way to say so.
        let _ = pane.headerActionsRevision
        let headerActions = controller.paneHeaderActions?(
            pane.id,
            pane.selectedTabId.map { TabID(id: $0) }
        ) ?? []

        HStack(spacing: 4) {
            Button {
                controller.requestNewTab(kind: "terminal", inPane: pane.id)
            } label: {
                Image(systemName: "terminal")
                    .font(.system(size: 12))
            }
            .buttonStyle(SplitActionButtonStyle(appearance: appearance))
            .safeHelp(tooltips.newTerminal)

            Button {
                controller.requestNewTab(kind: "browser", inPane: pane.id)
            } label: {
                Image(systemName: "globe")
                    .font(.system(size: 12))
            }
            .buttonStyle(SplitActionButtonStyle(appearance: appearance))
            .safeHelp(tooltips.newBrowser)

            Button {
                // 120fps animation handled by SplitAnimator
                controller.splitPane(pane.id, orientation: .horizontal)
            } label: {
                Image(systemName: "square.split.2x1")
                    .font(.system(size: 12))
            }
            .buttonStyle(SplitActionButtonStyle(appearance: appearance))
            .safeHelp(tooltips.splitRight)

            Button {
                // 120fps animation handled by SplitAnimator
                controller.splitPane(pane.id, orientation: .vertical)
            } label: {
                Image(systemName: "square.split.1x2")
                    .font(.system(size: 12))
            }
            .buttonStyle(SplitActionButtonStyle(appearance: appearance))
            .safeHelp(tooltips.splitDown)

            ForEach(headerActions) { action in
                Button {
                    action.action()
                } label: {
                    Image(systemName: action.systemImage)
                        .font(.system(size: 12))
                }
                .buttonStyle(SplitActionButtonStyle(appearance: appearance))
                .safeHelp(action.help)
                .accessibilityLabel(action.accessibilityLabel)
            }
        }
        .padding(.trailing, 8)
    }

    /// The same actions as `splitButtons`, behind one button for narrow panes.
    @ViewBuilder
    private var foldedToolsMenu: some View {
        let tooltips = controller.configuration.appearance.splitButtonTooltips
        let _ = pane.headerActionsRevision
        let headerActions = controller.paneHeaderActions?(
            pane.id,
            pane.selectedTabId.map { TabID(id: $0) }
        ) ?? []

        Menu {
            Button(tooltips.newTerminal) { controller.requestNewTab(kind: "terminal", inPane: pane.id) }
            Button(tooltips.newBrowser) { controller.requestNewTab(kind: "browser", inPane: pane.id) }
            Divider()
            Button(tooltips.splitRight) { controller.splitPane(pane.id, orientation: .horizontal) }
            Button(tooltips.splitDown) { controller.splitPane(pane.id, orientation: .vertical) }
            if !headerActions.isEmpty {
                Divider()
                ForEach(headerActions) { action in
                    Button(action.help) { action.action() }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12))
                .foregroundStyle(TabBarColors.splitActionIcon(for: appearance, isPressed: false))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Pane actions")
        .padding(.trailing, 8)
    }

    // MARK: - Fade Overlays

    @ViewBuilder
    /// Fades only the strip the tab pills sit in. The header shares the card's
    /// surface, and the card's border runs along the header's top edge, so a
    /// fade as tall as the header painted over that border.
    private var fadeOverlays: some View {
        let fadeWidth: CGFloat = 24
        let surface = TabBarColors.paneBackground(for: appearance)

        HStack(spacing: 0) {
            LinearGradient(colors: [surface, surface.opacity(0)], startPoint: .leading, endPoint: .trailing)
                .frame(width: fadeWidth)
                .opacity(canScrollLeft ? 1 : 0)

            Spacer()

            LinearGradient(colors: [surface.opacity(0), surface], startPoint: .leading, endPoint: .trailing)
                .frame(width: fadeWidth)
                .opacity(canScrollRight ? 1 : 0)
        }
        .frame(height: BonsplitCardMetrics.tabPillHeight)
        .allowsHitTesting(false)
    }

    // MARK: - Background

    /// The header shares the card's surface, so it has no fill or separator of
    /// its own; the pane card behind it supplies both.
    private var tabBarBackground: some View {
        Color.clear
    }
}

private struct SplitActionButtonStyle: ButtonStyle {
    let appearance: BonsplitConfiguration.Appearance

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(TabBarColors.splitActionIcon(for: appearance, isPressed: configuration.isPressed))
    }
}

enum TabControlShortcutModifier: Equatable {
    case control
    case command

    var symbol: String {
        switch self {
        case .control:
            return "⌃"
        case .command:
            // Command-hold can reveal pane hints, but pane navigation itself is control-based.
            return "⌃"
        }
    }
}

enum TabControlShortcutHintPolicy {
    static let intentionalHoldDelay: TimeInterval = 0.30
    static let showHintsOnCommandHoldKey = "shortcutHintShowOnCommandHold"
    static let defaultShowHintsOnCommandHold = true

    static func showHintsOnCommandHoldEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: showHintsOnCommandHoldKey) != nil else {
            return defaultShowHintsOnCommandHold
        }
        return defaults.bool(forKey: showHintsOnCommandHoldKey)
    }

    static func hintModifier(
        for modifierFlags: NSEvent.ModifierFlags,
        defaults: UserDefaults = .standard
    ) -> TabControlShortcutModifier? {
        guard showHintsOnCommandHoldEnabled(defaults: defaults) else { return nil }
        let flags = modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == [.control] { return .control }
        if flags == [.command] { return .command }
        return nil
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
        keyWindowNumber: Int?,
        defaults: UserDefaults = .standard
    ) -> Bool {
        hintModifier(for: modifierFlags, defaults: defaults) != nil &&
            isCurrentWindow(
                hostWindowNumber: hostWindowNumber,
                hostWindowIsKey: hostWindowIsKey,
                eventWindowNumber: eventWindowNumber,
                keyWindowNumber: keyWindowNumber
            )
    }
}

private struct TabBarHostWindowReader: NSViewRepresentable {
    let onResolve: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            onResolve(view?.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            onResolve(nsView?.window)
        }
    }
}

@MainActor
private final class TabControlShortcutKeyMonitor: ObservableObject {
    @Published private(set) var isShortcutHintVisible = false
    @Published private(set) var shortcutModifierSymbol = "⌃"

    private weak var hostWindow: NSWindow?
    private var hostWindowDidBecomeKeyObserver: NSObjectProtocol?
    private var hostWindowDidResignKeyObserver: NSObjectProtocol?
    private var flagsMonitor: Any?
    private var keyDownMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var pendingShowWorkItem: DispatchWorkItem?
    private var pendingModifier: TabControlShortcutModifier?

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
            guard self?.isCurrentWindow(eventWindow: event.window) == true else { return event }
            self?.cancelPendingHintShow(resetVisible: true)
            return event
        }

        resignObserver = NotificationCenter.default.addObserver(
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
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
        removeHostWindowObservers()
        cancelPendingHintShow(resetVisible: true)
    }

    private func isCurrentWindow(eventWindow: NSWindow?) -> Bool {
        TabControlShortcutHintPolicy.isCurrentWindow(
            hostWindowNumber: hostWindow?.windowNumber,
            hostWindowIsKey: hostWindow?.isKeyWindow ?? false,
            eventWindowNumber: eventWindow?.windowNumber,
            keyWindowNumber: NSApp.keyWindow?.windowNumber
        )
    }

    private func update(from modifierFlags: NSEvent.ModifierFlags, eventWindow: NSWindow?) {
        guard TabControlShortcutHintPolicy.shouldShowHints(
            for: modifierFlags,
            hostWindowNumber: hostWindow?.windowNumber,
            hostWindowIsKey: hostWindow?.isKeyWindow ?? false,
            eventWindowNumber: eventWindow?.windowNumber,
            keyWindowNumber: NSApp.keyWindow?.windowNumber
        ) else {
            cancelPendingHintShow(resetVisible: true)
            return
        }

        guard let modifier = TabControlShortcutHintPolicy.hintModifier(for: modifierFlags) else {
            cancelPendingHintShow(resetVisible: true)
            return
        }

        if isShortcutHintVisible {
            shortcutModifierSymbol = modifier.symbol
            return
        }

        queueHintShow(for: modifier)
    }

    private func queueHintShow(for modifier: TabControlShortcutModifier) {
        if pendingModifier == modifier, pendingShowWorkItem != nil {
            return
        }

        pendingShowWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingShowWorkItem = nil
            self.pendingModifier = nil
            guard TabControlShortcutHintPolicy.shouldShowHints(
                for: NSEvent.modifierFlags,
                hostWindowNumber: self.hostWindow?.windowNumber,
                hostWindowIsKey: self.hostWindow?.isKeyWindow ?? false,
                eventWindowNumber: nil,
                keyWindowNumber: NSApp.keyWindow?.windowNumber
            ) else { return }
            guard let currentModifier = TabControlShortcutHintPolicy.hintModifier(for: NSEvent.modifierFlags) else { return }
            self.shortcutModifierSymbol = currentModifier.symbol
            withAnimation(.easeInOut(duration: 0.14)) {
                self.isShortcutHintVisible = true
            }
        }

        pendingModifier = modifier
        pendingShowWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + TabControlShortcutHintPolicy.intentionalHoldDelay, execute: workItem)
    }

    private func cancelPendingHintShow(resetVisible: Bool) {
        pendingShowWorkItem?.cancel()
        pendingShowWorkItem = nil
        pendingModifier = nil
        if resetVisible {
            withAnimation(.easeInOut(duration: 0.14)) {
                isShortcutHintVisible = false
            }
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


/// Drop lifecycle state to prevent dropUpdated from re-setting state after performDrop
enum TabDropLifecycle {
    case idle
    case hovering
}

// MARK: - Tab Drop Delegate

struct TabDropDelegate: DropDelegate {
    let targetIndex: Int
    let pane: PaneState
    let bonsplitController: BonsplitController
    let controller: SplitViewController
    @Binding var dropTargetIndex: Int?
    @Binding var dropLifecycle: TabDropLifecycle

    func performDrop(info: DropInfo) -> Bool {
        #if DEBUG
        NSLog("[Bonsplit Drag] performDrop called, targetIndex: \(targetIndex)")
        #endif
#if DEBUG
        dlog("tab.drop pane=\(pane.id.id.uuidString.prefix(5)) targetIndex=\(targetIndex)")
#endif

        // Ensure all drag/drop side-effects run on the main actor. SwiftUI can call these
        // callbacks off-main, and SplitViewController is @MainActor.
        if !Thread.isMainThread {
            return DispatchQueue.main.sync {
                performDrop(info: info)
            }
        }

        // Read from non-observable drag state — @Observable writes from createItemProvider
        // may not have propagated yet when performDrop runs.
        guard let draggedTab = controller.activeDragTab ?? controller.draggingTab,
              let sourcePaneId = controller.activeDragSourcePaneId ?? controller.dragSourcePaneId else {
            guard let transfer = decodeTransfer(from: info),
                  transfer.isFromCurrentProcess else {
                return false
            }
            let request = BonsplitController.ExternalTabDropRequest(
                tabId: TabID(id: transfer.tab.id),
                sourcePaneId: PaneID(id: transfer.sourcePaneId),
                destination: .insert(targetPane: pane.id, targetIndex: targetIndex)
            )
            let handled = bonsplitController.onExternalTabDrop?(request) ?? false
            // Mouse-up ends this target's visual lifecycle even when the host
            // rejects the payload. Otherwise a rejected external drop leaves
            // a stale insertion indicator behind.
            dropLifecycle = .idle
            dropTargetIndex = nil
            return handled
        }

        // Execute synchronously when possible so the dragged tab disappears immediately.
        let applyMove = {
            // Ensure the move itself doesn't animate.
            withTransaction(Transaction(animation: nil)) {
                if sourcePaneId == pane.id {
                    guard let sourceIndex = pane.tabs.firstIndex(where: { $0.id == draggedTab.id }) else { return }
                    // Same-pane no-op: don't mutate the model (and don't show an indicator).
                    if targetIndex == sourceIndex || targetIndex == sourceIndex + 1 {
                        return
                    }
                    pane.moveTab(from: sourceIndex, to: targetIndex)
                } else {
                    _ = bonsplitController.moveTab(
                        TabID(id: draggedTab.id),
                        toPane: pane.id,
                        atIndex: targetIndex
                    )
                }
            }
        }

        applyMove()

        // Clear visual state immediately to prevent lingering indicators.
        // Must happen synchronously before returning, not in async callback.
        // Setting dropLifecycle to idle prevents dropUpdated from re-setting dropTargetIndex.
        dropLifecycle = .idle
        dropTargetIndex = nil
        controller.draggingTab = nil
        controller.dragSourcePaneId = nil
        controller.activeDragTab = nil
        controller.activeDragSourcePaneId = nil

        return true
    }

    func dropEntered(info: DropInfo) {
        #if DEBUG
        NSLog("[Bonsplit Drag] dropEntered at index: \(targetIndex)")
        dlog(
            "tab.dropEntered pane=\(pane.id.id.uuidString.prefix(5)) targetIndex=\(targetIndex) " +
            "hasDrag=\(controller.draggingTab != nil ? 1 : 0) " +
            "hasActive=\(controller.activeDragTab != nil ? 1 : 0)"
        )
        #endif
        dropLifecycle = .hovering
        if shouldSuppressIndicatorForNoopSamePaneDrop() {
            dropTargetIndex = nil
        } else {
            dropTargetIndex = targetIndex
        }
    }

    func dropExited(info: DropInfo) {
        #if DEBUG
        NSLog("[Bonsplit Drag] dropExited from index: \(targetIndex)")
        dlog("tab.dropExited pane=\(pane.id.id.uuidString.prefix(5)) targetIndex=\(targetIndex)")
        #endif
        dropLifecycle = .idle
        if dropTargetIndex == targetIndex {
            dropTargetIndex = nil
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let operation = controller.pendingTabDropOperation(for: decodeTransfer(from: info))
        // Guard against dropUpdated firing after performDrop/dropExited
        // This is the key fix for the lingering indicator bug
        guard dropLifecycle == .hovering else {
#if DEBUG
            dlog("tab.dropUpdated.skip pane=\(pane.id.id.uuidString.prefix(5)) targetIndex=\(targetIndex) reason=lifecycle_idle")
#endif
            return DropProposal(operation: operation)
        }
        // Only update if this is the active target, and suppress same-pane no-op indicators.
        if shouldSuppressIndicatorForNoopSamePaneDrop() {
            if dropTargetIndex == targetIndex {
                dropTargetIndex = nil
            }
        } else if dropTargetIndex != targetIndex {
            dropTargetIndex = targetIndex
        }
#if DEBUG
        dlog(
            "tab.dropUpdated pane=\(pane.id.id.uuidString.prefix(5)) targetIndex=\(targetIndex) " +
            "dropTarget=\(dropTargetIndex.map(String.init) ?? "nil")"
        )
#endif
        return DropProposal(operation: operation)
    }

    func validateDrop(info: DropInfo) -> Bool {
        // Reject drops on inactive workspaces whose views are kept alive in a ZStack.
        guard controller.isInteractive else {
#if DEBUG
            dlog("tab.validateDrop pane=\(pane.id.id.uuidString.prefix(5)) allowed=0 reason=inactive")
#endif
            return false
        }
        // The custom UTType alone is sufficient — only Bonsplit tab drags produce it.
        // Do NOT gate on draggingTab != nil: @Observable changes from createItemProvider
        // may not have propagated to the drop delegate yet, causing false rejections.
        let hasType = info.hasItemsConforming(to: [.tabTransfer])
        guard hasType else { return false }

        // Local drags use in-memory state and are always same-process.
        if controller.activeDragTab != nil || controller.draggingTab != nil {
            return true
        }

        // External drags (another Bonsplit controller) must include a payload from this process.
        guard let transfer = decodeTransfer(from: info),
              transfer.isFromCurrentProcess else {
            return false
        }
#if DEBUG
        let hasDrag = controller.draggingTab != nil
        let hasActive = controller.activeDragTab != nil
        dlog(
            "tab.validateDrop pane=\(pane.id.id.uuidString.prefix(5)) " +
            "allowed=\(hasType ? 1 : 0) hasDrag=\(hasDrag ? 1 : 0) hasActive=\(hasActive ? 1 : 0)"
        )
#endif
        return true
    }

    private func shouldSuppressIndicatorForNoopSamePaneDrop() -> Bool {
        guard let draggedTab = controller.draggingTab,
              controller.dragSourcePaneId == pane.id,
              let sourceIndex = pane.tabs.firstIndex(where: { $0.id == draggedTab.id }) else {
            return false
        }
        // Insertion indices are expressed in "original array" coordinates; after removal,
        // inserting at `sourceIndex` or `sourceIndex + 1` results in no change.
        return targetIndex == sourceIndex || targetIndex == sourceIndex + 1
    }

    private func decodeTransfer(from string: String) -> TabTransferData? {
        guard let data = string.data(using: .utf8),
              let transfer = try? JSONDecoder().decode(TabTransferData.self, from: data) else {
            return nil
        }
        return transfer
    }

    private func decodeTransfer(from info: DropInfo) -> TabTransferData? {
        let pasteboard = NSPasteboard(name: .drag)
        let type = NSPasteboard.PasteboardType(UTType.tabTransfer.identifier)
        if let data = pasteboard.data(forType: type),
           let transfer = try? JSONDecoder().decode(TabTransferData.self, from: data) {
            return transfer
        }
        if let raw = pasteboard.string(forType: type) {
            return decodeTransfer(from: raw)
        }
        return nil
    }
}
