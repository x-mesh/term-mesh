import SwiftUI

/// The rows the theme list shows. `""` is the row that clears the theme; it is listed only while the
/// query is empty and the brightness filter does not exclude the built-in palette it previews.
enum TerminalThemePickerRows {
    enum Brightness: String, CaseIterable, Identifiable {
        case all
        case dark
        case light
        var id: String { rawValue }
    }

    /// Orders that come from data the app has: the bundle carries no popularity or download counts.
    enum Sort: String, CaseIterable, Identifiable {
        case name
        case readability
        case brightness
        case recent
        var id: String { rawValue }
    }

    static let sortKey = "terminalThemeSort"
    static let recentKey = "terminalThemeRecentlyApplied"
    static let recentLimit = 20

    /// The recent list after `name` is applied: newest first, without duplicates, at most `recentLimit`.
    static func recordingRecent(_ name: String, in recent: [String]) -> [String] {
        guard !name.isEmpty else { return recent }
        return Array(([name] + recent.filter { $0 != name }).prefix(recentLimit))
    }

    /// The row Enter and the preview act on: the selection while the list shows it, else the first row,
    /// so a search never leaves Enter pointing at a theme the list hides.
    static func visibleSelection(_ selection: String?, in rows: [String]) -> String? {
        if let selection, rows.contains(selection) { return selection }
        return rows.first
    }

    /// A name with a pair separator stays listed while a slot holds it, but writing it anywhere would
    /// store a value Ghostty cannot read as one theme.
    static func canApply(_ name: String) -> Bool {
        name.isEmpty || TerminalThemeCatalog.isAssignable(name)
    }

    /// The theme a slot really uses: an empty slot takes the other slot's theme, the way
    /// `TerminalSettingsOverride.themeLine` writes it.
    static func effectiveTheme(_ value: String, companion: String) -> String {
        value.isEmpty ? companion : value
    }

    /// `pinned` lists assigned themes; one that is missing from `entries` still gets a row so
    /// the list never hides the current value.
    static func rows(
        entries: [TerminalThemeCatalog.Entry],
        query: String,
        brightness: Brightness,
        hideHardToRead: Bool,
        sample: TerminalThemeSample,
        defaultIsLight: Bool,
        pinned: [String] = [],
        sort: Sort = .name,
        recent: [String] = []
    ) -> [String] {
        let matching = entries.filter { entry in
            switch brightness {
            case .all: break
            case .dark: if entry.colors.isLight { return false }
            case .light: if !entry.colors.isLight { return false }
            }
            return !hideHardToRead || entry.colors.hardToReadCount(for: sample) == 0
        }
        let names = FontFamilySearch.filtered(sorted(matching, by: sort, sample: sample, recent: recent).map(\.name), query: query)
        let isSearching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let showsDefault = !isSearching && (brightness == .all || (brightness == .light) == defaultIsLight)
        let known = Set(entries.map(\.name))
        var missing: [String] = []
        for name in pinned where !name.isEmpty && !known.contains(name) && !missing.contains(name) {
            missing.append(name)
        }
        return (showsDefault ? [""] : []) + FontFamilySearch.filtered(missing, query: query) + names
    }

    /// `entries` arrive in name order, and every other order falls back to it on ties.
    private static func sorted(
        _ entries: [TerminalThemeCatalog.Entry],
        by sort: Sort,
        sample: TerminalThemeSample,
        recent: [String]
    ) -> [TerminalThemeCatalog.Entry] {
        func stable(_ key: (TerminalThemeCatalog.Entry) -> Double) -> [TerminalThemeCatalog.Entry] {
            let keys: [Double] = entries.map(key)
            let order: [Int] = entries.indices.sorted { lhs, rhs in
                keys[lhs] != keys[rhs] ? keys[lhs] < keys[rhs] : lhs < rhs
            }
            return order.map { entries[$0] }
        }
        switch sort {
        case .name:
            return entries
        case .readability:
            // The weakest colour decides how readable a theme is, so the best of those comes first.
            return stable { -($0.colors.contrastChecks(for: sample).first?.ratio ?? 0) }
        case .brightness:
            return stable { $0.colors.background.perceivedBrightness }
        case .recent:
            let rank = Dictionary(recent.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
            return stable { Double(rank[$0.name] ?? recent.count) }
        }
    }
}

/// The Terminal Themes settings page. Choosing a family sets the light and the dark slot together;
/// a slot's Change button lists only themes of that slot's brightness, so a light theme never ends
/// up in the dark slot.
struct TerminalThemeSettingsPage: View {
    enum Slot: String, Identifiable {
        case light
        case dark
        var id: String { rawValue }

        var brightness: TerminalThemePickerRows.Brightness {
            self == .light ? .light : .dark
        }
    }

    enum PreviewMode: String, CaseIterable, Identifiable {
        case terminal
        case workspace
        var id: String { rawValue }
    }

    struct PickerRow: Identifiable {
        enum Kind {
            case family(TerminalThemeFamily)
            case theme(String, Slot)
        }

        let kind: Kind

        var id: String {
            switch kind {
            case .family(let family): return Self.familyID(family.name)
            case .theme(let name, _): return name
            }
        }

        /// An assignable theme name never contains a colon, so this id cannot match a theme row.
        static func familyID(_ name: String) -> String {
            "family:\(name)"
        }
    }

    @AppStorage(TerminalSettingsOverride.themeLightKey) private var lightTheme = ""
    @AppStorage(TerminalSettingsOverride.themeDarkKey) private var darkTheme = ""
    @AppStorage(TerminalThemePickerRows.sortKey) private var sortRaw = TerminalThemePickerRows.Sort.name.rawValue
    /// Newline-separated: theme file names never contain a newline.
    @AppStorage(TerminalThemePickerRows.recentKey) private var recentRaw = ""
    @ObservedObject private var catalog = TerminalThemeCatalog.shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var picking: Slot?
    @State private var highlight: String?
    @State private var query = ""
    @State private var hideHardToRead = false
    @State private var sample: TerminalThemeSample = .shell
    @State private var previewMode: PreviewMode = .terminal
    @FocusState private var listFocused: Bool

    private var sort: TerminalThemePickerRows.Sort {
        TerminalThemePickerRows.Sort(rawValue: sortRaw) ?? .name
    }

    private var recent: [String] {
        recentRaw.split(separator: "\n").map(String.init)
    }

    private var slotInUse: Slot { colorScheme == .dark ? .dark : .light }

    private var slotOrder: [Slot] { slotInUse == .dark ? [.dark, .light] : [.light, .dark] }

    private var focusedSlot: Slot { picking ?? slotInUse }

    var body: some View {
        HStack(spacing: 0) {
            themeList
                .frame(width: 230)
            Divider()
            detail
        }
        .onAppear {
            catalog.loadIfNeeded()
        }
    }

    // MARK: Rows

    private var familyRows: [PickerRow] {
        catalog.families
            .filter { family in
                !FontFamilySearch.filtered([family.name] + family.lights + family.darks, query: query).isEmpty
                    && (!hideHardToRead || (isReadable(family.light) && isReadable(family.dark)))
            }
            .map { PickerRow(kind: .family($0)) }
    }

    private var soloRows: [PickerRow] {
        let paired = Set(catalog.families.flatMap { $0.lights + $0.darks })
        let entries = catalog.entries.filter { !paired.contains($0.name) }
        let lightNames = Set(entries.filter(\.colors.isLight).map(\.name))
        return TerminalThemePickerRows.rows(
            entries: entries,
            query: query,
            brightness: .all,
            hideHardToRead: hideHardToRead,
            sample: sample,
            defaultIsLight: true,
            sort: sort,
            recent: recent
        )
        .filter { !$0.isEmpty }
        .map { PickerRow(kind: .theme($0, lightNames.contains($0) ? .light : .dark)) }
    }

    private func modeRows(_ slot: Slot) -> [PickerRow] {
        TerminalThemePickerRows.rows(
            entries: catalog.entries,
            query: query,
            brightness: slot.brightness,
            hideHardToRead: hideHardToRead,
            sample: sample,
            defaultIsLight: slot == .light,
            pinned: [slotValue(slot)],
            sort: sort,
            recent: recent
        )
        .map { PickerRow(kind: .theme($0, slot)) }
    }

    private var listRows: [PickerRow] {
        if let picking {
            return modeRows(picking)
        }
        return familyRows + soloRows
    }

    private var highlightedRow: PickerRow? {
        guard let highlight else { return nil }
        return listRows.first { $0.id == highlight }
    }

    private var appliedFamilyName: String? {
        catalog.family(containingLight: lightTheme, dark: darkTheme)?.name
    }

    private func isReadable(_ name: String) -> Bool {
        (catalog.entry(named: name)?.colors.hardToReadCount(for: sample) ?? 0) == 0
    }

    // MARK: List

    private var themeList: some View {
        let pairs = picking == nil ? familyRows : []
        let solos = picking == nil ? soloRows : []
        let modeList = picking.map(modeRows) ?? []
        let isEmpty = picking == nil ? pairs.isEmpty && solos.isEmpty : modeList.isEmpty
        return ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                if let picking {
                    pickerHeader(picking)
                }
                TextField(searchPrompt, text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onKeyPress(.downArrow) { move(by: 1, proxy: proxy) }
                    .onKeyPress(.upArrow) { move(by: -1, proxy: proxy) }
                    .onSubmit { applyHighlight() }
                Toggle("Hide themes with hard-to-read colors", isOn: $hideHardToRead)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if picking != nil {
                            ForEach(modeList) { row in
                                rowView(row).id(row.id)
                            }
                        } else {
                            if !pairs.isEmpty {
                                sectionHeader(Text("Light and Dark Pairs"), count: pairs.count)
                                ForEach(pairs) { row in
                                    rowView(row).id(row.id)
                                }
                            }
                            if !solos.isEmpty {
                                sectionHeader(Text("Light or Dark Only"), count: solos.count)
                                ForEach(solos) { row in
                                    rowView(row).id(row.id)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .overlay {
                    if !catalog.isLoaded {
                        ProgressView().controlSize(.small)
                    } else if isEmpty {
                        Text("No matching themes")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                .focusable()
                .focused($listFocused)
                .focusEffectDisabled()
                .onKeyPress(.downArrow) { move(by: 1, proxy: proxy) }
                .onKeyPress(.upArrow) { move(by: -1, proxy: proxy) }
                .onKeyPress(.return) {
                    applyHighlight()
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard picking != nil else { return .ignored }
                    setPicking(nil)
                    return .handled
                }
                .onAppear {
                    scrollToApplied(proxy)
                }
                .onChange(of: catalog.isLoaded) { _, _ in
                    scrollToApplied(proxy)
                }
                .onChange(of: picking) { _, _ in
                    scrollToApplied(proxy)
                }
                HStack(spacing: 6) {
                    if picking != nil {
                        Text("\(modeList.filter { !$0.id.isEmpty }.count) themes")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Picker("Sort", selection: $sortRaw) {
                        Text("By Name").tag(TerminalThemePickerRows.Sort.name.rawValue)
                        Text("Most Readable").tag(TerminalThemePickerRows.Sort.readability.rawValue)
                        Text("Darkest First").tag(TerminalThemePickerRows.Sort.brightness.rawValue)
                        Text("Recently Used").tag(TerminalThemePickerRows.Sort.recent.rawValue)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .fixedSize()
                    .help(Text("Sort"))
                }
            }
            .padding(.trailing, 12)
            .padding(.bottom, 4)
        }
    }

    private var searchPrompt: LocalizedStringKey {
        switch picking {
        case .light: return "Search light themes"
        case .dark: return "Search dark themes"
        case nil: return "Search themes"
        }
    }

    private func pickerHeader(_ slot: Slot) -> some View {
        HStack(spacing: 6) {
            Image(systemName: slotSymbol(slot))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(slot == .light ? LocalizedStringKey("Choose a Light Theme") : LocalizedStringKey("Choose a Dark Theme"))
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: 4)
            Button("Back to Pairs") {
                setPicking(nil)
            }
            .buttonStyle(.link)
            .font(.system(size: 11))
        }
    }

    private func sectionHeader(_ title: Text, count: Int) -> some View {
        HStack(spacing: 4) {
            title
            Text(verbatim: "\(count)")
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }

    private func move(by delta: Int, proxy: ScrollViewProxy) -> KeyPress.Result {
        let ids = listRows.map(\.id)
        guard let next = FontFamilySearch.moved(from: highlight ?? appliedRowID, by: delta, in: ids) else { return .ignored }
        highlight = next
        proxy.scrollTo(next, anchor: nil)
        return .handled
    }

    /// The row that holds what is applied now, so the list opens on it and arrow keys start there.
    private var appliedRowID: String? {
        if let picking {
            return slotValue(picking)
        }
        if let appliedFamilyName {
            return PickerRow.familyID(appliedFamilyName)
        }
        return slotValue(slotInUse)
    }

    private func scrollToApplied(_ proxy: ScrollViewProxy) {
        guard let id = highlight ?? appliedRowID else { return }
        proxy.scrollTo(id, anchor: .center)
    }

    private func rowView(_ row: PickerRow) -> some View {
        let isHighlighted = row.id == highlight
        return Button {
            highlight = row.id
            listFocused = true
            apply(row)
        } label: {
            HStack(spacing: 8) {
                switch row.kind {
                case .family(let family):
                    HStack(spacing: 3) {
                        chip(family.light, in: .light)
                        chip(family.dark, in: .dark)
                    }
                    Text(verbatim: family.name)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if appliedFamilyName == family.name {
                        checkmark
                    }
                case .theme(let name, let slot):
                    chip(name, in: slot)
                    Text(displayName(name))
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    warningBadge(name, in: slot)
                    if picking == nil {
                        Text(slot == .light ? LocalizedStringKey("Light only") : LocalizedStringKey("Dark only"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    if slotValue(slot) == name {
                        checkmark
                    }
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(isHighlighted ? Color.accentColor.opacity(0.18) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func chip(_ name: String, in slot: Slot) -> some View {
        if let colors = colors(for: name, in: slot) {
            ThemeChip(colors: colors)
        }
    }

    @ViewBuilder
    private func warningBadge(_ name: String, in slot: Slot) -> some View {
        let warnings = colors(for: name, in: slot)?.hardToReadCount(for: sample) ?? 0
        if warnings > 0 {
            Text("⚠\(warnings)")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.orange)
                .accessibilityLabel(Text("\(warnings) hard-to-read colors"))
        }
    }

    private var checkmark: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.tint)
    }

    // MARK: Detail

    private var detail: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            HStack(spacing: 2) {
                ForEach(TerminalThemeSample.allCases) { item in
                    sampleTab(item)
                }
                Spacer()
            }
            ForEach(slotOrder) { slot in
                slotSection(slot, isPrimary: slot == slotOrder.first)
            }
            if let colors = colors(for: shownTheme(for: focusedSlot), in: focusedSlot) {
                ThemeContrastTable(colors: colors, sample: sample)
            }
        }
        .padding(.leading, 14)
        .padding(.bottom, 4)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: headerTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                Text(headerSubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Picker("", selection: $previewMode) {
                Text("Terminal").tag(PreviewMode.terminal)
                Text("Workspace").tag(PreviewMode.workspace)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
        }
    }

    private var shownFamilyName: String? {
        let light = shownTheme(for: .light)
        let dark = shownTheme(for: .dark)
        return catalog.family(
            containingLight: TerminalThemePickerRows.effectiveTheme(light, companion: dark),
            dark: TerminalThemePickerRows.effectiveTheme(dark, companion: light)
        )?.name
    }

    private var headerTitle: String {
        if let shownFamilyName {
            return shownFamilyName
        }
        if shownTheme(for: .light).isEmpty, shownTheme(for: .dark).isEmpty {
            return displayName("")
        }
        return String(localized: "Custom Pair")
    }

    private var headerSubtitle: LocalizedStringKey {
        if [Slot.light, .dark].contains(where: { shownTheme(for: $0) != slotValue($0) }) {
            return "Preview · Click or press Return to apply"
        }
        if shownFamilyName != nil {
            return "Applied as a pair"
        }
        if shownTheme(for: .light).isEmpty, shownTheme(for: .dark).isEmpty {
            return "Choose a pair, or change one side"
        }
        return "Light and dark chosen separately"
    }

    private func sampleTab(_ item: TerminalThemeSample) -> some View {
        let warnings = colors(for: shownTheme(for: focusedSlot), in: focusedSlot)?.hardToReadCount(for: item) ?? 0
        let isOn = item == sample
        return Button {
            sample = item
        } label: {
            HStack(spacing: 3) {
                Text(item.title)
                if warnings > 0 {
                    Text("⚠\(warnings)")
                        .foregroundStyle(.orange)
                }
            }
            .font(.system(size: 11, weight: isOn ? .semibold : .regular))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(isOn ? Color.primary.opacity(0.09) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func slotSection(_ slot: Slot, isPrimary: Bool) -> some View {
        let name = shownTheme(for: slot)
        let isPicking = picking == slot
        let isMarked = isPicking || (picking == nil && isPrimary)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: slotSymbol(slot))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(slot == .light ? LocalizedStringKey("Light") : LocalizedStringKey("Dark"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(displayName(name))
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if slot == slotInUse {
                    Text("In use")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                }
                Spacer(minLength: 4)
                Button(isPicking ? LocalizedStringKey("Done") : LocalizedStringKey("Change")) {
                    setPicking(isPicking ? nil : slot)
                }
                .controlSize(.small)
                .accessibilityLabel(Text(slot == .light ? LocalizedStringKey("Change Light Theme") : LocalizedStringKey("Change Dark Theme")))
            }
            preview(colors(for: name, in: slot), isPrimary: isPrimary)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(isMarked ? Color.accentColor.opacity(isPicking ? 0.6 : 1) : Color.primary.opacity(0.12), lineWidth: isMarked ? 2 : 1)
                )
        }
    }

    @ViewBuilder
    private func preview(_ colors: TerminalThemeColors?, isPrimary: Bool) -> some View {
        if let colors {
            if isPrimary, previewMode == .workspace {
                ThemeWorkspacePreview(colors: colors, sample: sample)
                    .frame(minHeight: 110, maxHeight: .infinity)
            } else if isPrimary {
                TerminalThemePreview(colors: colors, lines: sample.lines, fontSize: 12)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .frame(minHeight: 110, maxHeight: .infinity)
            } else {
                TerminalThemePreview(colors: colors, lines: Array(sample.lines.prefix(3)), fontSize: 11)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .frame(height: 70)
            }
        } else {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.05))
                .frame(minHeight: isPrimary ? 110 : 70, maxHeight: isPrimary ? .infinity : 70)
                .overlay {
                    if catalog.isLoaded {
                        Text("No preview for this theme")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
        }
    }

    // MARK: Model access

    private func slotValue(_ slot: Slot) -> String {
        slot == .light ? lightTheme : darkTheme
    }

    private func other(_ slot: Slot) -> Slot {
        slot == .light ? .dark : .light
    }

    private func slotSymbol(_ slot: Slot) -> String {
        slot == .light ? "sun.max" : "moon"
    }

    /// What a slot shows: the highlighted row's theme for that slot while one is highlighted.
    private func shownTheme(for slot: Slot) -> String {
        guard let row = highlightedRow else { return slotValue(slot) }
        switch row.kind {
        case .family(let family):
            return slot == .light ? family.light : family.dark
        case .theme(let name, let rowSlot):
            return rowSlot == slot ? name : slotValue(slot)
        }
    }

    private func setPicking(_ slot: Slot?) {
        picking = slot
        query = ""
        highlight = nil
    }

    private func applyHighlight() {
        guard let row = highlightedRow else { return }
        apply(row)
    }

    private func apply(_ row: PickerRow) {
        switch row.kind {
        case .family(let family):
            assign(family.light, to: .light)
            assign(family.dark, to: .dark)
        case .theme(let name, let slot):
            guard TerminalThemePickerRows.canApply(name) else { return }
            assign(name, to: slot)
        }
    }

    private func assign(_ name: String, to slot: Slot) {
        switch slot {
        case .light: lightTheme = name
        case .dark: darkTheme = name
        }
        recentRaw = TerminalThemePickerRows.recordingRecent(name, in: recent).joined(separator: "\n")
    }

    private func displayName(_ name: String) -> String {
        name.isEmpty ? String(localized: "Default (from config)") : name
    }

    /// The palette term-mesh writes for a slot when neither slot has a theme.
    private func defaultColors(for slot: Slot) -> TerminalThemeColors {
        let config = slot == .light ? TerminalThemeOverride.lightConfig : TerminalThemeOverride.darkConfig
        // Both built-in configs carry a full palette; `testTheDefaultPalettesParse` checks it.
        return TerminalThemeColors(contents: config)!
    }

    /// `""` previews what clearing the slot gives: the other slot's theme, or the built-in palette.
    private func colors(for name: String, in slot: Slot) -> TerminalThemeColors? {
        let resolved = TerminalThemePickerRows.effectiveTheme(name, companion: slotValue(other(slot)))
        if resolved.isEmpty {
            return defaultColors(for: slot)
        }
        return catalog.entry(named: resolved)?.colors
    }
}

extension TerminalThemeSample {
    var title: LocalizedStringKey {
        switch self {
        case .shell: return "Shell"
        case .diff: return "git diff"
        case .code: return "Code"
        case .claude: return "Claude"
        case .htop: return "htop"
        }
    }
}

/// A small swatch: the theme background with "Aa" in its foreground and a strip of palette colours.
private struct ThemeChip: View {
    let colors: TerminalThemeColors

    var body: some View {
        HStack(spacing: 0) {
            Text(verbatim: "Aa")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(colors.foreground.color)
                .frame(width: 22, height: 18)
            VStack(spacing: 0) {
                ForEach(1..<7, id: \.self) { index in
                    colors.palette[index].color
                }
            }
            .frame(width: 4, height: 18)
        }
        .background(colors.background.color)
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.primary.opacity(0.15)))
    }
}

/// Terminal output drawn in a theme's colours.
struct TerminalThemePreview: View {
    let colors: TerminalThemeColors
    let lines: [[ThemeSampleSpan]]
    let fontSize: CGFloat

    /// The lines sit in an overlay so their width never widens the preview: a terminal clips
    /// long lines instead of growing.
    var body: some View {
        colors.background.color
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        lineView(line)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(12)
            }
            .clipped()
    }

    @ViewBuilder
    private func lineView(_ line: [ThemeSampleSpan]) -> some View {
        if line.count == 1, case .inverse(let slot) = line[0].ink {
            text(line[0])
                .background(colors.palette[slot].color)
        } else if line.isEmpty {
            Text(verbatim: " ").font(font(bold: false))
        } else {
            line.reduce(Text(verbatim: "")) { $0 + text($1) }
        }
    }

    private func text(_ span: ThemeSampleSpan) -> Text {
        switch span.ink {
        case .text(let slot):
            return Text(verbatim: span.text).font(font(bold: span.bold)).foregroundColor(colors.color(for: slot).color)
        case .inverse:
            return Text(verbatim: span.text).font(font(bold: span.bold)).foregroundColor(colors.background.color)
        case .cursor:
            return Text(verbatim: "\u{2588}").font(font(bold: false)).foregroundColor(colors.cursor.color)
        }
    }

    private func font(bold: Bool) -> Font {
        .system(size: fontSize, weight: bold ? .bold : .regular, design: .monospaced)
    }
}

/// A miniature term-mesh window: the sidebar and tabs follow the app appearance, so a theme that
/// clashes with it shows here, and the unfocused pane is dimmed like `unfocused-split-opacity` does.
struct ThemeWorkspacePreview: View {
    let colors: TerminalThemeColors
    let sample: TerminalThemeSample

    /// term-mesh's default `unfocused-split-opacity` of 0.7 leaves a 30% background overlay.
    private let unfocusedOverlay = 0.3

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 132)
            VStack(spacing: 0) {
                HStack(spacing: 1) {
                    tab(sample.title, active: true)
                    tab(neighbour.title, active: false)
                }
                .frame(height: 22)
                HStack(spacing: 1) {
                    TerminalThemePreview(colors: colors, lines: sample.lines, fontSize: 10)
                    TerminalThemePreview(colors: colors, lines: neighbour.lines, fontSize: 10)
                        .overlay(colors.background.color.opacity(unfocusedOverlay))
                }
                .background(colors.background.color.opacity(0.6))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.12)))
    }

    private var neighbour: TerminalThemeSample {
        sample == .shell ? .claude : .shell
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            sidebarItem("term-mesh", detail: "develop", selected: true)
            sidebarItem("docs", detail: "main", selected: false)
            sidebarItem("server", detail: "ssh", selected: false)
            Spacer()
        }
        .padding(8)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func sidebarItem(_ title: String, detail: String, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: title).font(.system(size: 11, weight: .semibold))
            Text(verbatim: detail).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 5).fill(selected ? Color.accentColor.opacity(0.2) : Color.clear))
    }

    private func tab(_ title: LocalizedStringKey, active: Bool) -> some View {
        Text(title)
            .font(.system(size: 11))
            .foregroundStyle(active ? .primary : .secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: active ? .windowBackgroundColor : .underPageBackgroundColor))
    }
}

/// The colours a sample uses with their contrast against the background, least readable first.
struct ThemeContrastTable: View {
    let colors: TerminalThemeColors
    let sample: TerminalThemeSample

    var body: some View {
        let checks = colors.contrastChecks(for: sample)
        let poor = checks.filter { ThemeContrastGrade(ratio: $0.ratio) == .poor }.count
        VStack(alignment: .leading, spacing: 6) {
            Text(summary(poor: poor))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(poor > 0 ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible())], alignment: .leading, spacing: 3) {
                ForEach(Array(checks.enumerated()), id: \.offset) { _, check in
                    checkRow(check)
                }
            }
        }
    }

    private func summary(poor: Int) -> LocalizedStringKey {
        poor == 0 ? "Every color in this sample is readable" : "Hard-to-read colors in this sample: \(poor)"
    }

    private func checkRow(_ check: ThemeContrastCheck) -> some View {
        let grade = ThemeContrastGrade(ratio: check.ratio)
        return HStack(spacing: 6) {
            Circle()
                .fill(check.color.color)
                .frame(width: 10, height: 10)
                .overlay(Circle().stroke(Color.primary.opacity(0.2)))
            Text(name(for: check.slot))
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(verbatim: String(format: "%.1f:1", check.ratio))
                .font(.system(size: 11).monospacedDigit())
            gradeLabel(grade)
                .frame(width: 58, alignment: .trailing)
        }
        .help(Text(role(for: check.slot)))
    }

    private func gradeLabel(_ grade: ThemeContrastGrade) -> some View {
        switch grade {
        case .poor:
            return Text("Hard to read").font(.system(size: 11, weight: .semibold)).foregroundColor(.orange)
        case .fair:
            return Text("Fair").font(.system(size: 11)).foregroundColor(.secondary)
        case .good:
            return Text("Good").font(.system(size: 11)).foregroundColor(.secondary)
        }
    }

    private func name(for slot: ThemeColorSlot) -> LocalizedStringKey {
        switch slot {
        case .foreground: return "Foreground"
        case .palette(1): return "Red"
        case .palette(2): return "Green"
        case .palette(3): return "Yellow"
        case .palette(4): return "Blue"
        case .palette(5): return "Magenta"
        case .palette(6): return "Cyan"
        case .palette(8): return "Bright Black"
        case .palette(let index): return "Color \(index)"
        case .cursor: return "Cursor"
        }
    }

    private func role(for slot: ThemeColorSlot) -> LocalizedStringKey {
        switch slot {
        case .foreground: return "Body text"
        case .palette(1): return "Errors, deletions"
        case .palette(2): return "Success, additions"
        case .palette(3): return "Warnings"
        case .palette(4): return "Directories, functions"
        case .palette(5): return "Keywords"
        case .palette(6): return "Prompt, numbers"
        case .palette(8): return "Comments, dim text"
        case .palette: return ""
        case .cursor: return "Cursor position"
        }
    }
}
