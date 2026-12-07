import AppKit
import SwiftUI

/// The session, drawn as what it is rather than as characters.
///
/// The python renderer that came before this priced the work: a terminal can
/// only be sent text, so every distinction has to be re-encoded as colour and
/// rules and then read back by eye. Here the distinctions survive — a tool call
/// is a tool call, so it can carry a spinner while it runs and fold its output
/// when it is done; an answer is an answer, so it stays selectable text; a
/// turn's end is a value, so its cost and timing are laid out rather than
/// printed. None of that is available once it has been flattened into a grid.
struct AgentPanelView: View {
    @ObservedObject var panel: AgentPanel
    let isFocused: Bool
    /// Selected in its pane, in a showing workspace, not covered by a zoom.
    /// Forwarded to the session, which stops publishing its transcript while
    /// this is false — see `AgentSession.isVisible`.
    let isVisibleInUI: Bool
    let appearance: PanelAppearance
    let onFocus: () -> Void

    @State private var draft = ""
    @FocusState private var composerFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    /// Whether the view is following the bottom. Reading back through a
    /// transcript is the one thing auto-scroll must not fight.
    @State private var following = true
    /// When the last append happened, so the bottom leaving the screen because
    /// *we* grew the content is not mistaken for the user scrolling away.
    @State private var grewAt = Date.distantPast
    /// Which tool rows are open, held here rather than in the rows themselves.
    /// A `@State` inside a row of a `LazyVStack` is discarded when the row
    /// scrolls out of view, so an opened diff quietly closed itself on the way
    /// back — barely visible on a one-line result, impossible to miss on a
    /// diff someone was reading.
    @State private var openTools: Set<UUID> = []
    /// Tool runs collapse into one activity row, folded by default. Only an
    /// explicit choice here opens one — a running or failed group still says
    /// so in its header, but no longer springs open on its own.
    @State private var openToolGroups: Set<UUID> = []
    /// The width the transcript is laid out at. Re-wrapping 300 rows took
    /// ~140 ms per width change (#770), so a resize must not pay it on every
    /// frame.
    @State private var transcriptWidth: CGFloat?
    @State private var transcriptWidthTracker = TranscriptWidthTracker()

    private var session: AgentSession { panel.session }

    /// The colour the team assigned this agent, which the pane title already
    /// shows as an emoji and the view was throwing away.
    private var accent: Color {
        switch panel.color {
        case "green":   return .green
        case "blue":    return .blue
        case "yellow":  return .yellow
        case "red":     return .red
        case "cyan":    return .cyan
        case "magenta": return .purple
        default:        return .secondary
        }
    }

    /// Role colour answers "which worker is this"; provider colour answers
    /// "which engine is behind it". Keeping both prevents a Claude executor
    /// and a Claude reviewer from collapsing into the same identity.
    private var providerAccent: Color {
        ProviderIdentity.readableAccent(
            for: panel.cli,
            colorScheme: colorScheme,
            fallback: accent
        )
    }

    private var providerMarkAccent: Color {
        ProviderIdentity.markAccent(for: panel.cli, fallback: accent)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().foregroundStyle(appearance.dividerColor)
            transcript
            Divider().foregroundStyle(appearance.dividerColor)
            composer
        }
        .background(Color(nsColor: .textBackgroundColor))
        // Clicking anywhere in the pane puts the caret where typing goes, the
        // way clicking a terminal pane does. Reporting focus without taking the
        // caret would leave the pane focused and un-typeable.
        .onTapGesture {
            onFocus()
            composerFocused = true
        }
        // Clicking the composer is a click on the text field, not on the body
        // above, so the tap gesture never fired and the workspace went on
        // believing the previously focused pane — usually the leader terminal —
        // still had focus. A terminal told it is focused reclaims the window's
        // first responder whenever it re-lays out, and an agent pane re-lays
        // the workspace out on every streamed delta. The result was typing that
        // landed a few characters here and then continued in the leader's
        // shell: the pane could not be typed into at all while anything was
        // running. Taking focus has to be reported, not just accepted.
        .onChange(of: composerFocused) { _, focused in
            if focused { onFocus() }
        }
        // `initial: true` because a pane that is built already hidden — a
        // background workspace being restored, a tab that is not the selected
        // one — never gets a change to react to, and would otherwise publish
        // every delta of a transcript nobody has looked at yet.
        .onChange(of: isVisibleInUI, initial: true) { _, visible in
            session.isVisible = visible
            if visible { reconcileTranscriptWidth(transcriptWidthTracker.offered) }
        }
        .onAppear {
            panel.onFocusRequested { composerFocused = true }
        }
    }

    // MARK: - Header

    /// Context-window usage for this pane's agent, from the daemon's usage
    /// tick. Read directly rather than via an `@ObservedObject` — `header`
    /// already re-evaluates on every session change (streamed deltas), which
    /// is frequent enough to keep this fresh without widening observed state.
    private var contextUsage: AgentUsageSnapshot? {
        let daemon = TeamDataStore.shared.agentUsage[panel.teamName]?[panel.agentName]
        // The daemon's reading wins when it has one: it carries accumulated
        // totals this session never sees. But it reports occupancy only for
        // sources that can produce a non-cumulative figure, and never for a
        // native pane, whose CLI it cannot see at all. The session parses the
        // same numbers off every turn end, so fall back to those rather than
        // showing nothing.
        if daemon?.contextTokens != nil { return daemon }
        return session.usage ?? daemon
    }

    private var header: some View {
        HStack(spacing: 7) {
            // The agent's own colour, as a rail rather than a dot: five panes
            // side by side were five identical grey lines, and a 7pt dot is
            // not something you pick a pane out by.
            Capsule().fill(accent).frame(width: 3, height: 15)
            // A pane can be narrow, and a wrapped name reads as two agents.
            // Keep it on one line, but let a remote name such as
            // `reviewer @host` truncate: making it horizontally fixed gives
            // the whole VStack that minimum width, so the transcript wraps at
            // the title's width and Bonsplit clips both sides of the pane.
            // The model summary still yields first; the name yields before the
            // compact provider and ownership badges.
            Text(panel.agentName)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(accent)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            CliBadge(cli: panel.cli, accent: providerAccent)
                .fixedSize()
            if let ownership = panel.runtimeOwnership.badgeTitle {
                Text(ownership)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(
                        panel.runtimeOwnership.isDurableAcrossViewerQuit
                            ? Color.green : Color.orange
                    )
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        (panel.runtimeOwnership.isDurableAcrossViewerQuit
                            ? Color.green : Color.orange).opacity(0.12),
                        in: Capsule()
                    )
                    .fixedSize()
                    .help(panel.runtimeOwnership.detail ?? ownership)
            }
            if let summary = session.summary, !summary.isEmpty {
                Text(summary)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
            }
            // Hidden entirely rather than shown blank when nothing can report
            // occupancy for this pane. What can differs by CLI: claude and
            // codex give token counts, kiro states a percentage outright and
            // no count at all, and a model no table knows falls back to the
            // raw number below.
            if let fraction = contextUsage?.contextUsageFraction {
                Text("\(Int((fraction * 100).rounded()))%")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(fraction >= 0.9 ? Color.orange : Color.secondary)
                    .fixedSize()
                    .help(contextUsage?.contextTokens.map {
                        "Context window: \($0) tokens used"
                    } ?? "Context window")
            } else if let contextTokens = contextUsage?.contextTokens {
                // A count with no window to divide it by — show it rather than
                // guess at a limit.
                Text(contextTokens >= 1000
                    ? String(format: "%.1fk ctx", Double(contextTokens) / 1000)
                    : "\(contextTokens) ctx")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .help("Context window: \(contextTokens) tokens used (limit unknown)")
            }
            Spacer(minLength: 4)
            if !session.isRunning {
                Text("stopped").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            // Two different facts, and the pane path could show neither: the
            // turn is open, and something is arriving right now. A turn can be
            // open and silent for a minute while a tool runs.
            if session.isThinking {
                if session.hasExtendedSilence {
                    Label("no activity 30m", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.orange)
                        .fixedSize()
                        .help(
                            "No protocol activity for 30 minutes. "
                                + "The agent may still be working and will not be stopped automatically. "
                                + "Restart clears its conversation context."
                        )
                        .accessibilityLabel("No protocol activity for 30 minutes")
                } else {
                    Text(session.streamingIds.isEmpty ? "working" : "writing")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background {
            WorkingHeaderBackground(
                accent: accent,
                isWorking: session.isThinking,
                isFocused: isFocused
            )
        }
    }

    // MARK: - The banner

    /// Said once, at the top, the way a CLI greets you when it starts.
    ///
    /// The header identifies the pane at a glance while scrolling; this says
    /// the things worth reading exactly once — which CLI, which model, which
    /// directory. Both exist because they answer different questions, and a
    /// banner that scrolls away cannot answer the first one.
    private var banner: some View {
        HStack(alignment: .top, spacing: 10) {
            Mascot(
                cli: panel.cli,
                rows: Self.mascot(for: panel.cli),
                fallbackAccent: providerMarkAccent
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(panel.agentName)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(accent)
                Text(panel.cli.uppercased())
                    .font(.system(size: 10, weight: .semibold).monospaced())
                    .tracking(1.6)
                    .foregroundStyle(.secondary)
                if let summary = session.summary, !summary.isEmpty {
                    Text(summary).font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Text(panel.workingDirectory)
                    .font(.system(size: 10).monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
                if let ownership = panel.runtimeOwnership.detail {
                    Label(
                        ownership,
                        systemImage: panel.runtimeOwnership.isDurableAcrossViewerQuit
                            ? "checkmark.shield.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(
                        panel.runtimeOwnership.isDurableAcrossViewerQuit
                            ? Color.green : Color.orange
                    )
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 3)
                }
                if let environment = session.environmentSummary {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Shell: \(environment.shell) · login, non-interactive")
                        Text("Loaded: login profile · ~/.profile \(environment.profileFallback)")
                        Text("agent-env: \(environment.agentEnv)")
                        Text(environmentKeyLine(environment))
                        if let mismatch = session.environmentMismatch {
                            Label(mismatch, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(Color.orange)
                        }
                    }
                    .font(.system(size: 10).monospaced())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 3)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(providerMarkAccent.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(providerMarkAccent.opacity(0.35)))
    }

    private func environmentKeyLine(_ environment: AgentEnvironmentSummary) -> String {
        let keys: [String]
        switch panel.cli {
        case "claude":
            keys = ["AI_MESH_API_KEY", "ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY"]
        case "codex":
            keys = ["AI_MESH_API_KEY", "OPENAI_BASE_URL", "OPENAI_API_KEY"]
        default:
            keys = ["AI_MESH_API_KEY"]
        }
        return keys.map { "\($0) \(environment.presentKeys.contains($0) ? "✓" : "✗")" }
            .joined(separator: " · ")
    }

    /// A compact mark per CLI, in block characters, all nine columns wide so
    /// the banners retain one rhythm while each provider retains its silhouette.
    ///
    /// Provider colour is applied by `Mascot`: Claude stays coral, Cursor stays
    /// monochrome, and the two Google marks retain their multicolour identity.
    static func mascot(for cli: String) -> [String] {
        switch cli {
        case "claude":
            return [" ▐▛███▜▌ ",
                    "▝▜█████▛▘",
                    "  ▘▘ ▝▝  "]
        case "codex":
            return [" ▗▄▟█▙▄▖ ",
                    "▐█▛▘ ▝▜█▌",
                    " ▝▀▜█▛▀▘ "]
        case "kiro":
            return ["   ▗▄▖   ",
                    "  ▟███▙  ",
                    "  ▝▀▀▀▘  "]
        case "cursor":
            return ["  ▙▖     ",
                    "  ▐█▙▖   ",
                    "  ▐███▙▖ "]
        case "agy":
            return ["   ▟█▙   ",
                    "  ▟███▙  ",
                    " ▟█▛ ▜█▙ "]
        case "gemini":
            return ["  ▗▄▖▗▖  ",
                    " ▝█████▘ ",
                    "  ▘▝▀▘▝  "]
        default:
            return ["  ▗▄▄▄▖  ",
                    " ▐█████▌ ",
                    "  ▝▀▀▀▘  "]
        }
    }

    // MARK: - Transcript

    /// Measured from outside the scroll view rather than read through a
    /// GeometryReader around it: reading the proxy in the reader's content
    /// rebuilt the scroll view and every row on each frame of a resize, even
    /// with the transcript's width held. The size measured here does not
    /// depend on the transcript's own width either — measuring anything that
    /// contains the held transcript reports the held width back and the
    /// update never arrives.
    private var transcript: some View {
        transcriptScroll
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                transcriptWidthTracker.viewportSize = size
                reconcileTranscriptWidth(TranscriptWidthPolicy.contentWidth(viewport: size.width))
            }
            .onReceive(NotificationCenter.default.publisher(
                for: NSScroller.preferredScrollerStyleDidChangeNotification
            )) { _ in
                reconcileTranscriptWidth(TranscriptWidthPolicy.contentWidth(
                    viewport: transcriptWidthTracker.viewportSize.width
                ))
            }
    }

    private var transcriptScroll: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // This deliberately is not lazy. Instruments caught the
                // main thread permanently inside
                // `LazyStack.place(subviews:)` while streamed rows changed
                // height. `AgentSession` bounds this mounted window, so a
                // regular stack is finite and avoids that placement path.
                VStack(alignment: .leading, spacing: 0) {
                    banner
                    if session.omittedEntryCount > 0 {
                        HStack(spacing: 8) {
                            Text("Showing latest \(session.rows.count) events · "
                                 + "\(session.omittedEntryCount) earlier events hidden")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                                .accessibilityLabel(
                                    "\(session.omittedEntryCount) earlier transcript events hidden"
                                )
                            if session.canShowEarlierEntries {
                                Button("Show earlier") { session.showEarlierEntries() }
                                    .buttonStyle(.link)
                                    .font(.system(size: 10))
                            }
                        }
                        .padding(.top, 10)
                    }
                    if session.rows.isEmpty { emptyState }
                    let items = AgentSession.transcriptItems(for: session.rows)
                    let selectableIDs = TranscriptSelection.selectableLeafIDs(
                        items, groupIsOpen: toolGroupIsOpen
                    )
                    ForEach(items) { item in
                        switch item {
                        case .row(let row):
                            TranscriptRow(
                                item: row,
                                streaming: session.streamingIds.contains(row.id),
                                open: openTools.contains(row.id),
                                root: panel.workingDirectory,
                                selectable: selectableIDs.contains(row.id),
                                setOpen: { setToolOpen(row.id, $0) }
                            )
                            .equatable()
                            .id(row.id)
                        case .toolGroup(let group):
                            ToolGroupRow(
                                group: group,
                                open: toolGroupIsOpen(group),
                                root: panel.workingDirectory,
                                openTools: openTools,
                                selectableIDs: selectableIDs,
                                setOpen: { setToolGroupOpen(group, $0) },
                                setToolOpen: setToolOpen
                            )
                            .id(group.id)
                        }
                    }
                    // A normal VStack mounts this marker even while it is
                    // off screen, so visibility is measured in the scroll
                    // coordinate space rather than inferred from onAppear.
                    GeometryReader { marker in
                        Color.clear.preference(
                            key: TranscriptBottomPreferenceKey.self,
                            value: marker.frame(in: .named(Self.scrollSpace)).maxY
                        )
                    }
                    .frame(height: 1)
                    .id(Self.bottom)
                }
                .padding(12)
                .frame(width: transcriptWidth, alignment: .leading)
                // Native panes are SwiftUI transcripts, so terminal selection
                // does not apply. Selection is per row and size-capped (see
                // `TranscriptSelection`): one selection scope over the whole
                // transcript made AppKit lay out every row's text
                // synchronously on the main thread (Sentry TERM-MESH-3N, 4 s).
                // Rows over the cap, and anything across rows, copy instead.
                .contextMenu {
                    Button("Copy Transcript") {
                        TranscriptSelection.copy(
                            TranscriptSelection.plainText(of: session.rows.map(\.entry))
                        )
                    }
                }
                // `minWidth: 0` so a held width wider than the viewport
                // overflows here instead of widening the scroll view, whose
                // size is what `transcript` watches.
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            .coordinateSpace(name: Self.scrollSpace)
            .onPreferenceChange(TranscriptBottomPreferenceKey.self) { bottomY in
                // Preferences are delivered during a view update. Mutating
                // @State in that pass asks NSHostingView to lay itself out
                // reentrantly, so apply the observation on the next main
                // run-loop turn.
                let viewportHeight = transcriptWidthTracker.viewportSize.height
                guard viewportHeight > 0 else { return }
                // Stamped where the geometry was read, not where it is
                // judged. `bottomY` is the bottom marker as of this
                // preference; the hop below runs whenever main is free,
                // and under five streaming panes that was measured at over
                // 0.4s late. Reading the clock down there judged an old
                // coordinate against a fresh deadline: the marker had been
                // pushed off-screen by the transcript's own growth, the
                // grace window had already elapsed, and following was
                // dropped for a scroll the user never made — 29-34 times
                // per pane, with a quarter of all updates left unscrolled.
                // Comparing at measurement time makes a delayed hop
                // harmless: `grewAt` has moved on by then, the interval
                // goes negative, and the branch simply does not fire.
                let measuredAt = Date()
                DispatchQueue.main.async {
                    let isAtBottom = bottomY <= viewportHeight + 2
                    if isAtBottom {
                        if !following { following = true }
                    } else if following, measuredAt.timeIntervalSince(grewAt) > 0.4 {
                        following = false
                    }
                    #if DEBUG
                    session.noteFollowGeometryForDebug(
                        bottomY: bottomY,
                        viewportHeight: viewportHeight,
                        following: following
                    )
                    #endif
                }
            }
            // Every mutation, not every append: a streamed answer grows a
            // row that already exists, and keying on the count meant the
            // text ran off the bottom while the view sat still.
            .onChange(of: session.revision) { _, _ in
                grewAt = Date()
                guard following else { return }
                // Unanimated on purpose. A 250-delta answer animating each
                // step is not a smooth scroll, it is a stutter.
                #if DEBUG
                session.noteAutoScrollForDebug()
                #endif
                proxy.scrollTo(Self.bottom, anchor: .bottom)
            }
            .overlay(alignment: .bottomTrailing) {
                if !following {
                    Button {
                        following = true
                        withAnimation { proxy.scrollTo(Self.bottom, anchor: .bottom) }
                    } label: {
                        Label("Latest", systemImage: "arrow.down")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(10)
                }
            }
        }
    }

    private func reconcileTranscriptWidth(_ offered: CGFloat) {
        let tracker = transcriptWidthTracker
        tracker.offered = offered
        let now = Date()
        let decision = TranscriptWidthPolicy.decide(
            applied: transcriptWidth,
            offered: offered,
            visible: isVisibleInUI,
            sinceLastChange: now.timeIntervalSince(tracker.lastChange),
            pointerHeld: TranscriptWidthPolicy.isPointerHeld()
        )
        guard decision != .hold else { return }
        tracker.lastChange = now
        tracker.generation += 1
        let generation = tracker.generation
        func settle() {
            guard tracker.generation == generation else { return }
            // A frame held up past the interval — by this pane's last re-wrap
            // or another pane's — fires the timer mid-drag just as a pause
            // would. Re-wrapping there makes the next frame slow too.
            if decision == .applyWhenQuiet, TranscriptWidthPolicy.isPointerHeld() {
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + TranscriptWidthPolicy.quietInterval, execute: settle
                )
                return
            }
            transcriptWidth = tracker.offered
            #if DEBUG
            session.noteTranscriptWidthForDebug(tracker.offered)
            #endif
        }
        // Geometry changes arrive inside a layout pass, and setting @State
        // there makes NSHostingView lay itself out reentrantly.
        let delay = decision == .apply ? 0 : TranscriptWidthPolicy.quietInterval
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: settle)
    }

    private func setToolOpen(_ id: UUID, _ open: Bool) {
        // Opening a row grows the transcript exactly as an append does, and
        // the bottom anchor cannot tell the two apart. Without touching
        // `grewAt` the "Latest" pill appears because somebody opened a diff.
        grewAt = Date()
        if open {
            openTools.insert(id)
        } else {
            openTools.remove(id)
        }
    }

    private func toolGroupIsOpen(_ group: AgentSession.ToolGroup) -> Bool {
        openToolGroups.contains(group.id)
    }

    private func setToolGroupOpen(_ group: AgentSession.ToolGroup, _ open: Bool) {
        grewAt = Date()
        if open {
            openToolGroups.insert(group.id)
        } else {
            openToolGroups.remove(group.id)
        }
    }

    private static let bottom = "bottom"
    private static let scrollSpace = "agent-transcript-scroll"

    // How much air a row needs above it is `AgentSession.topGap` — decided once
    // per mutation with the row, not per layout pass from its neighbour.

    /// What a pane says before anything has happened in it.
    ///
    /// "Nothing here" teaches nothing. A fresh pane's real question is "what is
    /// this and what do I do", and it has two answers worth one line each.
    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Waiting for the leader.")
                .font(.system(size: 12, weight: .medium))
            Text("Instructions from the leader appear here. "
                 + "You can also type below to talk to \(panel.agentName) yourself; "
                 + "it cannot tell the difference.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Composer

    /// The person's way in.
    ///
    /// On the terminal path this came free — the pane *was* the agent's stdin.
    /// On the pipe it had to be won back by reading `/dev/tty` from inside the
    /// pipeline. Here it is just a text field, and it can do what neither could:
    /// hold a multi-line draft without submitting on the first newline.
    private var composer: some View {
        AgentComposer(
            draft: $draft,
            focused: $composerFocused,
            agentName: panel.agentName,
            cli: panel.cli,
            accent: accent,
            isThinking: session.isThinking,
            canStop: canStop,
            canSend: canSend,
            isFocused: isFocused,
            onSend: send,
            onStop: { session.interrupt() }
        )
        .equatable()
    }
}

/// The composer, isolated behind `Equatable`.
///
/// It is a text field and a button, but it sat in the panel's own body, so it
/// was re-evaluated on every streamed delta along with the transcript — one
/// more subtree for AttributeGraph to walk per token. Nothing it draws depends
/// on the transcript, so it should not move when the transcript does.
private struct AgentComposer: View, Equatable {
    @Binding var draft: String
    var focused: FocusState<Bool>.Binding
    let agentName: String
    /// Which CLI is behind this pane — needed to filter the slash-command
    /// popover down to commands `AgentSlashCommand.supports(cli:)` actually
    /// supports here.
    let cli: String
    let accent: Color
    let isThinking: Bool
    let canStop: Bool
    let canSend: Bool
    let isFocused: Bool
    let onSend: () -> Void
    let onStop: () -> Void

    /// Which slash-command row is highlighted while the autocomplete popover
    /// is open, and whether the person dismissed it without clearing what
    /// they typed (`Esc`, matching `IMEInputBar`'s picker: cancel hides the
    /// list, it does not eat the draft). Neither is compared by `==` below —
    /// this is local UI state the parent never reads.
    @State private var slashSelection = 0
    @State private var slashPaletteDismissed = false

    /// `draft` is compared, and has to be: the field is the one thing here that
    /// the person is changing, and skipping its body would drop keystrokes.
    /// The two closures are not — the panel rebuilds them on every pass.
    /// Neither is `focused`: it is a binding the field attaches to, not
    /// something this view draws, and `FocusState.Binding` is not `Equatable`.
    ///
    /// `nonisolated` for the same reason `ReviewBoardTaskRow.==` carries it:
    /// `Equatable` is not actor-isolated, and the moment the enclosing view
    /// becomes `@MainActor` this conformance would cross that boundary — a
    /// warning today, an error under Swift 6. Everything compared is `Sendable`.
    nonisolated static func == (lhs: AgentComposer, rhs: AgentComposer) -> Bool {
        // `draft` is a main-actor binding. Off the main thread, report a change
        // so SwiftUI redraws instead of reading it from the wrong thread.
        guard Thread.isMainThread else { return false }
        return MainActor.assumeIsolated { lhs.draft == rhs.draft }
            && lhs.agentName == rhs.agentName
            && lhs.cli == rhs.cli
            && lhs.accent == rhs.accent
            && lhs.isThinking == rhs.isThinking
            && lhs.canStop == rhs.canStop
            && lhs.canSend == rhs.canSend
            && lhs.isFocused == rhs.isFocused
    }

    /// One palette row, whether it offers a command name or a value for one.
    /// Both being the same shape is what lets the arrow keys, Return and the
    /// click target stay exactly as they were.
    private struct SlashPaletteRow: Equatable {
        let title: String
        let detail: String
        /// What the draft becomes when this row is taken.
        let completion: String
    }

    /// Command names while the draft is still one unbroken token; once it
    /// names a command that takes a value, the values themselves.
    ///
    /// The first space used to close the popover, which left `/model ` asking
    /// the person to remember what this CLI calls its models — and a native
    /// pane wants the full name, not a tier. The catalog is right here, so
    /// offer it. A command that takes no argument suggests nothing and the
    /// popover stays out of the way exactly as before.
    private var slashRows: [SlashPaletteRow] {
        guard !slashPaletteDismissed, draft.hasPrefix("/") else { return [] }
        guard draft.contains(where: { $0.isWhitespace }),
              let parsed = AgentSlashCommandParser.parse(draft) else {
            return AgentSlashCommands.matches(prefix: draft, for: cli).map {
                SlashPaletteRow(title: $0.name, detail: $0.desc, completion: $0.name + " ")
            }
        }
        guard let command = AgentSlashCommands.command(named: parsed.name),
              command.supports(cli: cli) else { return [] }
        let typed = parsed.argument.lowercased()
        return AgentSlashCommands.argumentSuggestions(for: command, cli: cli)
            .filter { typed.isEmpty || $0.lowercased().hasPrefix(typed) }
            .map {
                SlashPaletteRow(
                    title: $0,
                    detail: command.name,
                    completion: "\(command.name) \($0)"
                )
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !slashRows.isEmpty {
                slashPalette
            }
            inputRow
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(isFocused ? 0.04 : 0.02))
        .animation(.easeOut(duration: 0.2), value: isThinking)
    }

    private var inputRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Message \(agentName)…", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .lineLimit(1...8)
                .focused(focused)
                .onSubmit {
                    if !slashRows.isEmpty {
                        applySlashSelection()
                    } else {
                        onSend()
                    }
                }
                .backport.onKeyPress(.upArrow) { _ in
                    guard !slashRows.isEmpty else { return .ignored }
                    slashSelection = (slashSelection - 1 + slashRows.count) % slashRows.count
                    return .handled
                }
                .backport.onKeyPress(.downArrow) { _ in
                    guard !slashRows.isEmpty else { return .ignored }
                    slashSelection = (slashSelection + 1) % slashRows.count
                    return .handled
                }
                .backport.onKeyPress(.tab) { _ in
                    guard !slashRows.isEmpty else { return .ignored }
                    applySlashSelection()
                    return .handled
                }
                .backport.onKeyPress(.escape) { _ in
                    guard !slashRows.isEmpty else { return .ignored }
                    slashPaletteDismissed = true
                    return .handled
                }
                .onChange(of: draft) { _, _ in
                    slashPaletteDismissed = false
                    if slashSelection >= slashRows.count { slashSelection = 0 }
                }
            // Which of six panes is working is a question you answer by
            // glancing, not by reading. So the state has a shape — and it
            // lives here rather than over the transcript, where it landed on
            // the banner card and read as the banner's decoration. This row
            // never scrolls, is the same place in every pane, and puts "it is
            // working" next to "stop it".
            if isThinking {
                WorkingMark(accent: accent)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }

            // One button, two jobs. A stop that only exists while a turn runs
            // has to live where your hand already is: a 9pt icon appearing at
            // the far end of the header for the three seconds a haiku turn
            // lasts is not a control anyone can find. Send and stop are also
            // never both available, so they are never two buttons.
            Button(action: canStop ? onStop : onSend) {
                Image(systemName: canStop ? "stop.circle.fill" : "arrow.up.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(canStop ? AnyShapeStyle(Color.red) : AnyShapeStyle(.tint))
            }
            .buttonStyle(.plain)
            .disabled(!canStop && !canSend)
            .help(canStop ? "Stop this turn" : "Send")
        }
    }

    /// Fills the draft with the highlighted row. A command name lands with a
    /// trailing space, the way `IMEInputBar`'s own slash picker does, which
    /// is also what brings up its values; a value lands complete, ready to
    /// send.
    private func applySlashSelection() {
        let rows = slashRows
        guard slashSelection < rows.count else { return }
        draft = rows[slashSelection].completion
        slashPaletteDismissed = true
    }

    private var slashPalette: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(slashRows.enumerated()), id: \.offset) { i, row in
                Button {
                    slashSelection = i
                    applySlashSelection()
                } label: {
                    HStack(spacing: 6) {
                        Text(row.title)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .frame(minWidth: 70, alignment: .leading)
                        Text(row.detail)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        i == slashSelection ? Color.accentColor.opacity(0.18) : Color.clear
                    )
                    .cornerRadius(4)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Color.primary.opacity(0.03))
        .cornerRadius(6)
        .padding(.bottom, 4)
    }
}

extension AgentPanelView {
    private var canSend: Bool {
        session.isRunning && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Stopping wins while a turn is in flight — the one moment the button is
    /// worth pressing for something other than sending.
    private var canStop: Bool { session.isThinking && session.canInterrupt }

    private func send() {
        guard canSend else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // A recognized app command is executed directly and never reaches the
        // CLI — the whole point of a native palette over the old
        // text-through-the-bridge path. Anything starting with "/" that is
        // *not* in the catalog still goes to `session.send` below: a person
        // typing a CLI's own slash command must not be silently swallowed.
        if let parsed = AgentSlashCommandParser.parse(text),
           let command = AgentSlashCommands.command(named: parsed.name) {
            draft = ""
            guard command.supports(cli: panel.cli) else {
                // Recognized, but not for this pane's CLI — a guidance notice,
                // not silent execution and not a forward to a process that
                // never asked for it.
                session.appendLocalNotice("\(command.name) is not supported for \(panel.cli).")
                return
            }
            runSlashCommand(command, argument: parsed.argument)
            return
        }
        do {
            try session.send(text, from: .person)
            draft = ""
        } catch {
            // Said in the transcript rather than swallowed: a send that goes
            // nowhere while reporting success is the failure this whole path
            // exists to stop making.
            NSSound.beep()
        }
    }

    private func runSlashCommand(_ command: AgentSlashCommand, argument: String) {
        switch command.kind {
        case .profileField(let field):
            // `send()` already checked `command.supports(cli: panel.cli)`
            // before calling this, so `application(for:)` returning `nil`
            // here would mean the two disagree — treat it the same way as
            // that earlier guard rather than silently doing nothing.
            guard let application = command.application(for: panel.cli) else {
                session.appendLocalNotice("\(command.name) is not supported for \(panel.cli).")
                return
            }
            switch application {
            case .restart:
                runRestartProfileFieldSlashCommand(command, field: field, argument: argument)
            case .nextTurnParameter:
                runNextTurnParameterSlashCommand(command, field: field, argument: argument)
            }
        case .localReport:
            runLocalReportSlashCommand(command)
        }
    }

    /// The `.restart` application: rewrites the pane's `CliProfile` and hard-
    /// restarts it, which drops the running conversation's context — the one
    /// part of this command that cannot be undone by typing again, so it
    /// confirms first. Shared by every command whose CLI applies its field
    /// this way; a future `/effort` on a CLI without a confirmed turn-
    /// parameter path reuses this unchanged.
    private func runRestartProfileFieldSlashCommand(
        _ command: AgentSlashCommand, field: AgentSlashProfileField, argument: String
    ) {
        let value = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            session.appendLocalNotice("Usage: \(command.name) <value>")
            return
        }

        let alert = NSAlert()
        alert.messageText = "Run \(command.name) \(value) on \(panel.agentName)?"
        alert.informativeText =
            "The pane restarts to apply it. The current conversation context is lost."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Restart")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        // Reuses the CLI-profile override + hard-restart path the menu bar's
        // "Apply to Active Pane (Restart)" already drives (see
        // `MenuBarExtra.applyProfileToActivePaneAction`), rather than adding
        // a second way to change a running pane's settings.
        var profile = CLIPathSettings.activeProfile(for: panel.cli) ?? CliProfile(
            name: "\(panel.cli) (\(command.name))",
            family: panel.cli,
            executable: CLIPathSettings.resolvedExecutable(for: panel.cli) ?? ""
        )
        guard AgentSlashCommands.apply(field, argument: value, to: &profile) else {
            // The catalog routed this field to `.restart`, but the field has no
            // `CliProfile` to restart into. Report the disagreement instead of
            // restarting the pane and losing its context for nothing.
            session.appendLocalNotice(
                "\(command.name) cannot be applied by restarting \(panel.cli)."
            )
            return
        }
        CliProfileStore.shared.save(profile, for: panel.cli)
        CLIPathSettings.setActiveProfile(profile, for: panel.cli)

        let panelId = panel.id
        Task { @MainActor in
            _ = await TeamOrchestrator.shared.restartAgentPaneHard(panelId: panelId)
        }
    }

    /// The `.nextTurnParameter` application: no restart, so no confirmation
    /// either — the whole point of preferring it over `.restart` where a CLI
    /// supports it. The value rides the bridge's `{"type":"control"}` frame
    /// and takes effect on the next turn, so nothing is claimed about the
    /// turn already in flight.
    private func runNextTurnParameterSlashCommand(
        _ command: AgentSlashCommand, field: AgentSlashProfileField, argument: String
    ) {
        let value = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            session.appendLocalNotice("Usage: \(command.name) <value>")
            return
        }
        guard session.sendControlOverride([field.controlFrameKey: value]) else {
            // No transport: the pane is not running, or its sink is gone. Said
            // plainly, because a settings change that never left the app reads
            // exactly like one that applied.
            session.appendLocalNotice(
                "\(command.name) \(value) was not sent — \(panel.agentName) has no live input channel."
            )
            return
        }
        session.appendLocalNotice("\(command.name) \(value) applies from the next turn.")
    }

    private func runLocalReportSlashCommand(_ command: AgentSlashCommand) {
        switch command.name {
        case "/cost":
            runCostSlashCommand()
        case "/help":
            runHelpSlashCommand()
        default:
            break
        }
    }

    private func runCostSlashCommand() {
        guard let usage = TeamDataStore.shared.agentUsage[panel.teamName]?[panel.agentName],
              usage.updatedAt != .distantPast
        else {
            session.appendLocalNotice("No usage data yet for \(panel.agentName).")
            return
        }
        var line = "Tokens — input \(usage.inputTokens) · output \(usage.outputTokens)"
        let cacheTotal = usage.cacheReadTokens &+ usage.cacheCreationTokens
        if cacheTotal > 0, let ratio = usage.cacheHitRatio {
            let percent = Int((ratio * 100).rounded())
            line += " · cache hit \(percent)% (\(usage.cacheReadTokens) cached, \(usage.cacheCreationTokens) fresh)"
        }
        session.appendLocalNotice(line)
    }

    private func runHelpSlashCommand() {
        let lines = AgentSlashCommands.catalog
            .filter { $0.supports(cli: panel.cli) }
            .map { "\($0.name) — \($0.desc)" }
        session.appendLocalNotice((["Commands this pane can run:"] + lines).joined(separator: "\n"))
    }
}

private struct TranscriptBottomPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// When the transcript takes a new width. A window or divider drag offers a
/// new width every frame; following each one re-measured, re-selected and
/// redrew every mounted row (#770). The first change after a quiet interval
/// applies at once, so a single change such as a sidebar toggle is not
/// delayed; changes inside the interval wait for it to pass and then apply
/// the latest width once. A hidden pane keeps its width until it is shown.
///
/// The clock alone cannot tell a pause from a slow frame. Once one re-wrap
/// outlasts the quiet interval, the next frame of the drag arrives after it
/// and reads as quiet, so every frame re-wrapped again. While the pointer is
/// held a change waits for the pointer to be released.
enum TranscriptWidthPolicy {
    static let quietInterval: TimeInterval = 0.15

    /// A window edge and a split divider are both dragged with a button held.
    /// Replaceable because a benchmark has no pointer to hold.
    static var isPointerHeld: () -> Bool = { NSEvent.pressedMouseButtons != 0 }

    enum Decision: Equatable {
        case apply
        case applyWhenQuiet
        case hold
    }

    /// The width the scroll view offers its content. Legacy scroll bars take
    /// their width out of the viewport; overlay scroll bars do not.
    static func contentWidth(
        viewport: CGFloat,
        scrollerStyle: NSScroller.Style = NSScroller.preferredScrollerStyle
    ) -> CGFloat {
        guard scrollerStyle == .legacy else { return viewport }
        return viewport - NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
    }

    static func decide(
        applied: CGFloat?,
        offered: CGFloat,
        visible: Bool,
        sinceLastChange: TimeInterval,
        pointerHeld: Bool
    ) -> Decision {
        guard offered > 0, offered != applied else { return .hold }
        guard applied != nil else { return .apply }
        guard visible else { return .hold }
        guard !pointerHeld else { return .applyWhenQuiet }
        return sinceLastChange >= quietInterval ? .apply : .applyWhenQuiet
    }
}

/// Resize bookkeeping kept out of SwiftUI state: writing these on every frame
/// must not invalidate the view the way `transcriptWidth` deliberately does.
final class TranscriptWidthTracker {
    var offered: CGFloat = 0
    var viewportSize: CGSize = .zero
    var lastChange = Date.distantPast
    var generation = 0
}

/// What was asked, with the protocol it travelled in folded away.
///
/// Measured on a real transcript: sixteen lines, nine of them scaffold, the
/// intent one line inside `[GOAL]`. The bubble was showing the envelope and
/// burying the letter. The envelope is still there for anyone who needs it.
/// One transcript row, isolated behind `Equatable`.
///
/// The transcript mounts its whole window in a non-lazy stack — `LazyVStack`
/// spun forever inside `LazyStack.place(subviews:)` while streamed rows changed
/// height — and `ScrollView` has to size that entire stack to know its scroll
/// range. So a streamed delta re-ran the layout for every mounted row to settle
/// a change that usually touches only the last one: with five agents streaming,
/// `sample` put 1088 of 5157 main-thread samples inside
/// `GeometryReaderLayout.placeSubviews` → `ScrollViewLayoutComputer.sizeThatFits`.
///
/// Equality lets SwiftUI skip the body *and* the re-measure for rows that did
/// not move, which is all of them but one during a stream.
private struct TranscriptRow: View, Equatable {
    let item: AgentSession.Row
    let streaming: Bool
    let open: Bool
    let root: String
    /// Whether this row is among the most recent ones that get a selection
    /// source; see `TranscriptSelection.maxSelectableItems`.
    let selectable: Bool
    let setOpen: (Bool) -> Void

    /// `setOpen` is deliberately not compared: the parent rebuilds that closure
    /// on every body pass, so comparing it would defeat the shell entirely, and
    /// nothing it captures changes what this row draws.
    ///
    /// `nonisolated` matches `ReviewBoardTaskRow.==` — `Equatable` is not
    /// actor-isolated, so this conformance would cross the boundary as soon as
    /// the enclosing view is `@MainActor`. Everything compared is `Sendable`.
    nonisolated static func == (lhs: TranscriptRow, rhs: TranscriptRow) -> Bool {
        lhs.item == rhs.item
            && lhs.streaming == rhs.streaming
            && lhs.open == rhs.open
            && lhs.root == rhs.root
            && lhs.selectable == rhs.selectable
    }

    var body: some View {
        content
            .padding(.top, item.topGap)
            .environment(\.transcriptRowSelectable, selectable)
    }

    @ViewBuilder
    private var content: some View {
        switch item.entry {
        case .said(_, let speaker, let text):
            Instruction(speaker: speaker, read: AgentSession.read(instruction: text))
        case .answered(_, let text):
            // Selectable, because the reason to read an agent's answer is
            // usually to take something out of it. The caret says the row is
            // still being written — a terminal can only show characters
            // arriving and leave "did it stop there?" to be guessed.
            Answer(text: text, streaming: streaming)
        case .thought(_, let body):
            transcriptGlyphLabel("✻", (body?.isEmpty == false ? body! : "thinking"),
                                 muted: true, streaming: streaming)
        case .tool(_, let call):
            if let change = call.change {
                ChangeRow(call: call, change: change, root: root, open: openBinding)
            } else {
                ToolRow(call: call, open: openBinding)
            }
        case .turnEnded(_, let end):
            TurnFooter(end: end, facts: Self.facts(end))
        case .notice(_, let text):
            transcriptGlyphLabel("!", text, muted: false)
        }
    }

    private var openBinding: Binding<Bool> {
        Binding(get: { open }, set: { setOpen($0) })
    }

    private static func facts(_ end: AgentSession.TurnEnd) -> String {
        AgentSession.turnFacts(end)
    }
}

/// Shared with `ToolGroupRow`: a thought folded into a tool group still needs
/// to draw as a thought, not disappear because only `.tool` rows were handled.
private func transcriptGlyphLabel(_ glyph: String, _ text: String, muted: Bool,
                                  streaming: Bool = false) -> some View {
    HStack(alignment: .top, spacing: 6) {
        Text(glyph).font(.system(size: 11))
        // Thinking streams too, and it is the part that runs longest with
        // nothing else to show. Pinned to the tail so a long reasoning
        // block does not push the pane around while it is written.
        Text(streaming ? String(text.suffix(120)) : text)
            .font(.system(size: 11))
            .lineLimit(muted ? 2 : nil)
            .transcriptSelectable(text)
        if streaming { Caret() }
    }
    .foregroundStyle(muted ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.orange))
}

private struct Instruction: View {
    let speaker: AgentSession.Speaker
    let read: AgentSession.Instruction
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(speaker == .person ? "you" : "leader")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tint)
                if let id = read.taskId {
                    Text(id.prefix(8))
                        .font(.system(size: 9).monospaced())
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
                if read.hasMore {
                    Button(expanded ? "less" : "protocol") { expanded.toggle() }
                        .buttonStyle(.plain)
                        .font(.system(size: 9))
                        .foregroundStyle(.tint)
                }
            }
            MarkdownText(text: expanded ? read.full : read.headline)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }
}

/// The header's working state moves in the same direction as reading: a quiet
/// band travels left to right behind the identity and status. It complements
/// the persistent composer spinner without replacing it.
private struct WorkingHeaderBackground: View {
    let accent: Color
    let isWorking: Bool
    let isFocused: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let cycle: Double = 1.8

    var body: some View {
        ZStack {
            accent.opacity(isFocused ? 0.12 : 0.05)

            if isWorking {
                if reduceMotion {
                    LinearGradient(
                        colors: [
                            accent.opacity(0.04),
                            accent.opacity(0.14),
                            accent.opacity(0.04),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                } else {
                    AnimatedHeaderBand(accent: accent, duration: Self.cycle)
                }
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The end of a turn: the agent's verdict, and what the turn cost.
///
/// The five header fields used to be five lines of body text after every
/// answer — 83% of the most-read element on screen. They are values, so they
/// are laid out as values, and the ones the agent filled in with "none" are
/// not worth a row of their own.
private struct TurnFooter: View {
    let end: AgentSession.TurnEnd
    let facts: String
    @State private var expanded = false

    private var verdictColor: Color {
        guard let v = end.verdict else { return end.failed ? .red : .secondary }
        if end.failed || v.isBlocked { return .red }
        return v.isDone ? .green : .orange
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let v = end.verdict, !v.status.isEmpty {
                    Text(v.status)
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(verdictColor.opacity(0.18), in: Capsule())
                        .foregroundStyle(verdictColor)
                        // A verdict is the state, not expendable metadata.
                        // Keep it intact while the facts to its right truncate.
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(2)
                }
                // Stated by the agent, not inferred from the screen going
                // quiet — the whole reason the pane path needed a timer here.
                // Allowed to truncate rather than run off the edge: in a narrow
                // pane it was being clipped mid-number.
                Text(facts)
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(end.failed ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                Rectangle().fill(.quaternary).frame(height: 1)
                if end.verdict?.details.isEmpty == false {
                    Button(expanded ? "less" : "details") { expanded.toggle() }
                        .buttonStyle(.plain)
                        .font(.system(size: 9))
                        .foregroundStyle(.tint)
                        // Without this the button yields to the facts text and
                        // wraps one character per line in a narrow pane.
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(2)
                }
            }
            if expanded, let v = end.verdict {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(v.details, id: \.0) { field, value in
                        HStack(alignment: .top, spacing: 6) {
                            Text(field)
                                .font(.system(size: 9, weight: .semibold).monospaced())
                                .foregroundStyle(.tertiary)
                                .frame(width: 76, alignment: .leading)
                            // Not selectable: a selection source outside
                            // `TranscriptSelectable` would sit beyond its recent-row
                            // budget. The Copy below takes the whole block instead.
                            Text(value)
                                .font(.system(size: 10).monospaced())
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Button("Copy") { TranscriptSelection.copy(TranscriptSelection.detailsText(v.details)) }
                        .buttonStyle(.plain)
                        .font(.system(size: 9))
                        .foregroundStyle(.tint)
                }
                .padding(.leading, 2)
            }
        }
    }
}

/// Block characters drawn tight enough to be a shape.
///
/// A `Text` holding all three rows would space them by the font's line height
/// and the blocks would not meet — the drawing only reads as one if the rows
/// touch, so each is its own row with the leading pulled out.
private enum ProviderIdentity {
    /// Brand colour used by the mark itself. It is decorative and can retain
    /// the provider's original saturation; text uses `readableAccent` below.
    static func markAccent(for cli: String, fallback: Color) -> Color {
        switch cli.lowercased() {
        case "claude": return Color(red: 0.85, green: 0.47, blue: 0.34)
        case "codex":  return Color(red: 0.06, green: 0.64, blue: 0.50)
        case "kiro":   return Color(red: 0.58, green: 0.42, blue: 0.94)
        case "cursor": return .primary
        case "agy":    return Color(red: 0.25, green: 0.63, blue: 0.96)
        case "gemini": return Color(red: 0.26, green: 0.52, blue: 0.96)
        default:       return fallback
        }
    }

    /// Small badge text needs stronger contrast than a decorative logo.
    /// These are darker/lighter steps of the same provider hue, selected for
    /// the active appearance rather than replacing brand identity with gray.
    static func readableAccent(
        for cli: String,
        colorScheme: ColorScheme,
        fallback: Color
    ) -> Color {
        let isDark = colorScheme == .dark
        switch cli.lowercased() {
        case "claude":
            return isDark
                ? Color(red: 0.93, green: 0.61, blue: 0.48)
                : Color(red: 0.63, green: 0.23, blue: 0.14)
        case "codex":
            return isDark
                ? Color(red: 0.31, green: 0.86, blue: 0.70)
                : Color(red: 0.02, green: 0.40, blue: 0.31)
        case "kiro":
            return isDark
                ? Color(red: 0.75, green: 0.64, blue: 0.97)
                : Color(red: 0.36, green: 0.21, blue: 0.68)
        case "cursor":
            return .primary
        case "agy":
            return isDark
                ? Color(red: 0.48, green: 0.74, blue: 1.00)
                : Color(red: 0.08, green: 0.35, blue: 0.67)
        case "gemini":
            return isDark
                ? Color(red: 0.56, green: 0.70, blue: 1.00)
                : Color(red: 0.10, green: 0.29, blue: 0.67)
        default:
            return fallback
        }
    }

    /// Letter-coded palettes keep the pixel marks deterministic and make the
    /// Antigravity A match its orange → green/blue → violet reference without
    /// baking a raster asset into the app.
    private static let rainbow: [Character: Color] = [
        "O": Color(red: 1.00, green: 0.54, blue: 0.22),
        "R": Color(red: 1.00, green: 0.36, blue: 0.36),
        "Y": Color(red: 1.00, green: 0.80, blue: 0.25),
        "G": Color(red: 0.29, green: 0.77, blue: 0.42),
        "C": Color(red: 0.30, green: 0.79, blue: 0.94),
        "M": Color(red: 0.84, green: 0.35, blue: 0.73),
        "P": Color(red: 0.66, green: 0.37, blue: 1.00),
        "B": Color(red: 0.23, green: 0.51, blue: 0.96),
    ]

    private static let agyTones = [
        "   OOR   ",
        "  YYOMP  ",
        " CCG PBB ",
    ]

    private static let geminiTones = [
        "  BBGRR  ",
        " RRYGGGB ",
        "  YYBBB  ",
    ]

    static func mascotColor(
        for cli: String,
        row: Int,
        column: Int,
        fallback: Color
    ) -> Color {
        let tones: [String]?
        switch cli.lowercased() {
        case "agy": tones = agyTones
        case "gemini": tones = geminiTones
        default: tones = nil
        }
        if let tones, tones.indices.contains(row) {
            let characters = Array(tones[row])
            if characters.indices.contains(column),
               let colour = rainbow[characters[column]] {
                return colour
            }
        }
        return markAccent(for: cli, fallback: fallback)
    }
}

private struct Mascot: View {
    let cli: String
    let rows: [String]
    let fallbackAccent: Color

    @ViewBuilder
    var body: some View {
        if cli.lowercased() == "codex" {
            Image("CodexLogo")
                .resizable()
                .renderingMode(.original)
                .scaledToFit()
                .frame(width: 40, height: 40)
                .accessibilityHidden(true)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                    colored(row, at: rowIndex)
                        .font(.system(size: 11, design: .monospaced))
                        .lineSpacing(0)
                        .fixedSize()
                }
            }
            .accessibilityHidden(true)
        }
    }

    private func colored(_ row: String, at rowIndex: Int) -> Text {
        Array(row).enumerated().reduce(Text("")) { result, item in
            result + Text(String(item.element)).foregroundColor(
                ProviderIdentity.mascotColor(
                    for: cli,
                    row: rowIndex,
                    column: item.offset,
                    fallback: fallbackAccent
                )
            )
        }
    }
}

/// Which CLI is behind a pane, said rather than symbolised.
private struct CliBadge: View {
    let cli: String
    let accent: Color

    var body: some View {
        Text(cli.uppercased())
            .font(.system(size: 9, weight: .bold).monospaced())
            .tracking(0.8)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(accent.opacity(0.20), in: Capsule())
            .foregroundStyle(accent)
    }
}

/// An answer, with a caret while it is still being written.
private struct Answer: View {
    let text: String
    let streaming: Bool

    var body: some View {
        MarkdownText(text: text, streaming: streaming)
            .overlay(alignment: .bottomTrailing) {
                if streaming { Caret().alignmentGuide(.bottom) { $0[.bottom] } }
            }
    }
}

/// Markdown, kept quiet.
///
/// Agents write markdown whether or not anything renders it, so the pane was
/// showing `**bold**` and `## Heading` as literal characters. A full renderer
/// is the wrong answer for a dense product surface: headings blown up to
/// display sizes turn a five-line answer into a poster. So a heading carries
/// weight, not size. Code is the exception, because a fenced block is the one
/// thing in an answer you read character by character.
struct MarkdownText: View {
    let text: String
    var streaming: Bool = false
    @State private var presentation: AgentMarkdownPresentation?

    var body: some View {
        Group {
            if streaming {
                Text(text).font(.system(size: 12))
            } else if let presentation, presentation.source == text {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(presentation.blocks.enumerated()), id: \.offset) { _, block in
                        switch block {
                        case .paragraph(let body):
                            Text(body).font(.system(size: 12))
                        case .heading(let level, let title):
                            Text(title)
                                .font(.system(size: level == 1 ? 13 : (level == 2 ? 12.5 : 12),
                                              weight: level <= 2 ? .bold : .semibold))
                                .padding(.top, 2)
                        case .bullet(let marker, let body):
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(marker)
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(body).font(.system(size: 12))
                            }
                        case .quote(let body):
                            HStack(alignment: .top, spacing: 8) {
                                Rectangle().fill(.quaternary).frame(width: 2)
                                Text(body).font(.system(size: 12)).foregroundStyle(.secondary)
                            }
                        case .code(let language, let body):
                            PreparedCodeBlock(language: language, code: body)
                        case .table(let headers, let rows):
                            PreparedMarkdownTable(headers: headers, rows: rows)
                        case .rule:
                            Rectangle().fill(.quaternary).frame(height: 1).padding(.vertical, 2)
                        }
                    }
                }
            } else {
                Text(text).font(.system(size: 12))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transcriptSelectable(text)
        .task(id: "\(streaming):\(text)") {
            guard !streaming else { presentation = nil; return }
            let source = text
            let prepared = await Task.detached(priority: .userInitiated) {
                AgentMarkdownPresentation.prepare(source)
            }.value
            guard !Task.isCancelled, source == text else { return }
            presentation = prepared
        }
    }
}

/// Immutable rendering input prepared outside SwiftUI body evaluation.
struct AgentMarkdownPresentation: @unchecked Sendable {
    enum Block: @unchecked Sendable {
        case paragraph(AttributedString)
        case heading(level: Int, text: AttributedString)
        case bullet(marker: String, text: AttributedString)
        case quote(AttributedString)
        case code(language: String?, text: AttributedString)
        case table(headers: [AttributedString], rows: [[AttributedString]])
        case rule
    }

    let source: String
    let blocks: [Block]

    static func prepare(_ source: String) -> AgentMarkdownPresentation {
        let blocks = AgentMarkdown.blocks(source).map { block -> Block in
            switch block {
            case .paragraph(let text): return .paragraph(AgentMarkdown.inline(text))
            case .heading(let level, let text):
                return .heading(level: level, text: AgentMarkdown.inline(text))
            case .bullet(let marker, let text):
                return .bullet(marker: marker, text: AgentMarkdown.inline(text))
            case .quote(let text): return .quote(AgentMarkdown.inline(text))
            case .code(let language, let text):
                return .code(language: language, text: AgentMarkdown.highlighted(text, language: language))
            case .table(let headers, let rows):
                return .table(headers: headers.map(AgentMarkdown.inline),
                              rows: rows.map { $0.map(AgentMarkdown.inline) })
            case .rule: return .rule
            }
        }
        return AgentMarkdownPresentation(source: source, blocks: blocks)
    }
}

private struct PreparedMarkdownTable: View {
    let headers: [AttributedString]
    let rows: [[AttributedString]]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                        Text(header).font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                Divider().gridCellColumns(headers.count)
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(headers.indices), id: \.self) { index in
                            Text(index < row.count ? row[index] : AttributedString())
                                .font(.system(size: 12))
                        }
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }
}

private struct PreparedCodeBlock: View {
    let language: String?
    let code: AttributedString

    /// Characters, not bytes: an `AttributedString` is cut by character offset.
    /// The byte limit divided by 4 (worst case UTF-8 width) keeps it under the cap.
    private var shown: AttributedString {
        let limit = TranscriptSelection.maxDisplayedBytes / 4
        guard code.characters.count > limit else { return code }
        let half = limit / 2
        let headEnd = code.index(code.startIndex, offsetByCharacters: half)
        let tailStart = code.index(code.endIndex, offsetByCharacters: -half)
        var cut = AttributedString(code[code.startIndex..<headEnd])
        cut.append(AttributedString("\n… \(code.characters.count - 2 * half) characters not shown, right-click to copy …\n"))
        cut.append(AttributedString(code[tailStart..<code.endIndex]))
        return cut
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let language, !language.isEmpty {
                Text(language).font(.system(size: 9, weight: .medium).monospaced())
                    .foregroundStyle(.tertiary).padding(.horizontal, 8).padding(.top, 5)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                // Selection comes from `MarkdownText`; an `.enabled` here would
                // override its size cap for this block.
                Text(shown).font(.system(size: 11, design: .monospaced))
                    .padding(.horizontal, 8).padding(.vertical, 6)
            }
            .contextMenu {
                Button("Copy") { TranscriptSelection.copy(String(code.characters)) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
    }
}

/// Nine squares, pulsing along the diagonal: this pane is working.
///
/// Placed over the transcript rather than in the header because the question
/// it answers is asked across a whole window — which of six agents is busy —
/// and that is answered by glancing at a shape in a fixed place, not by
/// reading a word at the end of a row. Faint on purpose: it sits on top of
/// text, and anything strong enough to notice while reading is too strong.
private struct WorkingMark: View {
    let accent: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let side: CGFloat = 6
    private static let gap: CGFloat = 2
    /// 0.6s of pulse and a 0.2s rest, so the wave reads as a wave and not as a
    /// stutter that never stops.
    private static let cycle: Double = 0.8
    private static let pulse: Double = 0.6

    var body: some View {
        // Driven from the clock rather than from a state flip.
        //
        // The first version animated `scaleEffect` off an `onAppear` toggle with
        // `.repeatForever`, and measured, it never moved at all: two frames a
        // quarter-second apart were identical to the pixel while an agent was
        // working. Inside a conditionally-inserted overlay, on a pane that
        // re-renders on every delta, a repeating animation hung on a one-shot
        // state change is not something to rely on. Time is always there.
        AnimatedWorkingMark(
            accent: accent,
            side: Self.side,
            gap: Self.gap,
            cycle: Self.cycle,
            reduceMotion: reduceMotion
        )
        .frame(
            width: Self.side * 3 + Self.gap * 2,
            height: Self.side * 3 + Self.gap * 2
        )
        // Faint made sense when this sat over the transcript; in the composer
        // row it sits over nothing, so the reason is gone. Still a step under
        // the stop button beside it — that one is the thing to press, this one
        // is only the thing to notice.
        .opacity(0.85)
        // A grid of squares keeping time is not something to announce; the
        // header already says "working" in words.
        .accessibilityHidden(true)
    }

    /// Each square shrinks and returns, offset down the diagonal.
    ///
    /// The diagonal is what makes nine squares read as one object rather than
    /// nine: `(row + column)` gives the anti-diagonal, so the wave crosses the
    /// grid corner to corner.
    private static func scale(at time: Double, row: Int, column: Int) -> CGFloat {
        let phase = (time - Double(row + column) * 0.1)
            .truncatingRemainder(dividingBy: cycle)
        let p = phase < 0 ? phase + cycle : phase
        guard p < pulse else { return 1 }
        let half = pulse / 2
        let t = p < half ? p / half : (pulse - p) / half
        // Smoothstep, so it eases at both ends without a bounce.
        let eased = t * t * (3 - 2 * t)
        return CGFloat(1 - 0.8 * eased)
    }
}

private struct AnimatedHeaderBand: NSViewRepresentable {
    let accent: Color
    let duration: Double

    func makeNSView(context: Context) -> HeaderBandView {
        HeaderBandView()
    }

    func updateNSView(_ view: HeaderBandView, context: Context) {
        view.update(accent: NSColor(accent), duration: duration)
    }
}

private final class HeaderBandView: NSView {
    private let band = CAGradientLayer()
    private var duration: Double = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        layer?.addSublayer(band)
    }

    required init?(coder: NSCoder) { nil }

    func update(accent: NSColor, duration: Double) {
        band.colors = [
            accent.withAlphaComponent(0).cgColor,
            accent.withAlphaComponent(0.05).cgColor,
            accent.withAlphaComponent(0.18).cgColor,
            accent.withAlphaComponent(0.05).cgColor,
            accent.withAlphaComponent(0).cgColor,
        ]
        guard self.duration != duration || band.animation(forKey: "travel") == nil else { return }
        self.duration = duration
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = max(90, bounds.width * 0.48)
        band.frame = CGRect(x: -width, y: 0, width: width, height: bounds.height)
        band.removeAnimation(forKey: "travel")
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.fromValue = -width / 2
        animation.toValue = bounds.width + width / 2
        animation.duration = duration
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        band.add(animation, forKey: "travel")
    }
}

private struct AnimatedWorkingMark: NSViewRepresentable {
    let accent: Color
    let side: CGFloat
    let gap: CGFloat
    let cycle: Double
    let reduceMotion: Bool

    func makeNSView(context: Context) -> WorkingMarkView {
        WorkingMarkView()
    }

    func updateNSView(_ view: WorkingMarkView, context: Context) {
        view.update(
            accent: NSColor(accent),
            side: side,
            gap: gap,
            cycle: cycle,
            reduceMotion: reduceMotion
        )
    }
}

private final class WorkingMarkView: NSView {
    private let squares = (0..<9).map { _ in CALayer() }
    private var configuration = ""

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        squares.forEach {
            $0.cornerRadius = 1
            layer?.addSublayer($0)
        }
    }

    required init?(coder: NSCoder) { nil }

    func update(
        accent: NSColor,
        side: CGFloat,
        gap: CGFloat,
        cycle: Double,
        reduceMotion: Bool
    ) {
        let next = "\(accent.description)-\(side)-\(gap)-\(cycle)-\(reduceMotion)"
        guard next != configuration else { return }
        configuration = next
        for (index, square) in squares.enumerated() {
            let row = index / 3
            let column = index % 3
            square.frame = CGRect(
                x: CGFloat(column) * (side + gap),
                y: CGFloat(2 - row) * (side + gap),
                width: side,
                height: side
            )
            square.backgroundColor = accent.cgColor
            square.removeAllAnimations()
            guard !reduceMotion else { continue }
            let animation = CABasicAnimation(keyPath: "transform.scale")
            animation.fromValue = 1
            animation.toValue = 0.45
            animation.autoreverses = true
            animation.duration = cycle * 0.375
            animation.beginTime = CACurrentMediaTime()
                + Double(row + column) * cycle / 12
            animation.repeatCount = .infinity
            square.add(animation, forKey: "pulse")
        }
    }
}

/// The blink that says a row is still open.
private struct Caret: View {
    @State private var on = true

    var body: some View {
        RoundedRectangle(cornerRadius: 1)
            .fill(.tint)
            .frame(width: 6, height: 12)
            .opacity(on ? 1 : 0.15)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) {
                    on = false
                }
            }
            // A blinking rectangle is exactly what a screen reader should not
            // be asked to announce.
            .accessibilityHidden(true)
    }
}

/// A tool call, which a terminal could only ever show as two unrelated lines.
private struct ToolGroupRow: View {
    let group: AgentSession.ToolGroup
    let open: Bool
    let root: String
    let openTools: Set<UUID>
    /// Rows of this group that may hold a selection source, from the transcript-wide
    /// recent-row limit; the group itself is not one source but many.
    let selectableIDs: Set<UUID>
    let setOpen: (Bool) -> Void
    let setToolOpen: (UUID, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button { setOpen(!open) } label: {
                HStack(spacing: 6) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .frame(width: 10)
                    statusMark
                    Text("tool activity")
                        .font(.system(size: 11, weight: .medium))
                    Text("\(group.toolCount) tools")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text(group.kindSummary)
                        .font(.system(size: 9).monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if group.failureCount > 0 {
                        Text("\(group.failureCount) failed")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(Color.red)
                            .fixedSize()
                    } else if group.isRunning {
                        Text("running")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint(open ? "Collapse tool activity" : "Expand tool activity")

            if open {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(group.rows) { row in
                        if case .tool(_, let call) = row.entry {
                            if let change = call.change {
                                ChangeRow(
                                    call: call,
                                    change: change,
                                    root: root,
                                    open: toolBinding(row.id)
                                )
                                .environment(\.transcriptRowSelectable, selectableIDs.contains(row.id))
                            } else {
                                ToolRow(call: call, open: toolBinding(row.id))
                                    .environment(\.transcriptRowSelectable, selectableIDs.contains(row.id))
                            }
                        } else if case .thought(_, let body) = row.entry {
                            // Reasoning folded into the run is still the
                            // transcript. Dropping it here would delete what
                            // the agent said between two commands.
                            HStack(alignment: .top, spacing: 6) {
                                Text("✻").font(.system(size: 11))
                                Text(body?.isEmpty == false ? body! : "thinking")
                                    .font(.system(size: 11))
                                    .lineLimit(2)
                            }
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.leading, 20)
                .padding(.top, 1)
            }
        }
        .padding(.top, group.topGap)
    }

    @ViewBuilder
    private var statusMark: some View {
        if group.isRunning {
            ProgressView().controlSize(.small).scaleEffect(0.5).frame(width: 12)
        } else {
            Image(systemName: group.failureCount > 0 ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 10))
                .foregroundStyle(group.failureCount > 0 ? Color.red : Color.green)
        }
    }

    private var accessibilityLabel: String {
        var parts = ["Tool activity", "\(group.rows.count) tools", group.kindSummary]
        if group.failureCount > 0 {
            parts.append("\(group.failureCount) failed")
        } else if group.isRunning {
            parts.append("running")
        } else {
            parts.append("completed")
        }
        return parts.joined(separator: ", ")
    }

    private func toolBinding(_ id: UUID) -> Binding<Bool> {
        Binding(
            get: { openTools.contains(id) },
            set: { setToolOpen(id, $0) }
        )
    }
}

/// A tool call, which a terminal could only ever show as two unrelated lines.
private struct ToolRow: View {
    let call: AgentSession.ToolCall
    @Binding var open: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                mark
                Text(call.name).font(.system(size: 11, weight: .medium))
                Text(AgentSession.projectedToolHeadline(call.headline))
                    .font(.system(size: 11).monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if call.canExpand {
                    Button(open ? "hide" : "show") { open.toggle() }
                        .buttonStyle(.plain)
                        .font(.system(size: 10))
                        .foregroundStyle(.tint)
                }
            }
            if open, let result = call.result {
                // Folded by default. A tool result can be thousands of lines,
                // and in a terminal all of them are in the way of the answer.
                ScrollView(.horizontal) {
                    Text(TranscriptSelection.displayExcerpt(result))
                        .font(.system(size: 10).monospaced())
                        .transcriptSelectable(result)
                }
                .frame(maxHeight: 200)
                .padding(6)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
                if TranscriptSelection.isTruncated(result) {
                    Button("copy full result") { TranscriptSelection.copy(result) }
                        .buttonStyle(.plain)
                        .font(.system(size: 9))
                        .foregroundStyle(.tint)
                }
            }
        }
    }

    @ViewBuilder
    private var mark: some View {
        if call.isRunning {
            ProgressView().controlSize(.small).scaleEffect(0.5).frame(width: 12)
        } else {
            Image(systemName: call.failed ? "xmark.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 10))
                .foregroundStyle(call.failed ? Color.red : Color.green)
        }
    }
}

/// An edit, drawn as what changed rather than as which file.
///
/// A tool row could say a file was touched, and that is where this pane stopped
/// — the name of a file and nothing about what happened inside it. The line
/// that is always on screen answers the question you actually have while six
/// panes are working: which file, how much. The fold answers the one you have
/// when that answer is surprising.
private struct ChangeRow: View {
    let call: AgentSession.ToolCall
    let change: AgentDiff.Change
    let root: String
    @Binding var open: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                mark
                Text(call.name).font(.system(size: 11, weight: .medium))
                // Truncated from the head, not the middle: a path that has to
                // give ground should give up its directories and keep the
                // filename, which is the part being talked about.
                Text(AgentDiff.short(change.path, relativeTo: root))
                    .font(.system(size: 11).monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 4)
                if let note {
                    Text(note)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .fixedSize()
                }
                counts
                Button(open ? "hide" : "show") { open.toggle() }
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundStyle(.tint)
                    .fixedSize()
            }
            if open {
                DiffBody(change: change)
                HStack(spacing: 10) {
                    Button("copy diff") { copy() }
                        .buttonStyle(.plain)
                        .font(.system(size: 9))
                        .foregroundStyle(.tint)
                    if let result = call.result, !result.isEmpty, call.failed {
                        // A successful edit's result is one sentence saying it
                        // worked, and the diff above says it better. A failed
                        // one is the only thing worth reading.
                        Text(result)
                            .font(.system(size: 9).monospaced())
                            .foregroundStyle(.red)
                            .lineLimit(3)
                    }
                }
            }
        }
    }

    /// `+12 −3`, kept whole while the path beside it truncates: the numbers are
    /// the reason the row is legible at a glance, and they are three characters.
    private var counts: some View {
        HStack(spacing: 5) {
            if change.added > 0 {
                Text("+\(change.added)")
                    .foregroundStyle(DiffPalette.added(colorScheme).text)
            }
            if change.removed > 0 {
                Text("−\(change.removed)")
                    .foregroundStyle(DiffPalette.removed(colorScheme).text)
            }
        }
        .font(.system(size: 10, weight: .medium).monospacedDigit())
        .fixedSize()
        .layoutPriority(2)
    }

    /// What makes the counts honest when they are not the whole story.
    private var note: String? {
        // Applied everywhere, so the counts are per site and the total is a
        // number we were never told. Saying "all" is the honest version of a
        // multiplication we cannot do.
        if change.everywhere { return "all" }
        switch change.kind {
        case .write(let created?): return created ? "new file" : "overwrite"
        case .write(nil): return nil
        case .delete: return "deleted"
        case .multiEdit(let sites): return sites > 1 ? "\(sites) sites" : nil
        case .notebook(let cell): return cell == nil ? nil : "cell"
        case .edit: return nil
        }
    }

    private func copy() {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(AgentDiff.text(change), forType: .string)
    }

    @ViewBuilder
    private var mark: some View {
        if call.isRunning {
            ProgressView().controlSize(.small).scaleEffect(0.5).frame(width: 12)
        } else {
            Image(systemName: call.failed ? "xmark.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 10))
                .foregroundStyle(call.failed ? Color.red : Color.green)
        }
    }
}

/// The diff itself.
///
/// One horizontal scroller around the whole column, so a long line never drags
/// its own row out of alignment with the gutter beside it. Deliberately no
/// vertical scroller and no `maxHeight`: a same-axis scroll view nested inside
/// the transcript's `LazyVStack` is the geometry that made this view's
/// placement pass re-enter itself. Length is controlled by showing fewer lines,
/// not by putting a window over them.
private struct DiffBody: View {
    let change: AgentDiff.Change
    @State private var all = false

    /// Enough to see what an edit did without the row becoming the transcript.
    private static let preview = 120

    var body: some View {
        let shown = all ? change.lines : Array(change.lines.prefix(Self.preview))
        let hidden = change.lines.count - shown.count + change.elided
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, line in
                        DiffLineRow(line: line, gutter: gutter)
                    }
                }
            }
            if hidden > 0 {
                HStack(spacing: 6) {
                    Text("\(hidden) more lines")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                    // `elided` was dropped when the diff was read and is not
                    // here to be shown; offering to reveal it would be a button
                    // that cannot keep its promise.
                    if !all, change.lines.count > shown.count {
                        Button("show all") { all = true }
                            .buttonStyle(.plain)
                            .font(.system(size: 9))
                            .foregroundStyle(.tint)
                    }
                }
                .padding(.top, 4)
                .padding(.leading, 6)
            }
        }
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 4))
    }

    /// Width of the line-number column, or zero when there are no numbers.
    ///
    /// An `Edit` hands over a fragment of a file and never says where in the
    /// file it sits, so most diffs here have no numbers at all and the column
    /// should not be reserved. Walked here rather than in `ChangeRow` because
    /// this view only exists while the row is open — a folded row pays nothing.
    private var gutter: CGFloat {
        var widest = 0
        for line in change.lines {
            switch line {
            case .context(let old, let new, _): widest = max(widest, old ?? 0, new ?? 0)
            case .added(let new, _): widest = max(widest, new ?? 0)
            case .removed(let old, _): widest = max(widest, old ?? 0)
            case .gap, .site: break
            }
        }
        guard widest > 0 else { return 0 }
        return CGFloat(String(widest).count) * 6.5 + 6
    }
}

private struct DiffLineRow: View {
    let line: AgentDiff.Line
    let gutter: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        switch line {
        case .context(let old, _, let text):
            row(" ", number: old, text: text, tone: nil)
        case .added(let new, let text):
            row("+", number: new, text: text, tone: DiffPalette.added(colorScheme))
        case .removed(let old, let text):
            row("−", number: old, text: text, tone: DiffPalette.removed(colorScheme))
        case .gap(let count):
            marker(count > 0 ? "⋯ \(count) unchanged" : "⋯")
        case .site(let index):
            marker("edit \(index + 1)")
        }
    }

    private func row(_ sign: String, number: Int?, text: String,
                     tone: (text: Color, wash: Color)?) -> some View {
        HStack(spacing: 0) {
            if gutter > 0 {
                Text(number.map(String.init) ?? "")
                    .frame(width: gutter, alignment: .trailing)
                    .foregroundStyle(.tertiary)
            }
            // The sign column carries the meaning on its own, so the colour is
            // reinforcement rather than the only signal — which is what makes
            // this readable without colour vision.
            Text(sign)
                .frame(width: 12, alignment: .center)
                .foregroundStyle(tone?.text ?? Color.secondary)
            // Tabs jump by a variable width in a monospaced Text and pull the
            // gutter out of line. Expanded to four, the same way the copy
            // button writes them out.
            Text(text.replacingOccurrences(of: "\t", with: "    "))
                .foregroundStyle(tone?.text ?? Color.primary)
            Spacer(minLength: 0)
        }
        .font(.system(size: 10).monospaced())
        .padding(.vertical, 0.5)
        // Inside a horizontal scroller the tint ends where the line does, since
        // nothing here proposes a width to stretch to. Left as is: the sign
        // column already says which side a line is on, so the colour is
        // reinforcement, and matching every row's width would mean measuring
        // the longest one and feeding it back through a preference — a layout
        // round trip in the one view that must not have any.
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tone?.wash ?? .clear)
    }

    private func marker(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9).monospaced())
            .foregroundStyle(.tertiary)
            .padding(.leading, gutter + 12)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.03))
    }
}

/// Green and red that survive both appearances.
///
/// The system colours are too light against a light background to read as text
/// and too saturated behind it to sit under one; and a 0.10 wash over a dark
/// pane is not a colour, it is a rumour. So each side has a text tone and a
/// wash chosen per appearance, the way `ProviderIdentity.readableAccent` does.
private enum DiffPalette {
    static func added(_ scheme: ColorScheme) -> (text: Color, wash: Color) {
        scheme == .dark
            ? (Color(red: 0.55, green: 0.87, blue: 0.62),
               Color(red: 0.28, green: 0.78, blue: 0.44).opacity(0.16))
            : (Color(red: 0.08, green: 0.42, blue: 0.19),
               Color(red: 0.20, green: 0.68, blue: 0.35).opacity(0.10))
    }

    static func removed(_ scheme: ColorScheme) -> (text: Color, wash: Color) {
        scheme == .dark
            ? (Color(red: 0.95, green: 0.55, blue: 0.55),
               Color(red: 0.88, green: 0.30, blue: 0.32).opacity(0.16))
            : (Color(red: 0.60, green: 0.11, blue: 0.13),
               Color(red: 0.85, green: 0.25, blue: 0.28).opacity(0.10))
    }
}


/// Which transcript text may be dragged across, and how the rest gets out.
///
/// `.textSelection(.enabled)` makes AppKit build a TextKit 2 data source for the
/// text, laying all of it out synchronously on the main thread. Over a whole
/// transcript that was a 4 s stall (Sentry TERM-MESH-3N). Selection stays on
/// text up to `maxSelectableBytes`; larger text keeps a Copy command instead,
/// as the Review Board patch pane does (`LargeTextSelectionSourceTests`).
enum TranscriptSelection {
    /// An answer of a few paragraphs fits; a pasted log or a tool dump does not.
    /// Chosen from the 4-8 KB range the Sentry analysis suggested, at its low end
    /// because up to `AgentSession.maxRenderedEntries` rows can be mounted at once.
    static let maxSelectableBytes = 4 * 1024

    /// Only the newest transcript items get a selection source at all. Each source
    /// is a TextKit object with its own layout, so 300 of them are the same cost
    /// the container-wide scope had, paid per row. Older rows copy through their
    /// context menu or "Copy Transcript". 20 is a guess that covers what is on
    /// screen while following the bottom; it has not been measured.
    static let maxSelectableItems = 20

    /// The ids, out of `ids` in display order, that may be selected.
    static func selectableItemIDs(_ ids: [UUID], limit: Int = maxSelectableItems) -> Set<UUID> {
        Set(ids.suffix(limit))
    }

    /// The same limit over the rows that can hold a source: a tool group is many
    /// rows, not one, so its children are counted individually. A collapsed group
    /// mounts none of them and takes no share.
    static func selectableLeafIDs(
        _ items: [AgentSession.TranscriptItem],
        groupIsOpen: (AgentSession.ToolGroup) -> Bool,
        limit: Int = maxSelectableItems
    ) -> Set<UUID> {
        var leaves: [UUID] = []
        for item in items {
            switch item {
            case .row(let row): leaves.append(row.id)
            case .toolGroup(let group): if groupIsOpen(group) { leaves += group.rows.map(\.id) }
            }
        }
        return selectableItemIDs(leaves, limit: limit)
    }

    /// A footer's detail fields as the plain text its Copy puts on the pasteboard.
    static func detailsText(_ details: [(String, String)]) -> String {
        details.map { "\($0.0): \($0.1)" }.joined(separator: "\n")
    }

    static func isSelectable(_ text: String, recentRow: Bool = true) -> Bool {
        recentRow && text.utf8.count <= maxSelectableBytes
    }

    /// The whole transcript as plain text, for the one copy that spans rows.
    static func plainText(of entries: [AgentSession.Entry]) -> String {
        entries.compactMap { entry -> String? in
            switch entry {
            case .said(_, let speaker, let text):
                return "\(speaker == .person ? "you" : "leader"): \(text)"
            case .answered(_, let text):
                return text
            case .thought(_, let body):
                return body.flatMap { $0.isEmpty ? nil : "thinking: \($0)" }
            case .tool(_, let call):
                // Same order the row draws: headline, the diff, then a result —
                // which `ChangeRow` shows only when the edit failed.
                var parts = ["\(call.name) \(call.headline)"]
                if let change = call.change { parts.append(AgentDiff.text(change)) }
                if let result = call.result, !result.isEmpty, call.change == nil || call.failed {
                    parts.append(result)
                }
                return parts.joined(separator: "\n")
            case .turnEnded:
                return nil
            case .notice(_, let text):
                return "! \(text)"
            }
        }.joined(separator: "\n\n")
    }

    /// How much of one block (a tool result, a code block) is laid out. A single
    /// 200 KB line with no newline makes TextKit insert one run at a time into a
    /// growing vector, which is quadratic; the 8V hang stack was inside that.
    static let maxDisplayedBytes = 32 * 1024

    /// `text` itself when it fits, else its first and last half-limit of bytes
    /// around a marker saying how much was left out. Cut on scalar boundaries.
    static func displayExcerpt(_ text: String, limit: Int = maxDisplayedBytes) -> String {
        guard text.utf8.count > limit else { return text }
        let half = limit / 2
        // By Character, so a combining mark, a ZWJ sequence or a flag is kept whole or left out.
        var head = ""
        var headBytes = 0
        for character in text {
            let width = String(character).utf8.count
            if headBytes + width > half { break }
            head.append(character)
            headBytes += width
        }
        var tail: [Character] = []
        var tailBytes = 0
        for character in text.reversed() {
            let width = String(character).utf8.count
            if tailBytes + width > half { break }
            tail.append(character)
            tailBytes += width
        }
        let omitted = text.utf8.count - headBytes - tailBytes
        return head + "\n… \(omitted / 1024) KB not shown, use copy for the full text …\n" + String(tail.reversed())
    }

    static func isTruncated(_ text: String, limit: Int = maxDisplayedBytes) -> Bool {
        text.utf8.count > limit
    }

    static func copy(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
    }
}

private struct TranscriptRowSelectableKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    fileprivate var transcriptRowSelectable: Bool {
        get { self[TranscriptRowSelectableKey.self] }
        set { self[TranscriptRowSelectableKey.self] = newValue }
    }
}

private struct TranscriptSelectable: ViewModifier {
    let text: String
    @Environment(\.transcriptRowSelectable) private var recentRow

    func body(content: Content) -> some View {
        if TranscriptSelection.isSelectable(text, recentRow: recentRow) {
            content.textSelection(.enabled)
        } else {
            content
                .textSelection(.disabled)
                .contextMenu {
                    Button("Copy") { TranscriptSelection.copy(text) }
                }
        }
    }
}

extension View {
    fileprivate func transcriptSelectable(_ text: String) -> some View {
        modifier(TranscriptSelectable(text: text))
    }
}
