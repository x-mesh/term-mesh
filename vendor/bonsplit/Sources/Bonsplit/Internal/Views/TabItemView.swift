import SwiftUI
import AppKit

private enum TabControlShortcutHintDebugSettings {
    static let xKey = "shortcutHintPaneTabXOffset"
    static let yKey = "shortcutHintPaneTabYOffset"
    static let alwaysShowKey = "shortcutHintAlwaysShow"
    static let defaultX = 0.0
    static let defaultY = 0.0
    static let defaultAlwaysShow = false
    static let range: ClosedRange<Double> = -20...20

    static func clamped(_ value: Double) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

enum TabHostBadgeStyle {
    static let labelFontSize: CGFloat = TabBarMetrics.titleFontSize - 1
    static let dotSize: CGFloat = 6
    static let height: CGFloat = 16
    static let backgroundOpacity: Double = 0.18
    static let selectedTabTintOpacity: Double = 0.22
    static let unselectedTabTintOpacity: Double = 0.10

    /// How strongly a remote tab is filled with its host color, or nil when
    /// the tab is not filled. The selected tab stays the stronger fill, so
    /// selection still reads in a pane of several remote tabs.
    static func tabTintOpacity(badge: TabHostBadge?, isSelected: Bool) -> Double? {
        guard let badge, badge.tintsTab else { return nil }
        return isSelected ? selectedTabTintOpacity : unselectedTabTintOpacity
    }

    /// The name is left out when the title already carries it — a shell that
    /// titles itself `user@host: dir` would otherwise say the host twice.
    static func showsLabel(title: String, badgeLabel: String) -> Bool {
        let label = badgeLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return false }
        return !title.localizedCaseInsensitiveContains(label)
    }
}

/// How a tab draws its title when focused-title emphasis may apply.
enum TabTitleEmphasis: Equatable {
    /// Emphasis is off: the title looks as it always has.
    case none
    /// Emphasis is on for another tab. The title keeps its regular weight but
    /// holds the emphasized width, so moving focus does not resize the tab.
    case reserved
    /// The selected tab of the focused pane.
    case emphasized
}

enum TabItemStyling {
    static func iconSaturation(hasRasterIcon: Bool, tabSaturation: Double) -> Double {
        hasRasterIcon ? 1.0 : tabSaturation
    }

    static func titleEmphasis(isEnabled: Bool, isPaneFocused: Bool, isSelected: Bool) -> TabTitleEmphasis {
        guard isEnabled else { return .none }
        return isPaneFocused && isSelected ? .emphasized : .reserved
    }

    static func shouldShowHoverBackground(isHovered: Bool, isSelected: Bool) -> Bool {
        isHovered && !isSelected
    }

    /// The cached image only stands for the data it was decoded from. When
    /// the tab's data has moved on — cleared, or replaced before the cache
    /// caught up — the current data is drawn instead, so a stale cache can
    /// never keep an icon the tab no longer has.
    static func displayedFaviconImage(cachedImage: NSImage?, cachedData: Data?, currentData: Data?) -> NSImage? {
        if let cachedImage, cachedData == currentData { return cachedImage }
        return currentData.flatMap { NSImage(data: $0) }
    }

    static func resolvedFaviconImage(existing: NSImage?, incomingData: Data?) -> NSImage? {
        guard let incomingData else { return nil }
        if let decoded = NSImage(data: incomingData) {
            // Favicon bitmaps must never be treated as template/tintable symbols.
            decoded.isTemplate = false
            return decoded
        }
        return existing
    }
}

/// The pill behind a tab and its host fill.
struct TabItemFill: View {
    let isSelected: Bool
    let isHovered: Bool
    let appearance: BonsplitConfiguration.Appearance
    let saturation: Double
    let hostBadge: TabHostBadge?

    var body: some View {
        background
            .saturation(saturation)
            .overlay { hostTint }
    }

    @ViewBuilder
    private var background: some View {
        let pill = RoundedRectangle(cornerRadius: BonsplitCardMetrics.tabPillCornerRadius, style: .continuous)
        Group {
            if isSelected {
                pill.fill(TabBarColors.activeTabBackground(for: appearance))
            } else if TabItemStyling.shouldShowHoverBackground(isHovered: isHovered, isSelected: isSelected) {
                pill.fill(TabBarColors.hoveredTabBackground(for: appearance))
            } else {
                Color.clear
            }
        }
        .frame(height: BonsplitCardMetrics.tabPillHeight)
    }

    /// Kept out of the tab bar's saturation: an unfocused pane draws its tabs
    /// in grayscale, and the host fill is what tells its remote tabs apart.
    @ViewBuilder
    private var hostTint: some View {
        if let hostBadge,
           let opacity = TabHostBadgeStyle.tabTintOpacity(badge: hostBadge, isSelected: isSelected) {
            RoundedRectangle(cornerRadius: BonsplitCardMetrics.tabPillCornerRadius, style: .continuous)
                .fill(Color(.sRGB, red: hostBadge.red, green: hostBadge.green, blue: hostBadge.blue, opacity: opacity))
                .frame(height: BonsplitCardMetrics.tabPillHeight)
        }
    }
}

/// Individual tab view with icon, title, close button, and dirty indicator
struct TabItemView: View {
    let tab: TabItem
    let isSelected: Bool
    let showsZoomIndicator: Bool
    let appearance: BonsplitConfiguration.Appearance
    let saturation: Double
    var titleEmphasis: TabTitleEmphasis = .none
    let controlShortcutDigit: Int?
    let showsControlShortcutHint: Bool
    let shortcutModifierSymbol: String
    let contextMenuState: TabContextMenuState
    let onSelect: () -> Void
    let onClose: () -> Void
    let onZoomToggle: () -> Void
    let onContextAction: (TabContextAction) -> Void

    @State private var isHovered = false
    @State private var isCloseHovered = false
    @State private var isZoomHovered = false
    @State private var showGlobeFallback = true
    @State private var globeFallbackWorkItem: DispatchWorkItem?
    @State private var lastIsLoadingObserved = false
    @State private var lastLoadingStoppedAt: Date?
    @State private var renderedFaviconData: Data?
    @State private var renderedFaviconImage: NSImage?
    @AppStorage(TabControlShortcutHintDebugSettings.xKey) private var controlShortcutHintXOffset = TabControlShortcutHintDebugSettings.defaultX
    @AppStorage(TabControlShortcutHintDebugSettings.yKey) private var controlShortcutHintYOffset = TabControlShortcutHintDebugSettings.defaultY
    @AppStorage(TabControlShortcutHintDebugSettings.alwaysShowKey) private var alwaysShowShortcutHints = TabControlShortcutHintDebugSettings.defaultAlwaysShow

    var body: some View {
        HStack(spacing: 0) {
            // Icon + title block uses the standard spacing, but keep the close affordance tight.
            HStack(spacing: TabBarMetrics.contentSpacing) {
                let iconSlotSize = TabBarMetrics.iconSize
                let iconTint = isSelected
                    ? TabBarColors.activeText(for: appearance)
                    : TabBarColors.inactiveText(for: appearance)
                let faviconImage = TabItemStyling.displayedFaviconImage(
                    cachedImage: renderedFaviconImage,
                    cachedData: renderedFaviconData,
                    currentData: tab.iconImageData
                )

                Group {
                    if tab.isLoading {
                        // Slightly smaller than the icon slot so it reads cleaner at tab scale.
                        TabLoadingSpinner(size: iconSlotSize * 0.86, color: iconTint)
                    } else if let image = faviconImage {
                        FaviconIconView(image: image)
                            .frame(width: iconSlotSize, height: iconSlotSize, alignment: .center)
                            .clipped()
                    } else if let iconName = tab.icon {
                        if iconName == "globe", !showGlobeFallback {
                            // Avoid a distracting "globe -> favicon" flash: show a neutral placeholder
                            // briefly while the favicon fetch finishes. If no favicon arrives, we
                            // reveal the globe after a short delay.
                            RoundedRectangle(cornerRadius: 3)
                                .stroke(iconTint.opacity(0.25), lineWidth: 1)
                        } else {
                            Image(systemName: iconName)
                                .font(.system(size: glyphSize(for: iconName)))
                                .foregroundStyle(iconTint)
                        }
                    }
                }
                // Keep downloaded favicon bitmaps in full color even for inactive tab bars.
                .saturation(TabItemStyling.iconSaturation(hasRasterIcon: faviconImage != nil, tabSaturation: saturation))
                .transaction { tx in
                    // Prevent incidental parent animations from briefly fading icon content.
                    tx.animation = nil
                }
                .frame(width: iconSlotSize, height: iconSlotSize, alignment: .center)
                .onAppear {
                    updateRenderedFaviconImage(tab.iconImageData)
                    updateGlobeFallback()
                }
                .onDisappear {
                    globeFallbackWorkItem?.cancel()
                    globeFallbackWorkItem = nil
                }
                .onChange(of: tab.isLoading) { _ in updateGlobeFallback() }
                // The new value comes from the argument: inside this closure
                // `tab` can still be the value from before the change, and
                // caching that left a cleared logo on the tab for good.
                .onChange(of: tab.iconImageData) { newData in
                    updateRenderedFaviconImage(newData)
                    updateGlobeFallback()
                }
                .onChange(of: tab.icon) { _ in updateGlobeFallback() }

                titleAndHostBadge

                if showsZoomIndicator {
                    Button {
                        onZoomToggle()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: max(8, TabBarMetrics.titleFontSize - 2), weight: .semibold))
                            .foregroundStyle(
                                isZoomHovered
                                    ? TabBarColors.activeText(for: appearance)
                                    : TabBarColors.inactiveText(for: appearance)
                            )
                            .frame(width: TabBarMetrics.closeButtonSize, height: TabBarMetrics.closeButtonSize)
                            .background(
                                Circle()
                                    .fill(
                                        isZoomHovered
                                            ? TabBarColors.hoveredTabBackground(for: appearance)
                                            : .clear
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        isZoomHovered = hovering
                    }
                    .saturation(saturation)
                    .accessibilityLabel("Exit zoom")
                }
            }

            Spacer(minLength: 0)

            // Close button / dirty indicator / shortcut hint share the same trailing slot.
            trailingAccessory
        }
        .padding(.horizontal, TabBarMetrics.tabHorizontalPadding)
        .frame(
            minWidth: TabBarMetrics.tabMinWidth,
            maxWidth: TabBarMetrics.tabMaxWidth,
            minHeight: TabBarMetrics.tabHeight,
            maxHeight: TabBarMetrics.tabHeight
        )
        .background(
            TabItemFill(
                isSelected: isSelected,
                isHovered: isHovered,
                appearance: appearance,
                saturation: saturation,
                hostBadge: tab.hostBadge
            )
        )
        .animation(.easeInOut(duration: 0.14), value: showsShortcutHint)
        .contentShape(Rectangle())
        // Middle click to close (macOS convention).
        // Uses an AppKit event monitor so it doesn't interfere with left click selection or drag/reorder.
        .background(MiddleClickMonitorView(onMiddleClick: {
            guard !tab.isPinned else { return }
            onClose()
        }))
        .onTapGesture {
            onSelect()
        }
        .onHover { hovering in
            // Keep icon rendering stable while hovering; only accessory/background elements animate.
            isHovered = hovering
        }
        .contextMenu {
            contextMenuContent
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(tab.title)
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private func glyphSize(for iconName: String) -> CGFloat {
        // `terminal.fill` reads visually heavier than most symbols at the same point size.
        // Hardcode sizes to avoid cross-glyph layout shifts.
        if iconName == "terminal.fill" || iconName == "terminal" || iconName == "globe" {
            return max(10, TabBarMetrics.iconSize - 2.5)
        }
        return TabBarMetrics.iconSize
    }

    private var shortcutHintLabel: String? {
        guard let controlShortcutDigit else { return nil }
        return "\(shortcutModifierSymbol)\(controlShortcutDigit)"
    }

    private var showsShortcutHint: Bool {
        (showsControlShortcutHint || alwaysShowShortcutHints) && shortcutHintLabel != nil
    }

    private var shortcutHintSlotWidth: CGFloat {
        guard let label = shortcutHintLabel else {
            return TabBarMetrics.closeButtonSize
        }
        let positiveDebugInset = max(0, CGFloat(TabControlShortcutHintDebugSettings.clamped(controlShortcutHintXOffset))) + 2
        return max(TabBarMetrics.closeButtonSize, shortcutHintWidth(for: label) + positiveDebugInset)
    }

    /// Width of a shortcut hint, measured once per distinct label.
    ///
    /// Both inputs are fixed: the label is `"\(modifier)\(digit)"` and the font
    /// derives from `TabBarMetrics.titleFontSize`, a `static let`. Nothing here
    /// varies with window or tab width — the `max(closeButtonSize, …)` at the
    /// call site is a floor, not a response to available space. So the whole
    /// input space is a handful of strings ("⌃1"…"⌃9"), and measuring them
    /// again on every body evaluation is work whose answer cannot have changed.
    ///
    /// It showed up as roughly half of `TabItemView.body`'s samples in a
    /// profile: `NSFont` construction plus `NSString.size(withAttributes:)`,
    /// per tab, per evaluation. Caching keeps the same contract the rest of
    /// this view follows — layout values are read at draw time, not computed
    /// there.
    private func shortcutHintWidth(for label: String) -> CGFloat {
        if let cached = Self.shortcutHintWidths[label] { return cached }
        let font = NSFont.systemFont(ofSize: max(8, TabBarMetrics.titleFontSize - 2), weight: .semibold)
        let textWidth = (label as NSString).size(withAttributes: [.font: font]).width
        let width = ceil(textWidth) + 8
        Self.shortcutHintWidths[label] = width
        return width
    }

    /// Keyed by label alone, because the font is a compile-time constant (see
    /// above). Bounded by the number of shortcut labels that exist, so it needs
    /// no eviction. Main-actor isolated: every read happens during body
    /// evaluation.
    @MainActor private static var shortcutHintWidths: [String: CGFloat] = [:]

    @ViewBuilder
    private var trailingAccessory: some View {
        ZStack(alignment: .center) {
            if let shortcutHintLabel {
                Text(shortcutHintLabel)
                    .font(.system(size: max(8, TabBarMetrics.titleFontSize - 2), weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(
                        isSelected
                            ? TabBarColors.activeText(for: appearance)
                            : TabBarColors.inactiveText(for: appearance)
                    )
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        Capsule(style: .continuous)
                            .fill(.regularMaterial)
                            .overlay(
                                Capsule(style: .continuous)
                                    .stroke(Color.white.opacity(0.30), lineWidth: 0.8)
                            )
                            .shadow(color: Color.black.opacity(0.22), radius: 2, x: 0, y: 1)
                    )
                    .offset(
                        x: TabControlShortcutHintDebugSettings.clamped(controlShortcutHintXOffset),
                        y: TabControlShortcutHintDebugSettings.clamped(controlShortcutHintYOffset)
                    )
                    .opacity(showsShortcutHint ? 1 : 0)
                    .allowsHitTesting(false)
            }

            closeOrDirtyIndicator
                .opacity(showsShortcutHint ? 0 : 1)
                .allowsHitTesting(!showsShortcutHint)
        }
        .frame(width: shortcutHintSlotWidth, height: TabBarMetrics.closeButtonSize, alignment: .center)
        .animation(.easeInOut(duration: 0.14), value: showsShortcutHint)
    }

    private func updateGlobeFallback() {
        // Track load transitions so we can avoid an "empty placeholder -> globe" flash on brand-new tabs.
        if lastIsLoadingObserved && !tab.isLoading {
            lastLoadingStoppedAt = Date()
        }
        lastIsLoadingObserved = tab.isLoading

        globeFallbackWorkItem?.cancel()
        globeFallbackWorkItem = nil

        // Only delay the globe fallback right after a navigation completes, when a favicon is likely to
        // arrive soon. Otherwise (e.g. a brand-new tab), show the globe immediately.
        let recentlyStoppedLoading: Bool = {
            guard let t = lastLoadingStoppedAt else { return false }
            return Date().timeIntervalSince(t) < 1.5
        }()
        let shouldDelayGlobe = (tab.icon == "globe") && (tab.iconImageData == nil) && !tab.isLoading && recentlyStoppedLoading
        if !shouldDelayGlobe {
            showGlobeFallback = true
            return
        }

        showGlobeFallback = false
        let work = DispatchWorkItem {
            showGlobeFallback = true
        }
        globeFallbackWorkItem = work
        // Give favicon fetches a little longer before showing the globe fallback to reduce brief flashes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.90, execute: work)
    }

    private func updateRenderedFaviconImage(_ data: Data?) {
        guard renderedFaviconData != data ||
                (renderedFaviconImage == nil && data != nil) else { return }
        renderedFaviconData = data
        renderedFaviconImage = TabItemStyling.resolvedFaviconImage(
            existing: renderedFaviconImage,
            incomingData: data
        )
    }

    @ViewBuilder
    private var titleText: some View {
        switch titleEmphasis {
        case .none:
            titleLabel(weight: .regular)
                .foregroundStyle(titleColor)
                .saturation(saturation)
        case .reserved, .emphasized:
            ZStack(alignment: .leading) {
                titleLabel(weight: .semibold)
                    .hidden()
                titleLabel(weight: titleEmphasis == .emphasized ? .semibold : .regular)
                    .foregroundStyle(titleColor)
            }
            .saturation(saturation)
        }
    }

    private func titleLabel(weight: Font.Weight) -> some View {
        Text(tab.title)
            .font(.system(size: TabBarMetrics.titleFontSize, weight: weight))
            .lineLimit(1)
    }

    private var titleColor: Color {
        if titleEmphasis == .emphasized {
            return TabBarColors.emphasizedText(for: appearance)
        }
        return isSelected
            ? TabBarColors.activeText(for: appearance)
            : TabBarColors.inactiveText(for: appearance)
    }

    /// The title, then the host chip. When the two do not fit, the chip drops
    /// its name before the title is cut, so the tab keeps saying it is remote.
    @ViewBuilder
    private var titleAndHostBadge: some View {
        if let badge = tab.hostBadge {
            if TabHostBadgeStyle.showsLabel(title: tab.title, badgeLabel: badge.label) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: TabBarMetrics.contentSpacing) {
                        titleText.fixedSize(horizontal: true, vertical: false)
                        hostBadgeView(badge, showsLabel: true)
                    }
                    HStack(spacing: TabBarMetrics.contentSpacing) {
                        titleText
                        hostBadgeView(badge, showsLabel: false)
                    }
                }
            } else {
                HStack(spacing: TabBarMetrics.contentSpacing) {
                    titleText
                    hostBadgeView(badge, showsLabel: false)
                }
            }
        } else {
            titleText
        }
    }

    private func hostBadgeView(_ badge: TabHostBadge, showsLabel: Bool) -> some View {
        let color = Color(.sRGB, red: badge.red, green: badge.green, blue: badge.blue, opacity: 1)
        let isLight = BonsplitCardPalette.cardBackground(for: appearance).isBonsplitLightColor
        let text = badge.labelRGB(onLightBackground: isLight)
        let labelColor = Color(.sRGB, red: text.red, green: text.green, blue: text.blue, opacity: 1)
        return HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: TabHostBadgeStyle.dotSize, height: TabHostBadgeStyle.dotSize)
            if showsLabel {
                Text(badge.label)
                    .font(.system(size: TabHostBadgeStyle.labelFontSize, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(labelColor)
            }
        }
        .padding(.horizontal, showsLabel ? 6 : 4)
        .frame(height: TabHostBadgeStyle.height)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(color.opacity(TabHostBadgeStyle.backgroundOpacity))
        )
        .fixedSize()
        // Not desaturated with an inactive pane: which machine a tab runs on
        // matters most when it is not the one being typed into.
        .safeHelp(badge.label)
    }

    private var accessibilityValue: String {
        var parts: [String] = []
        if let badge = tab.hostBadge { parts.append("On \(badge.label)") }
        if tab.isLoading { parts.append("Loading") }
        if tab.isPinned { parts.append("Pinned") }
        if tab.showsNotificationBadge { parts.append("Unread") }
        if tab.isDirty { parts.append("Modified") }
        if showsZoomIndicator { parts.append("Zoomed") }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private var contextMenuContent: some View {
        contextButton("Rename Tab…", action: .rename)

        if contextMenuState.hasCustomTitle {
            contextButton("Remove Custom Tab Name", action: .clearName)
        }

        Divider()

        contextButton("Close Tabs to Left", action: .closeToLeft)
            .disabled(!contextMenuState.canCloseToLeft)

        contextButton("Close Tabs to Right", action: .closeToRight)
            .disabled(!contextMenuState.canCloseToRight)

        contextButton("Close Other Tabs", action: .closeOthers)
            .disabled(!contextMenuState.canCloseOthers)

        contextButton("Move Tab…", action: .move)

        if contextMenuState.isTerminal {
            localizedContextButton(
                "command.moveTabToLeftPane.title",
                defaultValue: "Move to Left Pane",
                action: .moveToLeftPane
            )
                .disabled(!contextMenuState.canMoveToLeftPane)

            localizedContextButton(
                "command.moveTabToRightPane.title",
                defaultValue: "Move to Right Pane",
                action: .moveToRightPane
            )
                .disabled(!contextMenuState.canMoveToRightPane)
        }

        Divider()

        contextButton("New Terminal Tab to Right", action: .newTerminalToRight)

        contextButton("New Browser Tab to Right", action: .newBrowserToRight)

        if contextMenuState.isBrowser {
            Divider()

            contextButton("Reload Tab", action: .reload)

            contextButton("Duplicate Tab", action: .duplicate)
        }

        Divider()

        if contextMenuState.hasSplits {
            contextButton(
                contextMenuState.isZoomed ? "Exit Zoom" : "Zoom Pane",
                action: .toggleZoom
            )
        }

        contextButton(
            contextMenuState.isPinned ? "Unpin Tab" : "Pin Tab",
            action: .togglePin
        )

        if contextMenuState.isUnread {
            contextButton("Mark Tab as Read", action: .markAsRead)
                .disabled(!contextMenuState.canMarkAsRead)
        } else {
            contextButton("Mark Tab as Unread", action: .markAsUnread)
                .disabled(!contextMenuState.canMarkAsUnread)
        }
    }

    @ViewBuilder
    private func contextButton(_ title: String, action: TabContextAction) -> some View {
        if let shortcut = contextMenuState.shortcuts[action] {
            Button(title) {
                onContextAction(action)
            }
            .keyboardShortcut(shortcut)
        } else {
            Button(title) {
                onContextAction(action)
            }
        }
    }

    @ViewBuilder
    private func localizedContextButton(
        _ titleKey: String,
        defaultValue: String,
        action: TabContextAction
    ) -> some View {
        contextButton(
            Bundle.module.localizedString(forKey: titleKey, value: defaultValue, table: nil),
            action: action
        )
    }

    // MARK: - Close Button / Dirty Indicator

    @ViewBuilder
    private var closeOrDirtyIndicator: some View {
        ZStack {
            // Dirty indicator (shown when dirty and not hovering, hidden for selected tab)
            if (!isSelected && !isHovered && !isCloseHovered) && (tab.isDirty || tab.showsNotificationBadge) {
                HStack(spacing: 2) {
                    if tab.showsNotificationBadge {
                        Circle()
                            .fill(TabBarColors.notificationBadge(for: appearance))
                            .frame(width: TabBarMetrics.notificationBadgeSize, height: TabBarMetrics.notificationBadgeSize)
                    }
                    if tab.isDirty {
                        Circle()
                            .fill(TabBarColors.dirtyIndicator(for: appearance))
                            .frame(width: TabBarMetrics.dirtyIndicatorSize, height: TabBarMetrics.dirtyIndicatorSize)
                            .saturation(saturation)
                    }
                }
            }

            if tab.isPinned {
                if isSelected || isHovered || isCloseHovered || (!tab.isDirty && !tab.showsNotificationBadge) {
                    Image(systemName: "pin.fill")
                        .font(.system(size: TabBarMetrics.closeIconSize, weight: .semibold))
                        .foregroundStyle(TabBarColors.inactiveText(for: appearance))
                        .frame(width: TabBarMetrics.closeButtonSize, height: TabBarMetrics.closeButtonSize)
                        .saturation(saturation)
                }
            } else if isSelected || isHovered || isCloseHovered {
                // Close button (always visible on active tab, shown on hover for others)
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: TabBarMetrics.closeIconSize, weight: .semibold))
                        .foregroundStyle(
                            isCloseHovered
                                ? TabBarColors.activeText(for: appearance)
                                : TabBarColors.inactiveText(for: appearance)
                        )
                        .frame(width: TabBarMetrics.closeButtonSize, height: TabBarMetrics.closeButtonSize)
                        .background(
                            Circle()
                                .fill(
                                    isCloseHovered
                                        ? TabBarColors.hoveredTabBackground(for: appearance)
                                        : .clear
                                )
                        )
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isCloseHovered = hovering
                }
                .saturation(saturation)
            }
        }
        .frame(width: TabBarMetrics.closeButtonSize, height: TabBarMetrics.closeButtonSize)
        .animation(.easeInOut(duration: TabBarMetrics.hoverDuration), value: isHovered)
        .animation(.easeInOut(duration: TabBarMetrics.hoverDuration), value: isCloseHovered)
    }
}

private struct TabLoadingSpinner: View {
    let size: CGFloat
    let color: Color

    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            // 0.9s per revolution feels a bit snappier at tab-icon scale.
            let angle = (t.truncatingRemainder(dividingBy: 0.9) / 0.9) * 360.0

            ZStack {
                Circle()
                    .stroke(color.opacity(0.20), lineWidth: ringWidth)
                Circle()
                    .trim(from: 0.0, to: 0.28)
                    .stroke(color, style: StrokeStyle(lineWidth: ringWidth, lineCap: .round))
                    .rotationEffect(.degrees(angle))
            }
            .frame(width: size, height: size)
        }
    }

    private var ringWidth: CGFloat {
        max(1.6, size * 0.14)
    }
}

private struct FaviconIconView: NSViewRepresentable {
    let image: NSImage

    final class ContainerView: NSView {
        let imageView = NSImageView(frame: .zero)

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = true
            imageView.imageScaling = .scaleProportionallyDown
            imageView.imageAlignment = .alignCenter
            imageView.animates = false
            imageView.contentTintColor = nil
            imageView.autoresizingMask = [.width, .height]
            addSubview(imageView)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var intrinsicContentSize: NSSize {
            .zero
        }

        override func layout() {
            super.layout()
            imageView.frame = bounds.integral
        }
    }

    func makeNSView(context: Context) -> ContainerView {
        ContainerView(frame: .zero)
    }

    func updateNSView(_ nsView: ContainerView, context: Context) {
        image.isTemplate = false
        if nsView.imageView.image !== image {
            nsView.imageView.image = image
        }
        nsView.imageView.contentTintColor = nil
    }
}

private struct MiddleClickMonitorView: NSViewRepresentable {
    let onMiddleClick: () -> Void

    final class Coordinator {
        var onMiddleClick: (() -> Void)?
        weak var view: NSView?
        var monitor: Any?

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor

        context.coordinator.view = view
        context.coordinator.onMiddleClick = onMiddleClick

        // Monitor only middle clicks so we don't break drag/reorder or normal selection.
        let coordinator = context.coordinator
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: [.otherMouseUp]) { [weak coordinator] event in
            guard event.buttonNumber == 2 else { return event }
            guard let coordinator, let v = coordinator.view, let w = v.window else { return event }
            guard event.window === w else { return event }

            let p = v.convert(event.locationInWindow, from: nil)
            guard v.bounds.contains(p) else { return event }

            coordinator.onMiddleClick?()
            return nil // swallow so it doesn't also select the tab
        }

        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.view = nsView
        context.coordinator.onMiddleClick = onMiddleClick
    }
}
