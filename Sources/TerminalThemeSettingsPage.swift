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

/// The Terminal Themes settings page: previews Ghostty themes and assigns one to the light or the dark slot.
struct TerminalThemeSettingsPage: View {
    enum Slot: String, Identifiable {
        case light
        case dark
        var id: String { rawValue }
    }

    enum PreviewMode: String, CaseIterable, Identifiable {
        case terminal
        case workspace
        var id: String { rawValue }
    }

    @AppStorage(TerminalSettingsOverride.themeLightKey) private var lightTheme = ""
    @AppStorage(TerminalSettingsOverride.themeDarkKey) private var darkTheme = ""
    @AppStorage(TerminalThemePickerRows.sortKey) private var sortRaw = TerminalThemePickerRows.Sort.name.rawValue
    /// Newline-separated: theme file names never contain a newline.
    @AppStorage(TerminalThemePickerRows.recentKey) private var recentRaw = ""
    @ObservedObject private var catalog = TerminalThemeCatalog.shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var selection: String?
    @State private var query = ""
    @State private var brightness: TerminalThemePickerRows.Brightness = .all
    @State private var hideHardToRead = false
    @State private var sample: TerminalThemeSample = .shell
    @State private var previewMode: PreviewMode = .terminal
    @FocusState private var listFocused: Bool

    private var rows: [String] {
        TerminalThemePickerRows.rows(
            entries: catalog.entries,
            query: query,
            brightness: brightness,
            hideHardToRead: hideHardToRead,
            sample: sample,
            defaultIsLight: colors(for: "")?.isLight ?? (slotInUse == .light),
            pinned: [lightTheme, darkTheme],
            sort: sort,
            recent: recent
        )
    }

    private var sort: TerminalThemePickerRows.Sort {
        TerminalThemePickerRows.Sort(rawValue: sortRaw) ?? .name
    }

    private var recent: [String] {
        recentRaw.split(separator: "\n").map(String.init)
    }

    private var selectedName: String {
        let current = selection ?? slotValue(slotInUse)
        return TerminalThemePickerRows.visibleSelection(current, in: rows) ?? current
    }

    private var canApplySelection: Bool {
        rows.contains(selectedName) && TerminalThemePickerRows.canApply(selectedName)
    }

    private var selectedColors: TerminalThemeColors? {
        colors(for: selectedName)
    }

    private var slotInUse: Slot { colorScheme == .dark ? .dark : .light }

    var body: some View {
        HStack(spacing: 0) {
            themeList
                .frame(width: 210)
            Divider()
            detail
        }
        .onAppear {
            catalog.loadIfNeeded()
            if selection == nil {
                selection = slotValue(slotInUse)
            }
        }
    }

    // MARK: List

    private var themeList: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                TextField("Search themes", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onKeyPress(.downArrow) { move(by: 1, proxy: proxy) }
                    .onKeyPress(.upArrow) { move(by: -1, proxy: proxy) }
                    .onSubmit { applySelection(to: slotInUse) }
                Picker("", selection: $brightness) {
                    Text("All").tag(TerminalThemePickerRows.Brightness.all)
                    Text("Dark").tag(TerminalThemePickerRows.Brightness.dark)
                    Text("Light").tag(TerminalThemePickerRows.Brightness.light)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                Toggle("Hide themes with hard-to-read colors", isOn: $hideHardToRead)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(rows, id: \.self) { name in
                            row(name)
                                .id(name)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .overlay {
                    if !catalog.isLoaded {
                        ProgressView().controlSize(.small)
                    } else if rows.isEmpty {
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
                    applySelection(to: slotInUse)
                    return .handled
                }
                .onAppear {
                    proxy.scrollTo(selectedName, anchor: .center)
                }
                .onChange(of: catalog.isLoaded) { _, _ in
                    proxy.scrollTo(selectedName, anchor: .center)
                }
                HStack(spacing: 6) {
                    Text("\(rows.filter { !$0.isEmpty }.count) themes")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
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

    private func move(by delta: Int, proxy: ScrollViewProxy) -> KeyPress.Result {
        guard let next = FontFamilySearch.moved(from: selectedName, by: delta, in: rows) else { return .ignored }
        selection = next
        proxy.scrollTo(next, anchor: nil)
        return .handled
    }

    private func row(_ name: String) -> some View {
        let colors = colors(for: name)
        let isSelected = name == selectedName
        let warnings = colors?.hardToReadCount(for: sample) ?? 0
        return Button {
            selection = name
            listFocused = true
        } label: {
            HStack(spacing: 8) {
                if let colors {
                    ThemeChip(colors: colors)
                }
                Text(displayName(name))
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if warnings > 0 {
                    Text("⚠\(warnings)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.orange)
                        .accessibilityLabel(Text("\(warnings) hard-to-read colors"))
                }
                slotMarks(name)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func slotMarks(_ name: String) -> some View {
        HStack(spacing: 2) {
            if lightTheme == name {
                SlotMark(label: "L")
                    .help(Text("Light Theme"))
            }
            if darkTheme == name {
                SlotMark(label: "D")
                    .help(Text("Dark Theme"))
            }
        }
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
            stage
                .frame(minHeight: 130, maxHeight: .infinity)
            checkTable
            slotCards
        }
        .padding(.leading, 14)
        .padding(.bottom, 4)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName(selectedName))
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                if let colors = selectedColors {
                    Text(verbatim: metaLine(colors))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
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

    private func metaLine(_ colors: TerminalThemeColors) -> String {
        let kind = colors.isLight ? String(localized: "Light") : String(localized: "Dark")
        return "\(kind) · \(colors.background.hex) · \(colors.foreground.hex)"
    }

    private func sampleTab(_ item: TerminalThemeSample) -> some View {
        let warnings = selectedColors?.hardToReadCount(for: item) ?? 0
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

    @ViewBuilder
    private var stage: some View {
        if let colors = selectedColors {
            switch previewMode {
            case .terminal:
                TerminalThemePreview(colors: colors, lines: sample.lines, fontSize: 12)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.12)))
            case .workspace:
                ThemeWorkspacePreview(colors: colors, sample: sample)
            }
        } else {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.05))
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

    @ViewBuilder
    private var checkTable: some View {
        if let colors = selectedColors {
            ThemeContrastTable(colors: colors, sample: sample)
        }
    }

    private var slotCards: some View {
        HStack(alignment: .top, spacing: 8) {
            slotCard(.light)
            slotCard(.dark)
        }
    }

    private func slotCard(_ slot: Slot) -> some View {
        let current = slotValue(slot)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(slot == .light ? "Light Theme" : "Dark Theme")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                if slot == slotInUse {
                    Text("In use")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                }
            }
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(displayName(current))
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(verbatim: slotSubtitle(slot))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if selectedName.isEmpty, current != selectedName {
                        // Clearing a slot hands it the other slot's theme, which the shared preview may not show.
                        Text("Becomes \(displayName(TerminalThemePickerRows.effectiveTheme("", companion: slotValue(other(slot)))))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 4)
                Button("Apply") {
                    applySelection(to: slot)
                }
                .accessibilityLabel(Text(slot == .light ? "Apply to Light" : "Apply to Dark"))
                .disabled(current == selectedName || !canApplySelection)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
    }

    /// Where the slot's value comes from, as the Terminal rows used to show it.
    private func slotSubtitle(_ slot: Slot) -> String {
        let current = slotValue(slot)
        let companion = slotValue(other(slot))
        return settingsStatusSubtitle(
            terminalThemeSettingSource(theme: current, companion: companion),
            detail: terminalThemeSettingDetail(
                theme: current,
                companion: companion,
                companionLabel: other(slot) == .light ? "Light Theme" : "Dark Theme"
            )
        )
    }

    // MARK: Model access

    private func slotValue(_ slot: Slot) -> String {
        slot == .light ? lightTheme : darkTheme
    }

    private func other(_ slot: Slot) -> Slot {
        slot == .light ? .dark : .light
    }

    /// The palette term-mesh writes when neither slot has a theme.
    private var defaultColors: TerminalThemeColors {
        let config = slotInUse == .light ? TerminalThemeOverride.lightConfig : TerminalThemeOverride.darkConfig
        // Both built-in configs carry a full palette; `testTheDefaultPalettesParse` checks it.
        return TerminalThemeColors(contents: config)!
    }

    private func applySelection(to slot: Slot) {
        guard canApplySelection else { return }
        assign(selectedName, to: slot)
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

    /// `""` previews what clearing the slot gives: the other slot's theme, or the built-in palette.
    private func colors(for name: String) -> TerminalThemeColors? {
        let resolved = name.isEmpty
            ? TerminalThemePickerRows.effectiveTheme("", companion: slotValue(other(slotInUse)))
            : name
        if resolved.isEmpty {
            return defaultColors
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

private struct SlotMark: View {
    let label: String

    var body: some View {
        Text(verbatim: label)
            .font(.system(size: 9, weight: .bold))
            .frame(width: 14, height: 14)
            .background(RoundedRectangle(cornerRadius: 3).fill(Color.accentColor.opacity(0.22)))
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
