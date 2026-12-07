//  PeerHostEditorView: add/edit sheet for saved remote-host profiles
//  (sidebar-first peer UX, Phase 3). Mounted from the sidebar's Remote
//  Hosts section via .sheet(item:). SwiftUI by design — the legacy
//  NSAlert connect dialogs stay untouched until Phase 4 retires them.

import AppKit
import Bonsplit
import PeerProto
import SwiftUI

/// Sheet payload: one type for both "add" and "edit" so `.sheet(item:)`
/// gets a stable identity either way.
struct PeerHostEditorContext: Identifiable {
    var profile: PeerHostProfile
    let isNew: Bool
    var id: UUID { profile.id }
}

struct PeerHostEditorView: View {
    @State private var profile: PeerHostProfile
    private let isNew: Bool
    private let onSave: (PeerHostProfile) -> Void
    private let onRepair: ((PeerHostProfile) async -> RemoteHostStore.RepairConnectionResult)?
    private let onCancel: () -> Void

    /// Text mirror of the optional Int port (empty = nil).
    @State private var portText: String
    /// KEY=VALUE per line — parsed into `profile.environment` on save.
    @State private var environmentText: String
    @State private var validationError: String?
    @State private var repairError: String?
    @State private var repairInFlight = false
    @State private var repairGeneration = 0
    @State private var repairTask: Task<Void, Never>?
    @State private var discovered: [DiscoveredPeer] = []
    /// Held for the sheet's lifetime; started/stopped with appearance.
    @State private var bonjourBrowser = PeerBonjourBrowser()

    /// Test / install flow state (the sheet's "doctor").
    ///
    /// Existing case signatures are a frozen interface contract — do not
    /// change them. The version-check states below are additive only.
    enum DoctorState: Equatable {
        case idle
        case testing
        case ok(String)              // live socket path
        case daemonMissing           // SSH fine, no term-meshd → offer install
        case appNotRunning(socket: String, version: String?)
        case relayFailed(socket: String, message: String)
        case sshFailed(String)
        case installing
        case installFailed(String)
        case diagnosing              // installed but still no socket
        case diagnosed(String)       // compact failure reason
        /// Connected, version known, and at/above the latest release.
        case okUpToDate(socket: String, version: String)
        /// Connected, version known, and behind the latest release.
        case updateAvailable(socket: String, remote: String, latest: String)
        /// Connected, but the installed version predates
        /// `PeerDaemonVersion.versionSyncFloor` — comparing it against
        /// `latest` would misreport, so this is a recommendation, not a
        /// version-ordering claim (see PeerDaemonVersion.Comparison.legacy).
        case legacyDaemon(socket: String, remote: String)
        /// Connected, but the remote version couldn't be determined
        /// (probe failed, or the latest-release lookup failed) — never
        /// blocks a successful Test result on its own.
        case okVersionUnknown(socket: String)
    }
    @State private var doctorState: DoctorState = .idle
    /// Exact endpoint chain proven by the last successful Test Relay. Kept
    /// outside DoctorState because version comparison changes that state after
    /// the handshake, while the route evidence must remain visible.
    @State private var relayTestDetails: PeerRelayTestDetails?
    @State private var showInstallConfirm = false
    @State private var showUpdateConfirm = false
    @State private var showForceReinstallConfirm = false
    /// Suppresses the Update button after one SUCCESSFUL update attempt
    /// this sheet session, even if the post-update retest still reports
    /// outdated/legacy — avoids nagging the user in a retry loop. Reset
    /// on a FAILED install (see `runInstall()`'s catch block) since a
    /// failure isn't the "still outdated after a real update" case this
    /// exists to suppress — the user should be able to just retry.
    @State private var updateAttempted = false
    /// Version drift this host would launch with, from the last Test.
    /// Empty on a consistent host — a warning shown on healthy hosts is
    /// one people stop reading.
    @State private var binaryWarnings: [String] = []
    /// Shell and shell-independent environment file measured by the last
    /// successful SSH inventory probe. Unlike warnings, healthy data remains
    /// visible because users need to know where agent credentials belong.
    @State private var binaryInventory: PeerHostDoctor.BinaryInventory?
    /// Linux control/data-plane baseline from the same host as the last Test.
    /// A relay handshake no longer paints the whole host green when its daemon
    /// control pathname has vanished.
    @State private var healthBaseline: PeerHostHealthBaseline?
    /// Hardening of the remote system unit, measured once per Test/Install.
    /// `.unknown` (user scope, no unit) renders nothing.
    @State private var hardeningStatus: PeerHostDoctor.HardeningStatus = .unknown
    /// Install/Update choice. New installs default off; a probe that finds a
    /// hardened unit turns it on so an Update keeps the existing posture.
    @State private var hardenInstall = false
    /// term-meshd processes this host keeps running while nothing points at
    /// them. Empty on Linux hosts by design (see `refreshDaemonSnapshot`).
    @State private var staleDaemons: [PeerHostDoctor.DaemonInstance] = []
    @State private var daemonSnapshot: PeerHostDoctor.DaemonSnapshot?
    @State private var showDaemonCleanupConfirm = false
    @State private var daemonCleanupBusy = false
    @State private var daemonCleanupFeedback: String?
    @State private var daemonCleanupFeedbackIsError = false
    @State private var showBinaryCleanupConfirm = false
    @State private var binaryCleanupBusy = false
    @State private var binaryCleanupFeedback: String?
    @State private var binaryCleanupFeedbackIsError = false
    /// Version reported by a binary found on the host while term-meshd
    /// itself isn't running (`.daemonMissing`). Kept out of that case's
    /// associated value since its signature must not change.
    @State private var daemonMissingVersion: String?
    /// `PeerHostKind` paired with `daemonMissingVersion` — same
    /// "kept out of the frozen case's associated value" reasoning.
    @State private var daemonMissingHostKind: PeerHostKind?
    /// Which kind of host the LAST successful version probe found —
    /// Linux term-meshd or a Mac term-mesh.app. Kept as its own @State
    /// rather than widening `.okUpToDate`/`.updateAvailable`/
    /// `.legacyDaemon`'s associated values, per the same
    /// frozen-signature discipline as `daemonMissingVersion`; every
    /// switch over `doctorState` stays untouched by this addition.
    /// Reset alongside the rest of the doctor state in
    /// `invalidateDoctorState()`.
    @State private var testedHostKind: PeerHostKind?
    /// The exact (sshTarget, port, identityFile) — as a validated
    /// `PeerHostProfile` — that the last `runTest()` actually probed.
    /// Install/Update read ONLY this, never a fresh `validatedDraft()`, so
    /// those actions always target what was tested even if the form fields
    /// changed afterward. Force Reinstall is the deliberate exception: it
    /// validates and snapshots the current Edit Host fields before launch.
    /// Cleared by `invalidateDoctorState()`; the Install/Update buttons also
    /// require it to be non-nil (see `showsUpdateButton`) as a second line of
    /// defense.
    @State private var testedDraft: PeerHostProfile?
    /// Bumped by `invalidateDoctorState()` and at the start of every
    /// `runTest()`. Each `runTest()`/`runInstall()` Task captures the
    /// value at launch and re-checks it after every `await` before
    /// touching `doctorState`/`testedDraft`/`daemonMissingVersion` — a
    /// mismatch means a newer Test or a field edit superseded this Task
    /// while it was suspended, so its result is discarded rather than
    /// written. This, not the resets in `invalidateDoctorState()`, is
    /// what actually stops a late-arriving response from clobbering a
    /// fresher state (SwiftUI state writes alone can't prevent an
    /// already-in-flight Task from waking up later and writing anyway).
    @State private var doctorGeneration = 0
    @State private var readiness: PeerHostReadiness?
    @State private var readinessError: String?
    @State private var isCheckingReadiness = false
    @State private var isCreatingProjectRoot = false
    /// True for exactly as long as the remote install/update SSH script
    /// is actually running — from `runInstall()`'s launch of
    /// `PeerHostDoctor.install` until that call returns, success or
    /// failure. A different layer from `doctorGeneration`: the generation
    /// guard discards a STALE RESULT, but does nothing about a SIDE
    /// EFFECT already under way on the remote host. Without this latch,
    /// `invalidateDoctorState()` resetting `doctorState` to `.idle`
    /// mid-install would re-enable the buttons and let the user kick off
    /// a second concurrent install script against the same host.
    /// `doctorBusy` ORs this in so Test/Install/Update stay locked until
    /// the remote script actually exits — deliberately not cancelled
    /// (the script can't be cancelled once started; refusing new actions
    /// until it finishes is the only honest guard). `invalidateDoctorState()`
    /// intentionally does NOT touch this flag: a field edit still resets
    /// the visible doctor state, but the buttons stay locked until the
    /// in-flight install/update completes.
    @State private var installInFlight = false

    /// Agent-notification stack (scripts + Claude hooks) on the host —
    /// a second doctor lane beside the daemon one, so "connected" and
    /// "notifications will actually work" are answered separately.
    /// Additive: DoctorState's frozen cases stay untouched.
    enum AgentStackState: Equatable {
        case idle
        case checking
        /// Probe answered — status says what is and isn't there.
        case status(PeerAgentStackStatus)
        case installing
        case installFailed(String)
        /// Install finished; the message is the doctor's summary line.
        case installed(String)
    }
    @State private var agentStackState: AgentStackState = .idle
    @State private var showAgentInstallConfirm = false
    /// Same latch discipline as `installInFlight`, same reason: the
    /// generation guard discards stale results, but only this keeps the
    /// buttons locked while a remote install is genuinely under way.
    @State private var agentInstallInFlight = false

    /// Fixed tag palette (one-dark hues) + nil for "no color".
    private static let colorChoices: [String?] = [
        nil, "#E06C75", "#D19A66", "#E5C07B",
        "#98C379", "#56B6C2", "#61AFEF", "#C678DD",
    ]
    /// Small curated symbol set; nil = default "network".
    private static let symbolChoices: [String?] = [
        nil, "server.rack", "desktopcomputer", "laptopcomputer",
        "cpu", "cloud", "shippingbox",
    ]

    init(context: PeerHostEditorContext,
         onSave: @escaping (PeerHostProfile) -> Void,
         onRepair: ((PeerHostProfile) async -> RemoteHostStore.RepairConnectionResult)? = nil,
         onCancel: @escaping () -> Void) {
        _profile = State(initialValue: context.profile)
        self.isNew = context.isNew
        self.onSave = onSave
        self.onRepair = onRepair
        self.onCancel = onCancel
        _portText = State(initialValue: context.profile.sshPort.map(String.init) ?? "")
        _environmentText = State(initialValue: (context.profile.environment ?? [:])
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "\n"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "Add Peer Host" : "Edit Peer Host")
                .font(.headline)

            if !discovered.isEmpty {
                discoveredChips
            }

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Name")
                    TextField(profile.sshTarget.isEmpty ? "display name" : profile.sshTarget,
                              text: $profile.displayName)
                }
                GridRow {
                    Text("SSH Target")
                    TextField("user@host or ssh-config alias", text: $profile.sshTarget)
                }
                GridRow {
                    Text("Port")
                    TextField("22 — or set in ~/.ssh/config", text: $portText)
                }
                GridRow {
                    Text("Identity File")
                    TextField("~/.ssh/id_ed25519 — or ssh-config", text: optionalBinding(\.identityFile))
                }
                GridRow {
                    Text("Remote Socket")
                    TextField("leave empty to auto-detect", text: $profile.remoteSocket)
                }
                GridRow {
                    Text("Projects Under")
                    // Where this machine keeps its checkouts. With it, a
                    // project's directory over there is predictable — the root
                    // and the project's own folder name — which is the same
                    // guess a person makes, and it answers the first time,
                    // before there is anything to remember.
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            TextField("/app/projects — optional", text: optionalBinding(\.projectRootPath))
                            Button(isCheckingReadiness ? "Checking…" : "Check Host") {
                                Task { await checkReadiness() }
                            }
                            .disabled(isCheckingReadiness || profile.sshTarget.isEmpty)
                            .help("Ask the machine whether this directory exists and which agent CLIs it has")
                        }
                        readinessSummary
                    }
                }
                GridRow {
                    Text("Environment")
                    // KEY=VALUE per line, the same shape the CLI-profile
                    // editor uses. Applied to everything term-mesh runs on
                    // this machine: agent and leader launches, project setup
                    // scripts. This is where the IS_SANDBOX=1 kind of
                    // per-machine truth lives, instead of a hand-made
                    // systemd drop-in on each box.
                    VStack(alignment: .leading, spacing: 4) {
                        TextEditor(text: $environmentText)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(height: 52)
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                            )
                            .accessibilityLabel("Environment variables, one KEY=VALUE per line")
                        // PATH says "also look here" rather than "use exactly
                        // this": term-mesh keeps its own baseline ahead of
                        // whatever a host configures, so the CLIs it installs
                        // stay reachable and cannot be shadowed. Spelling that
                        // out here is what stops the `PATH=$PATH:/opt/foo/bin`
                        // attempt — nothing is being replaced, so there is
                        // nothing to preserve, and `$PATH` would arrive as
                        // four literal characters.
                        Text("KEY=VALUE per line — set for agent launches and project setup on this machine")
                            .font(.system(size: 9))
                            .foregroundColor(Color.secondary.opacity(0.8))
                        Text("PATH adds directories to search after the defaults — "
                             + "list them plainly (/opt/foo/bin:$HOME/bin), without $PATH")
                            .font(.system(size: 9))
                            .foregroundColor(Color.secondary.opacity(0.8))
                    }
                }
                GridRow {
                    Text("Color")
                    colorSwatches
                }
                GridRow {
                    Text("Icon")
                    symbolPicker
                }
            }
            .font(.system(size: 12))
            .disabled(repairInFlight)

            if let validationError {
                Text(validationError)
                    .font(.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let repairError {
                Label(repairError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            doctorStatusLine
            relayRouteStatusLine
            healthBaselineLine
            hardeningStatusLine

            agentEnvironmentStatusLine
            agentStackStatusLine
            binaryWarningLines
            staleDaemonLine
            cleanupFeedbackLines

            if showsInstallButton || showsUpdateButton || showsForceReinstallButton {
                Toggle(isOn: $hardenInstall) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "Service Hardening")
                        Text("Relay shells get read-only /usr and /etc and no sudo. Root installs only.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.checkbox)
                .disabled(doctorBusy)
            }

            HStack {
                Button("Test Relay", action: runTest)
                    .disabled(doctorBusy
                              || profile.sshTarget.trimmingCharacters(in: .whitespaces).isEmpty)
                    .help("Open the SSH tunnel and complete a peer protocol handshake")
                if showsInstallButton {
                    Button("Install term-meshd…") { showInstallConfirm = true }
                        .disabled(doctorBusy)
                }
                if showsUpdateButton {
                    Button("Update term-meshd…") { showUpdateConfirm = true }
                        .disabled(doctorBusy)
                }
                if showsForceReinstallButton {
                    Button("Reinstall term-meshd…") { showForceReinstallConfirm = true }
                        .disabled(doctorBusy
                                  || profile.sshTarget.trimmingCharacters(in: .whitespaces).isEmpty)
                        .help("Force-install the latest Linux release without requiring a successful Test Relay")
                }
                if showsAgentInstallButton {
                    Button("Set up notifications…") { showAgentInstallConfirm = true }
                        .disabled(doctorBusy)
                }
                if !staleDaemons.isEmpty {
                    Button("Clean Up Daemons…") { showDaemonCleanupConfirm = true }
                        .disabled(doctorBusy)
                        .help("Stop detached term-meshd processes and their unreachable agent children")
                }
                if !isNew, onRepair != nil {
                    Button("Repair Connection") { validateAndRepair() }
                        .disabled(doctorBusy || repairInFlight)
                        .help("Verify the remote peer owner, repair it when safe, then reconnect")
                }
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save", action: validateAndSave)
                    .keyboardShortcut(.defaultAction)
                    .disabled(repairInFlight
                              || profile.sshTarget.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear {
            bonjourBrowser.start { peers in
                discovered = peers
            }
            refreshHardeningOnOpen()
        }
        .onDisappear {
            bonjourBrowser.stop()
            invalidateRepairState()
        }
        // A stale doctorState/testedDraft is worse than none: any edit to
        // a field the doctor actually probes invalidates the last Test so
        // Install/Update can never fire against a since-changed target.
        .onChange(of: profile.sshTarget) { invalidateDoctorState() }
        .onChange(of: portText) { invalidateDoctorState() }
        .onChange(of: profile.identityFile) { invalidateDoctorState() }
        .onChange(of: profile.remoteSocket) { invalidateRepairState() }
        .confirmationDialog(
            "Install term-meshd on \"\(profile.sshTarget)\"?",
            isPresented: $showInstallConfirm
        ) {
            Button("Install") { runInstall() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Runs the official install script over SSH. The daemon and its panes run as the SSH account; existing sessions on this host are terminated.")
        }
        .confirmationDialog(
            "Update term-meshd on \"\(profile.sshTarget)\"?",
            isPresented: $showUpdateConfirm
        ) {
            Button("Update") {
                updateAttempted = true
                runInstall()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Updating restarts the remote daemon and terminates all sessions on this host.")
        }
        .confirmationDialog(
            "Reinstall term-meshd on \"\(profile.sshTarget)\"?",
            isPresented: $showForceReinstallConfirm
        ) {
            // No `updateAttempted = true` here, unlike the Update flow:
            // this button exists to be repeatable (see
            // `showsForceReinstallButton`).
            Button("Reinstall", role: .destructive) { runForceReinstall() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Runs the official install script over SSH whatever version this host reports. The daemon and its panes run as the SSH account; all sessions on this host are terminated.")
        }
        .confirmationDialog(
            "Set up agent notifications on \"\(profile.sshTarget)\"?",
            isPresented: $showAgentInstallConfirm
        ) {
            Button("Set Up") { runAgentStackInstall() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Copies agent-notify.sh and agent-title.sh to ~/.local/bin and, when Claude Code is installed there, wires its Notification and Stop hooks (existing settings are backed up).")
        }
        .confirmationDialog(
            staleDaemons.count == 1
                ? "Stop 1 unused term-meshd process on \"\(profile.sshTarget)\"?"
                : "Stop \(staleDaemons.count) unused term-meshd processes on \"\(profile.sshTarget)\"?",
            isPresented: $showDaemonCleanupConfirm
        ) {
            Button("Stop", role: .destructive) { runDaemonCleanup() }
            Button("Cancel", role: .cancel) {}
        } message: {
            // Name the exact processes: this ends something on another
            // machine, and "some daemons" is not a thing anyone can agree to.
            Text(
                "Stops \(staleDaemonPidSummary) and their unreachable agent children. "
                    + "The daemon that owns the verified Project route is protected."
            )
        }
        .confirmationDialog(
            shadowedBinaryCandidates.count == 1
                ? "Archive 1 old binary on \"\(profile.sshTarget)\"?"
                : "Archive \(shadowedBinaryCandidates.count) old binaries on \"\(profile.sshTarget)\"?",
            isPresented: $showBinaryCleanupConfirm
        ) {
            Button("Archive Old Binaries") { runBinaryCleanup() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Moves only HOME-owned shadowed copies into ~/.term-mesh/cleanup-backups. "
                    + "The binaries currently selected by PATH are unchanged."
            )
        }
    }

    @ViewBuilder
    private var staleDaemonLine: some View {
        if !staleDaemons.isEmpty {
            Label(staleDaemonMessage, systemImage: "xmark.bin")
                .font(.caption).foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Operation results outlive the warning that offered the action. A
    /// successful cleanup normally removes that warning; hiding its result at
    /// the same moment made partial failures look like success.
    @ViewBuilder
    private var cleanupFeedbackLines: some View {
        if let daemonCleanupFeedback {
            Label(
                daemonCleanupFeedback,
                systemImage: daemonCleanupFeedbackIsError
                    ? "exclamationmark.triangle" : "checkmark.circle"
            )
            .font(.caption2)
            .foregroundStyle(daemonCleanupFeedbackIsError ? Color.orange : Color.green)
            .fixedSize(horizontal: false, vertical: true)
        }
        if let binaryCleanupFeedback {
            Label(
                binaryCleanupFeedback,
                systemImage: binaryCleanupFeedbackIsError
                    ? "exclamationmark.triangle" : "checkmark.circle"
            )
            .font(.caption)
            .foregroundStyle(binaryCleanupFeedbackIsError ? Color.orange : Color.green)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var staleDaemonPidSummary: String {
        staleDaemons.map { daemon in
            daemon.elapsed.isEmpty ? "pid \(daemon.pid)" : "pid \(daemon.pid) (up \(daemon.elapsed))"
        }.joined(separator: ", ")
    }

    private var staleDaemonMessage: String {
        let lead = staleDaemons.count == 1
            ? "1 term-meshd process is detached from every live socket"
            : "\(staleDaemons.count) term-meshd processes are detached from every live socket"
        return "\(lead) — \(staleDaemonPidSummary). "
            + "They outlived the app route that started them."
    }

    /// Ends exactly the pids the dialog named, then re-probes so the row
    /// reflects what actually happened rather than what was requested.
    private func runDaemonCleanup() {
        guard let draft = testedDraft, !staleDaemons.isEmpty else { return }
        let daemons = staleDaemons
        let pids = daemons.map(\.pid)
        let gen = doctorGeneration
        daemonCleanupBusy = true
        daemonCleanupFeedback = nil
        Task {
            defer { daemonCleanupBusy = false }
            do {
                let killed = try await PeerHostDoctor.terminateDaemons(
                    sshTarget: draft.sshTarget, port: draft.sshPort,
                    identityFile: draft.identityFile, daemons: daemons
                )
                guard gen == doctorGeneration else { return }
                daemonCleanupFeedbackIsError = killed.count != pids.count
                daemonCleanupFeedback = killed.count == pids.count
                    ? "Stopped \(killed.count) unused daemon process(es)."
                    : "Stopped \(killed.count) of \(pids.count). A daemon still has a client or did not finish graceful shutdown."
                RemoteWorkLog.info(
                    "Stopped \(killed.count) of \(pids.count) detached term-meshd process(es) on \(draft.sshTarget)"
                )
                let refreshed = await refreshDaemonSnapshot(draft: draft, gen: gen)
                if gen == doctorGeneration, !refreshed {
                    daemonCleanupFeedbackIsError = true
                    daemonCleanupFeedback? += " Could not refresh daemon status; run Test Relay again."
                }
            } catch {
                guard gen == doctorGeneration else { return }
                daemonCleanupFeedbackIsError = true
                daemonCleanupFeedback = "Cleanup failed: \(error.localizedDescription)"
                RemoteWorkLog.error(
                    "Daemon cleanup failed on \(draft.sshTarget): \(error.localizedDescription)"
                )
            }
        }
    }

    private var shadowedBinaryCandidates: [PeerHostDoctor.BinaryEntry] {
        binaryInventory.map(PeerHostDoctor.shadowedBinaryCleanupCandidates) ?? []
    }

    private func runBinaryCleanup() {
        guard let draft = testedDraft else { return }
        let candidates = shadowedBinaryCandidates
        guard !candidates.isEmpty else { return }
        let gen = doctorGeneration
        binaryCleanupBusy = true
        binaryCleanupFeedback = nil
        Task {
            defer { binaryCleanupBusy = false }
            do {
                let result = try await PeerHostDoctor.archiveShadowedBinaries(
                    sshTarget: draft.sshTarget,
                    port: draft.sshPort,
                    identityFile: draft.identityFile,
                    candidates: candidates
                )
                guard gen == doctorGeneration else { return }
                let unresolved = result.protected.count + result.changed.count
                    + result.missing.count + result.failed.count
                binaryCleanupFeedbackIsError = unresolved > 0
                binaryCleanupFeedback = unresolved == 0
                    ? "Archived \(result.archived.count) old binary copy/copies."
                    : "Archived \(result.archived.count); kept \(unresolved) because the file changed, moved, or failed validation."
                RemoteWorkLog.info(
                    "Archived \(result.archived.count) of \(candidates.count) old binary copy/copies on \(draft.sshTarget)"
                )
                if !result.archived.isEmpty {
                    let refreshed = await refreshBinaryInventory(draft: draft, gen: gen)
                    if gen == doctorGeneration, !refreshed {
                        binaryCleanupFeedbackIsError = true
                        binaryCleanupFeedback? += " Could not refresh binary status; run Test Relay again."
                    }
                }
            } catch {
                guard gen == doctorGeneration else { return }
                binaryCleanupFeedbackIsError = true
                binaryCleanupFeedback = "Could not archive old binaries: \(error.localizedDescription)"
                RemoteWorkLog.error(
                    "Could not archive old binaries on \(draft.sshTarget): \(error.localizedDescription)"
                )
            }
        }
    }

    private var doctorBusy: Bool {
        Self.doctorActionsBusy(
            doctorState: doctorState,
            installInFlight: installInFlight,
            agentInstallInFlight: agentInstallInFlight,
            daemonCleanupBusy: daemonCleanupBusy,
            binaryCleanupBusy: binaryCleanupBusy,
            repairInFlight: repairInFlight
        )
    }

    /// One mutual-exclusion gate for every doctor action. Cleanup latches are
    /// independent of `doctorGeneration`: editing a field may invalidate a
    /// result, but it cannot make a remote side effect stop being in flight.
    static func doctorActionsBusy(
        doctorState: DoctorState,
        installInFlight: Bool,
        agentInstallInFlight: Bool,
        daemonCleanupBusy: Bool,
        binaryCleanupBusy: Bool,
        repairInFlight: Bool = false
    ) -> Bool {
        if installInFlight || agentInstallInFlight
            || daemonCleanupBusy || binaryCleanupBusy || repairInFlight { return true }
        switch doctorState {
        case .testing, .installing, .diagnosing: return true
        default: return false
        }
    }

    /// Offered when the last probe answered and found something missing;
    /// requires the tested target for the same reason Install/Update do.
    private var showsAgentInstallButton: Bool {
        guard testedDraft != nil else { return false }
        switch agentStackState {
        case .status(let status): return !status.isComplete
        case .installFailed: return true
        default: return false
        }
    }

    /// Shown for `.updateAvailable`/`.legacyDaemon`, suppressed after one
    /// update attempt this session (see `updateAttempted`), and only
    /// when there's an actual tested target to act on (`testedDraft`) —
    /// belt-and-suspenders alongside the generation guard in `runInstall`.
    /// Also suppressed for a Mac host (`testedHostKind == .app`):
    /// `PeerHostDoctor.install` only knows how to run the Linux install
    /// script, which is a guaranteed failure over SSH to a Mac (its
    /// `uname` guard dies immediately) — the doctor status line's
    /// `doctorMessageWithMacHint` covers that case with manual-update
    /// copy instead of a button that can't work (1st-scope decision;
    /// remote-automated Mac update is a later candidate).
    private var showsUpdateButton: Bool {
        guard !updateAttempted, testedDraft != nil, testedHostKind != .app else { return false }
        switch doctorState {
        case .updateAvailable, .legacyDaemon: return true
        default: return false
        }
    }

    /// The install script is Linux-only, so a host known to be a Mac never
    /// gets this button. An UNKNOWN kind still does.
    ///
    /// That asymmetry is deliberate, and it is the difference between the two
    /// install actions. `.daemonMissing` already means SSH answered and no
    /// daemon is serving — installing one is the whole remedy, and it is the
    /// only remedy on offer. Requiring a confirmed `.daemon` here would hand
    /// the OS probe a veto over the primary path: `checkHostKind` is a second
    /// SSH round trip that can time out, or return output whose sentinel is
    /// buried by an unusual MOTD, and a nil from it would leave a plain Linux
    /// host with no install button at all. Reinstall cannot cover for it
    /// either, since that one does require `.daemon`.
    ///
    /// So unknown offers the action and lets the install script answer: on a
    /// non-Linux host it fails and says so, which is recoverable. A missing
    /// button is not.
    private var showsInstallButton: Bool {
        Self.shouldShowInstallButton(
            hasTestedDraft: testedDraft != nil,
            hostKind: daemonMissingHostKind,
            doctorState: doctorState
        )
    }

    static func shouldShowInstallButton(
        hasTestedDraft: Bool,
        hostKind: PeerHostKind?,
        doctorState: DoctorState
    ) -> Bool {
        guard hasTestedDraft, hostKind != .app else { return false }
        if case .daemonMissing = doctorState { return true }
        return false
    }

    /// The version-independent escape hatch. An existing saved host offers it
    /// before Test Relay, which is the important recovery case: a broken
    /// daemon must not have to pass its own health check before it can be
    /// replaced. Once tested, the existing Linux/Mac guard still applies.
    ///
    /// Every other install action is gated on a version claim, and those
    /// claims fail in ordinary ways — an exhausted GitHub API budget
    /// answers 403 for the rest of the hour, which lands the sheet on
    /// `.okVersionUnknown` and takes Install AND Update off the screen
    /// while the host sits several releases behind. `.relayFailed` is the
    /// same shape from the other side: reachable host, handshake refused,
    /// often precisely because the daemon is too old to speak the current
    /// protocol — the one case where reinstalling is the whole fix and
    /// nothing offered it.
    ///
    /// After a Test, shown only for a confirmed Linux host and only when no
    /// Update action is on screen. Before a Test, Edit Host exposes it as the
    /// explicit recovery path. Deliberately NOT suppressed by
    /// `updateAttempted`: "force" that works once is not a force.
    private var showsForceReinstallButton: Bool {
        Self.shouldShowForceReinstallButton(
            isNew: isNew,
            hasTestedDraft: testedDraft != nil,
            hostKind: testedHostKind ?? daemonMissingHostKind,
            showsUpdateButton: showsUpdateButton,
            doctorState: doctorState
        )
    }

    static func shouldShowForceReinstallButton(
        isNew: Bool,
        hasTestedDraft: Bool,
        hostKind: PeerHostKind?,
        showsUpdateButton: Bool,
        doctorState: DoctorState
    ) -> Bool {
        guard !isNew, !showsUpdateButton else { return false }
        // Edit Host is itself the recovery surface. Before any probe, the
        // official installer is the OS/account authority and rejects a
        // non-Linux target without changing it.
        if !hasTestedDraft, case .idle = doctorState { return true }
        // A Mac host serves the peer from the app bundle, while unknown is
        // deliberately not assumed to be Linux. Both would make the bundled
        // Linux installer a guaranteed or unbounded failure.
        guard hasTestedDraft, hostKind == .daemon else { return false }
        switch doctorState {
        // `.daemonMissing` has its own Install button; the rest of these
        // are states where SSH answered and there is something installed
        // (or half-installed) worth replacing.
        case .ok, .okUpToDate, .okVersionUnknown, .updateAvailable,
             .legacyDaemon, .relayFailed, .installFailed, .diagnosed:
            return true
        case .idle, .testing, .daemonMissing, .appNotRunning,
             .installing, .diagnosing, .sshFailed:
            return false
        }
    }

    @ViewBuilder
    private var doctorStatusLine: some View {
        switch doctorState {
        case .idle:
            EmptyView()
        case .testing:
            Label("Testing SSH tunnel and peer handshake…", systemImage: "ellipsis.circle")
                .font(.caption).foregroundColor(.secondary)
        case .ok(let path):
            Label("Relay ready — peer handshake succeeded via \(path)",
                  systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundColor(.green)
        case .daemonMissing:
            VStack(alignment: .leading, spacing: 2) {
                Label(daemonMissingStatusText,
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundColor(.orange)
                macManualUpdateHint
            }
        case .appNotRunning(let socket, let version):
            VStack(alignment: .leading, spacing: 2) {
                Label(
                    "term-mesh\(version.map { " v\(displayVersion($0))" } ?? "") is installed but not running",
                    systemImage: "power"
                )
                .font(.caption)
                .foregroundColor(.orange)
                Text("Launch term-mesh on this Mac. The socket at \(socket) is stale and has no listener.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .okUpToDate(_, let version):
            Label("\(serverLabel) v\(displayVersion(version)) — up to date", systemImage: "checkmark.seal")
                .font(.caption).foregroundColor(.green)
        case .updateAvailable(_, let remote, let latest):
            doctorMessageWithMacHint(
                "Update available: \(serverLabel) v\(displayVersion(remote)) → v\(displayVersion(latest))",
                systemImage: "arrow.up.circle"
            )
        case .legacyDaemon(_, let remote):
            doctorMessageWithMacHint(
                "Legacy \(serverLabel) (v\(displayVersion(remote))) — update recommended (version reporting predates v\(displayVersion(PeerDaemonVersion.versionSyncFloor)))",
                systemImage: "exclamationmark.arrow.circlepath"
            )
        case .okVersionUnknown(let path):
            VStack(alignment: .leading, spacing: 2) {
                Label("Relay ready via \(path) — server version unknown",
                      systemImage: "questionmark.circle")
                    .font(.caption).foregroundColor(.secondary)
                macManualUpdateHint
            }
        case .relayFailed(let socket, let message):
            VStack(alignment: .leading, spacing: 2) {
                Label("Relay failed after finding \(socket)",
                      systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.caption).foregroundColor(.red)
                Text(message)
                    .font(.caption2).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                macManualUpdateHint
            }
        case .sshFailed(let msg):
            Label("SSH failed: \(msg)", systemImage: "xmark.circle.fill")
                .font(.caption).foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
        case .installing:
            Label("Installing term-meshd (downloads the release binary)…",
                  systemImage: "arrow.down.circle")
                .font(.caption).foregroundColor(.secondary)
        case .installFailed(let msg):
            Label("Install failed: \(msg)", systemImage: "xmark.circle.fill")
                .font(.caption).foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
        case .diagnosing:
            Label("Installed, verifying daemon…", systemImage: "stethoscope")
                .font(.caption).foregroundColor(.secondary)
        case .diagnosed(let reason):
            Label("Installed but the daemon won't run: \(reason)",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var relayRouteStatusLine: some View {
        if let details = relayTestDetails {
            VStack(alignment: .leading, spacing: 3) {
                Label(
                    Self.relayRouteSummary(details),
                    systemImage: details.routeVerified
                        ? "point.3.connected.trianglepath.dotted"
                        : "exclamationmark.triangle"
                )
                .font(.caption)
                .foregroundStyle(
                    details.routeVerified
                        ? Color.green : Color.red
                )

                relayRouteRow("Configured", details.configuredSocket ?? "Auto-detect")
                relayRouteRow(
                    "Discovered",
                    Self.relayDiscoveredValue(details)
                )
                relayRouteRow(
                    details.connectedVerified ? "Connected" : "Attempted",
                    details.connectedSocket
                )
                if details.connectedVerified {
                    relayRouteRow(
                        "Session owner",
                        details.sessionOwnerSocket ?? "No redirect (connected endpoint)"
                    )
                    relayRouteRow(
                        "Server",
                        "\(details.hostDisplayName) · v\(displayVersion(details.hostAppVersion))"
                    )
                }
                if let role = Self.relayEndpointRole(details, hostKind: testedHostKind) {
                    relayRouteRow("Shows", Self.relayEndpointRoleSummary(role))
                    if case .daemonBehindApp(let appSocket) = role {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(
                                "This connects to the Mac's daemon directly, so the panes in its app windows are not visible here."
                                    + " Connect to the app instead; projects still reach the daemon through it.",
                                systemImage: "exclamationmark.triangle"
                            )
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            Button("Use the App Connection") {
                                profile.remoteSocket = ""
                                runTest()
                            }
                            .controlSize(.small)
                            .disabled(doctorBusy)
                            .help("Clear Remote Socket so auto-detect picks \(appSocket), then test again. Save to keep it.")
                        }
                    }
                }
                if let ownerPID = relayOwnerPID(details: details) {
                    relayRouteRow("Owner PID", String(ownerPID))
                }
                if relayOwnerIsAmbiguous(details: details) {
                    Label(
                        "Cleanup paused for this route — the current listener PID could not be proven. Re-run Test Relay or restart the host app.",
                        systemImage: "exclamationmark.shield"
                    )
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                }

                if details.sessionOwnerVerified,
                   let owner = details.sessionOwnerSocket,
                   owner != details.connectedSocket {
                    // Says where the projects end up, not just that the route
                    // resolved. The old wording was accurate about the wiring
                    // and silent about the consequence, so a host whose
                    // projects live on the second socket still read as a host
                    // with no projects.
                    Label(
                        "Projects on this host run on its daemon, not the socket above."
                            + " They are listed under this host in the sidebar.",
                        systemImage: "checkmark.circle"
                    )
                    .font(.caption2)
                    .foregroundStyle(.green)
                    .fixedSize(horizontal: false, vertical: true)
                }

                ForEach(Self.relayRouteWarnings(details), id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Test Relay route details")
        }
    }

    nonisolated static func relayDiscoveredValue(_ details: PeerRelayTestDetails) -> String {
        guard let socket = details.discoveredSocket else {
            return "No default socket found"
        }
        switch details.discoveredVerified {
        case true: return socket + " (reachable)"
        case false: return socket + " (handshake failed)"
        case nil: return socket + " (not tested)"
        }
    }

    nonisolated static func relayRouteSummary(_ details: PeerRelayTestDetails) -> String {
        guard details.connectedVerified else {
            return "Peer handshake failed at the attempted socket"
        }
        return details.sessionOwnerVerified
            ? "Relay route verified end to end"
            : "Connected endpoint answered, but session owner did not"
    }

    @ViewBuilder
    private func relayRouteRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label + ":")
                .foregroundStyle(.secondary)
                .frame(width: 82, alignment: .trailing)
            Text(value)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        }
        .font(.system(.caption2, design: .monospaced))
    }

    private func relayOwnerPID(details: PeerRelayTestDetails) -> Int? {
        let wanted = details.sessionOwnerSocket ?? details.connectedSocket
        let matches = daemonSnapshot?.daemons.filter { $0.sockets.contains(wanted) } ?? []
        return verifiedRelayOwnerPIDs(details: details).first
            ?? matches.first(where: {
                $0.existingSockets.contains(wanted)
            })?.pid
            ?? matches.first?.pid
    }

    /// Cleanup protection uses only strong ownership evidence. A pathname can
    /// appear in old and new daemon generations during rebind; protecting
    /// every match would make the exact same-path garbage impossible to find.
    private func verifiedRelayOwnerPIDs(details: PeerRelayTestDetails) -> Set<Int> {
        guard details.sessionOwnerVerified else { return [] }
        let wanted = details.sessionOwnerSocket ?? details.connectedSocket
        let matches = daemonSnapshot?.daemons.filter { $0.sockets.contains(wanted) } ?? []
        let exact = matches.filter { $0.currentListenerSockets.contains(wanted) }
        if exact.count == 1 { return [exact[0].pid] }
        // No exact kernel owner, or contradictory owners: fail closed for the
        // whole same-path group. The UI explains why cleanup is paused.
        return Set(matches.map(\.pid))
    }

    private func relayOwnerIsAmbiguous(details: PeerRelayTestDetails) -> Bool {
        guard details.sessionOwnerVerified else { return false }
        let wanted = details.sessionOwnerSocket ?? details.connectedSocket
        let matches = daemonSnapshot?.daemons.filter { $0.sockets.contains(wanted) } ?? []
        guard matches.count > 1 else { return false }
        return matches.filter { $0.currentListenerSockets.contains(wanted) }.count != 1
    }

    /// What a viewer gets from the endpoint Test Relay connected to.
    ///
    /// A socket path does not say whether it belongs to a Mac app or to a
    /// daemon, and pinning the wrong one still connects: it just shows a
    /// different set of panes. The Hello answers it instead — an app names
    /// its daemon as session owner, a daemon names itself or nobody.
    enum RelayEndpointRole: Equatable {
        /// A Mac app: its window panes, with projects redirected to its daemon.
        case macApp
        /// A Mac's daemon reached directly while that Mac's app is running at
        /// `appSocket`: the app's window panes are missing.
        case daemonBehindApp(appSocket: String)
        /// A daemon serving its own sessions: a Linux host, or a Mac daemon
        /// reached while no app on that Mac claims it.
        case daemonHost
    }

    nonisolated static func relayEndpointRole(
        _ details: PeerRelayTestDetails,
        hostKind: PeerHostKind?
    ) -> RelayEndpointRole? {
        guard details.connectedVerified else { return nil }
        if let owner = details.sessionOwnerSocket, owner != details.connectedSocket {
            return .macApp
        }
        if let discovered = details.discoveredSocket,
           discovered != details.connectedSocket,
           details.discoveredVerified == true,
           details.discoveredSessionOwnerSocket == details.connectedSocket {
            return .daemonBehindApp(appSocket: discovered)
        }
        // A daemon names its own socket as session owner. `hostKind` only
        // reports the OS, so without this a Mac daemon that outlived its app
        // would read as the app.
        if details.sessionOwnerSocket == details.connectedSocket {
            return .daemonHost
        }
        switch hostKind {
        case .app: return .macApp
        case .daemon: return .daemonHost
        case nil: return nil
        }
    }

    static func relayEndpointRoleSummary(_ role: RelayEndpointRole) -> String {
        switch role {
        case .macApp: return "Mac app — its window panes and projects"
        case .daemonBehindApp: return "Mac daemon only — app window panes missing"
        case .daemonHost: return "Daemon — the sessions it holds"
        }
    }

    nonisolated static func relayRouteWarnings(_ details: PeerRelayTestDetails) -> [String] {
        var warnings: [String] = []
        if let configured = details.configuredSocket, configured != details.connectedSocket {
            warnings.append("Configured socket was not the endpoint that answered")
        }
        // The role line already says what the alternate socket is and why
        // it matters; the generic path-mismatch lines would only restate it.
        if case .daemonBehindApp = relayEndpointRole(details, hostKind: nil) {
            return warnings
        }
        if let discovered = details.discoveredSocket, discovered != details.connectedSocket {
            warnings.append("Auto-detection found a different socket than the configured route")
            if details.discoveredVerified == true {
                warnings.append("The alternate socket is reachable but was not substituted")
            } else if details.discoveredVerified == false {
                warnings.append("The alternate socket also failed its peer handshake")
            }
        }
        return warnings
    }

    /// Version drift, one line each. Silent on a consistent host.
    ///
    /// Worth surfacing here rather than only in the log: this is the screen
    /// someone is already on when they ask "why is this host behaving
    /// strangely", and the answer — it launches a different binary than the
    /// one you installed — is invisible everywhere else.
    @ViewBuilder
    private var binaryWarningLines: some View {
        if !binaryWarnings.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(binaryWarnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                        .font(.caption).foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !shadowedBinaryCandidates.isEmpty {
                    Button(binaryCleanupBusy ? "Archiving…" : "Archive Old Binaries…") {
                        showBinaryCleanupConfirm = true
                    }
                    .controlSize(.small)
                    .disabled(binaryCleanupBusy || doctorBusy)
                    .help("Move HOME-owned shadowed binaries into a recoverable backup")
                }
            }
        }
    }

    @ViewBuilder
    private var hardeningStatusLine: some View {
        switch hardeningStatus {
        case .hardened:
            Label("Hardened: /usr and /etc are read-only in relay shells, sudo unavailable",
                  systemImage: "lock.shield")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .notHardened:
            Label("Not hardened", systemImage: "lock.open")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .unknown:
            EmptyView()
        }
    }

    @ViewBuilder
    private var healthBaselineLine: some View {
        if let health = healthBaseline {
            if health.hostKind == .app {
                let detail = "GUI PID \(health.appPID.map(String.init) ?? "none") · FD \(health.appFDCount) · peer sessions \(health.peerSessionCount)"
                let route = health.daemonPeerReachable && health.listenerStatus != .healthy
                    ? "daemon reachable / GUI listener \(health.listenerStatus.rawValue)"
                    : "GUI listener \(health.listenerStatus.rawValue)"
                Label("\(route) · \(detail)", systemImage: health.verdict == .healthy ? "checkmark.shield" : "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(health.verdict == .healthy ? .green : .orange)
                    .fixedSize(horizontal: false, vertical: true)
                if !health.lastPeerServerFailure.isEmpty {
                    Text("last peer failure: \(health.lastPeerServerFailure)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if health.connectThenEOFCount > 0 || health.connectThenTimeoutCount > 0 || health.acceptFDPressureCount > 0 {
                    Text("listener evidence: EOF \(health.connectThenEOFCount) · timeout \(health.connectThenTimeoutCount) · FD pressure \(health.acceptFDPressureCount)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                switch health.verdict {
            case .healthy:
                Label(
                    "Host healthy — peer and daemon control planes respond; no relay faults in 5 min",
                    systemImage: "checkmark.shield"
                )
                .font(.caption).foregroundStyle(.green)
            case .degraded:
                Label(
                    "Host degraded — relay lag \(health.relayLagCount), recovery \(health.resumeHealCount) in 5 min",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            case .unhealthy:
                Label(
                    "Host unhealthy — \(health.unhealthyReasons.joined(separator: "; "))",
                    systemImage: "xmark.shield"
                )
                .font(.caption).foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            case .unknown:
                Label(
                    health.controlRPC == .probeUnavailable
                        ? "Host control probe unavailable — tm-agent was not found"
                        : "Host health baseline unavailable",
                    systemImage: "questionmark.circle"
                )
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var agentEnvironmentStatusLine: some View {
        if let inventory = binaryInventory,
           let shell = inventory.agentShell {
            VStack(alignment: .leading, spacing: 2) {
                Label("Agent shell: \(shell)", systemImage: "terminal")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                let path = inventory.agentEnvironmentPath
                    ?? "~/.config/term-mesh/agent-env"
                Text(inventory.agentEnvironmentFileExists == true
                     ? "Secrets: \(path) — configured"
                     : "Secrets: \(path) — not created")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(inventory.agentEnvironmentFileExists == true
                                     ? Color.secondary : Color.orange)
                    .textSelection(.enabled)
                Text("Change the account shell with chsh. New agents use it; restart existing agents after a change.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The agent-stack lane, rendered beneath the daemon status line.
    /// Silent until a Test has run — the whole point is answering "will
    /// an agent in a pane on this host actually notify me", which only
    /// makes sense against a reachable host.
    @ViewBuilder
    private var agentStackStatusLine: some View {
        switch agentStackState {
        case .idle:
            EmptyView()
        case .checking:
            Label("Checking agent notification setup…", systemImage: "ellipsis.circle")
                .font(.caption).foregroundColor(.secondary)
        case .status(let status):
            if status.isComplete {
                Label(agentStackCompleteText(status), systemImage: "bell.badge")
                    .font(.caption).foregroundColor(.green)
            } else {
                Label(agentStackMissingText(status), systemImage: "bell.slash")
                    .font(.caption).foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .installing:
            Label("Setting up agent notifications…", systemImage: "arrow.down.circle")
                .font(.caption).foregroundColor(.secondary)
        case .installFailed(let msg):
            Label("Notification setup failed: \(msg)", systemImage: "xmark.circle.fill")
                .font(.caption).foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
        case .installed(let summary):
            Label("Agent notifications set up — \(summary)", systemImage: "bell.badge")
                .font(.caption).foregroundColor(.green)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func agentStackCompleteText(_ status: PeerAgentStackStatus) -> String {
        status.hasClaude
            ? "Agent notifications ready — scripts installed, Claude hooks wired"
            : "Agent notification scripts installed (no claude on this host)"
    }

    private func agentStackMissingText(_ status: PeerAgentStackStatus) -> String {
        var missing: [String] = []
        if !status.scriptsInstalled { missing.append("scripts not installed") }
        if status.hasClaude && !status.hooksWired { missing.append("Claude hooks not wired") }
        // python3 gates the Claude-hook path specifically (isComplete
        // requires it whenever claude is present), so it belongs in the
        // missing list itself — not as a trailing aside — when claude is
        // there. Otherwise it's advisory only.
        if !status.hasPython3 {
            if status.hasClaude {
                missing.append("python3 missing (required for Claude hooks)")
            } else if missing.isEmpty {
                missing.append("python3 missing (needed for notifications)")
            }
        }
        let detail = missing.isEmpty ? "setup incomplete" : missing.joined(separator: ", ")
        return "Agent notifications: " + detail
    }

    /// `.daemonMissing`'s base copy, plus (when a binary was found on the
    /// host despite the daemon not running) the version it reports and
    /// which kind of host reported it.
    private var daemonMissingStatusText: String {
        guard let version = daemonMissingVersion else {
            return "SSH OK, but no peer server was found on the host."
        }
        let label = daemonMissingHostKind == .app ? "term-mesh app" : "term-meshd"
        let verb = daemonMissingHostKind == .app
            ? "is installed, but its peer socket is not running"
            : "is installed but not running"
        return "SSH OK, \(label) v\(displayVersion(version)) \(verb) on the host."
    }

    /// "term-meshd" for a Linux host, "term-mesh app" for a Mac host —
    /// tracks whichever `testedHostKind` the last successful probe
    /// found. Falls back to "term-meshd" when the kind isn't known yet
    /// (shouldn't happen once a version is known, but keeps old copy as
    /// the safe default rather than rendering a nil-derived label).
    private var serverLabel: String {
        testedHostKind == .app ? "term-mesh app" : "term-meshd"
    }

    /// Shared renderer for `.updateAvailable`/`.legacyDaemon`: the
    /// primary orange status line, plus — only for a Mac host, where
    /// there is no automatic remote-update button (see
    /// `showsUpdateButton`) — a secondary hint pointing at the manual
    /// `brew upgrade --cask term-mesh` path.
    /// What the machine said, in the order it matters: the directory an agent
    /// would work in, then what it could be run with.
    @ViewBuilder
    private var readinessSummary: some View {
        if let readinessError {
            Label(readinessError, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        } else if let readiness {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if readiness.projectRootExists {
                        Label("\(readiness.projectRoot) exists", systemImage: "checkmark.circle")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else {
                        Label("\(readiness.projectRoot) is not there", systemImage: "questionmark.circle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        // Offered rather than done. This side may be wrong
                        // about which machine it is talking to, and mkdir is
                        // not the kind of thing to do on a hunch.
                        Button(isCreatingProjectRoot ? "Creating…" : "Create it") {
                            Task { await createProjectRoot() }
                        }
                        .disabled(isCreatingProjectRoot)
                    }
                }
                if readiness.installedCLIs.isEmpty {
                    Label(
                        "no agent CLI found — an agent started here would have nothing to run",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    Label(
                        "agents: \(readiness.installedCLIs.joined(separator: ", "))"
                            + (readiness.missingCLIs.isEmpty
                                ? ""
                                : "  ·  missing: \(readiness.missingCLIs.joined(separator: ", "))"),
                        systemImage: "terminal"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func checkReadiness() async {
        guard let draft = validatedDraft() else { return }
        isCheckingReadiness = true
        readinessError = nil
        defer { isCheckingReadiness = false }
        let hostCLIBinDirs: [String]
        switch await PeerHostDoctor.test(
            sshTarget: draft.sshTarget,
            port: draft.sshPort,
            identityFile: draft.identityFile,
            remoteSocket: draft.remoteSocket
        ) {
        case .ok(_, let authenticatedBinDirs):
            hostCLIBinDirs = authenticatedBinDirs
        default:
            // A connected saved profile is also sourced from a completed
            // authenticated handshake. First-time Add Host has no such row,
            // so it safely falls through to the fixed PATH when Test failed.
            hostCLIBinDirs = RemoteHostStore.hostCLIBinDirs(
                forProfileID: draft.id,
                sshTarget: draft.sshTarget,
                port: draft.sshPort,
                identityFile: draft.identityFile,
                remoteSocket: draft.remoteSocket,
                in: RemoteHostStore.shared.sortedHosts
            )
        }
        do {
            readiness = try await PeerHostReadinessChecker.check(
                sshTarget: draft.sshTarget,
                port: draft.sshPort,
                identityFile: draft.identityFile,
                projectRoot: draft.projectRootPath ?? "",
                hostBinDirs: hostCLIBinDirs
            )
        } catch {
            readiness = nil
            readinessError = String(describing: error)
        }
    }

    private func createProjectRoot() async {
        isCreatingProjectRoot = true
        defer { isCreatingProjectRoot = false }
        do {
            try await PeerHostReadinessChecker.createProjectRoot(
                sshTarget: profile.sshTarget,
                port: profile.sshPort,
                identityFile: profile.identityFile,
                projectRoot: profile.projectRootPath ?? ""
            )
            await checkReadiness()
        } catch {
            readinessError = String(describing: error)
        }
    }

    @ViewBuilder
    private func doctorMessageWithMacHint(_ text: String, systemImage: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(text, systemImage: systemImage)
                .font(.caption).foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)
            macManualUpdateHint
        }
    }

    @ViewBuilder
    private var macManualUpdateHint: some View {
        if (testedHostKind ?? daemonMissingHostKind) == .app {
            Text("Mac hosts run the app itself — update term-mesh on that Mac (brew upgrade --cask term-mesh) and relaunch.")
                .font(.caption2).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Strips any existing "v"/"V" prefix so callers can prepend exactly
    /// one. `term-meshd --version` prints a bare `CARGO_PKG_VERSION`
    /// (e.g. "0.156.0"), but a GitHub release tag (`latest`, from
    /// `PeerDaemonVersion.fetchLatestRelease`) already carries the repo's
    /// "vX.Y.Z" tag format — prepending "v" to both unconditionally would
    /// double up on the tag side ("vv0.157.0"). Applied to every rendered
    /// version regardless of source, so a future format change on either
    /// side can't silently reintroduce the duplicate.
    private func displayVersion(_ raw: String) -> String {
        var s = raw
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        return s
    }

    /// Invalidates the doctor flow when a field it actually probes (SSH
    /// target, port, identity file) changes. The `doctorGeneration` bump
    /// is what actually matters: any `runTest()`/`runInstall()` Task
    /// still in flight re-checks it after every `await` and discards its
    /// result on mismatch (see `doctorGeneration`'s doc comment), so a
    /// stale response can never write over what this function resets.
    /// The resets below are the visible half — immediate UI feedback
    /// that the last Test/Install no longer applies to the edited target.
    private func invalidateDoctorState() {
        invalidateRepairState()
        doctorGeneration += 1
        doctorState = .idle
        testedDraft = nil
        daemonMissingVersion = nil
        binaryWarnings = []
        binaryInventory = nil
        healthBaseline = nil
        hardeningStatus = .unknown
        hardenInstall = false
        daemonMissingHostKind = nil
        testedHostKind = nil
        updateAttempted = false
        showInstallConfirm = false
        showUpdateConfirm = false
        showForceReinstallConfirm = false
        staleDaemons = []
        daemonSnapshot = nil
        relayTestDetails = nil
        showDaemonCleanupConfirm = false
        daemonCleanupFeedback = nil
        daemonCleanupFeedbackIsError = false
        showBinaryCleanupConfirm = false
        binaryCleanupFeedback = nil
        binaryCleanupFeedbackIsError = false
        agentStackState = .idle
        showAgentInstallConfirm = false
    }

    // MARK: - Doctor actions

    private func runTest() {
        guard let draft = validatedDraft() else { return }
        // Bump FIRST, then capture — immediately invalidates any Task
        // still in flight from a prior Test/Install/Update click, so a
        // rapid re-click can't race its own predecessor. See
        // `doctorGeneration`'s doc comment for the full guard discipline.
        doctorGeneration += 1
        let gen = doctorGeneration
        doctorState = .testing
        daemonMissingVersion = nil
        binaryWarnings = []
        binaryInventory = nil
        healthBaseline = nil
        hardeningStatus = .unknown
        relayTestDetails = nil
        daemonMissingHostKind = nil
        testedHostKind = nil
        // Snapshot NOW — this is the exact target Install/Update must use
        // later, even if the form fields change before the user acts on
        // the result (see `testedDraft`/`invalidateDoctorState()`).
        testedDraft = draft
        Task {
            let result = await PeerHostDoctor.test(
                sshTarget: draft.sshTarget, port: draft.sshPort,
                identityFile: draft.identityFile,
                remoteSocket: draft.remoteSocket
            )
            // A field edit (→ invalidateDoctorState) or a fresh Test
            // could have superseded this response while it was in
            // flight — discard rather than write a stale doctorState.
            guard gen == doctorGeneration else { return }
            switch result {
            case .ok(let details, _):
                relayTestDetails = details
                guard let resolved = await resolveConnectedState(
                    socketPath: details.connectedSocket, draft: draft, gen: gen
                ) else { return }
                guard gen == doctorGeneration else { return }
                doctorState = resolved
                await refreshHealthBaseline(draft: draft, gen: gen)
                await refreshHardeningStatus(draft: draft, gen: gen)
                await refreshAgentStack(draft: draft, gen: gen)
                await refreshBinaryInventory(draft: draft, gen: gen)
                await refreshDaemonSnapshot(draft: draft, gen: gen)
            case .daemonMissing:
                // Binary may still be present with the service just not
                // running — surface that without touching the frozen
                // `.daemonMissing` case's signature. exit 44 (no binary)
                // resolves to nil here, leaving the plain message as-is.
                // Stay on `.testing` (busy) until this probe finishes too
                // — same discipline as the `.ok` branch above: only the
                // terminal assignment mutates doctorState, so the Test
                // button stays disabled while this runs. The generation
                // guard below is the actual safety net either way.
                let probed = await PeerHostDoctor.checkVersion(
                    sshTarget: draft.sshTarget, port: draft.sshPort,
                    identityFile: draft.identityFile
                )
                guard gen == doctorGeneration else { return }
                #if DEBUG
                dlog("peer.doctor.version state=daemonMissing remote=\(probed?.version ?? "nil") kind=\(probed?.hostKind.rawValue ?? "nil") latest=n/a")
                #endif
                daemonMissingVersion = probed?.version
                if let hostKind = probed?.hostKind {
                    daemonMissingHostKind = hostKind
                } else {
                    daemonMissingHostKind = await PeerHostDoctor.checkHostKind(
                        sshTarget: draft.sshTarget, port: draft.sshPort,
                        identityFile: draft.identityFile
                    )
                }
                guard gen == doctorGeneration else { return }
                doctorState = .daemonMissing
                // SSH itself works, so the agent stack is still worth
                // answering — a host can carry the scripts and hooks
                // before its daemon is ever installed.
                await refreshAgentStack(draft: draft, gen: gen)
                await refreshBinaryInventory(draft: draft, gen: gen)
            case .relayFailed(let details, let message):
                relayTestDetails = details
                testedHostKind = await PeerHostDoctor.checkHostKind(
                    sshTarget: draft.sshTarget, port: draft.sshPort,
                    identityFile: draft.identityFile
                )
                guard gen == doctorGeneration else { return }
                doctorState = .relayFailed(socket: details.connectedSocket, message: message)
                await refreshDaemonSnapshot(draft: draft, gen: gen)
            case .appNotRunning(let details, let installedVersion):
                relayTestDetails = details
                testedHostKind = .app
                doctorState = .appNotRunning(
                    socket: details.connectedSocket,
                    version: installedVersion
                )
                await refreshBinaryInventory(draft: draft, gen: gen)
                await refreshDaemonSnapshot(draft: draft, gen: gen)
            case .sshFailed(let msg): doctorState = .sshFailed(msg)
            }
        }
    }

    private func runInstall() {
        // ONLY the last Test's validated target — never re-derive from
        // the live form, which may have been edited since (see
        // `testedDraft`). No test on file means nothing to install onto.
        // Backstopped by the Install/Update buttons only rendering when
        // `testedDraft != nil` (see `showsUpdateButton`) — this guard is
        // the second line of defense, not the only one.
        guard let draft = testedDraft else { return }
        runInstall(using: draft)
    }

    /// Force Reinstall intentionally skips Test Relay. Validate and snapshot
    /// the visible Edit Host target at confirmation time, then share the exact
    /// install/retest path used by Install and Update.
    private func runForceReinstall() {
        guard let draft = validatedDraft() else { return }
        doctorGeneration += 1
        testedDraft = draft
        testedHostKind = nil
        daemonMissingHostKind = nil
        runInstall(using: draft)
    }

    private func runInstall(using draft: PeerHostProfile) {
        // Capture (not bump — this Task inherits whatever generation the
        // Test that produced `testedDraft` is still running under; see
        // `doctorGeneration`'s doc comment).
        let gen = doctorGeneration
        let harden = hardenInstall
        doctorState = .installing
        daemonMissingVersion = nil
        binaryWarnings = []
        binaryInventory = nil
        installInFlight = true
        Task {
            do {
                // `defer` fires the instant this call returns or throws —
                // i.e. exactly when the remote script actually finishes,
                // regardless of the generation check below or which exit
                // path is taken. See `installInFlight`'s doc comment.
                defer { installInFlight = false }
                _ = try await PeerHostDoctor.install(
                    sshTarget: draft.sshTarget, port: draft.sshPort,
                    identityFile: draft.identityFile,
                    harden: harden
                )
            } catch {
                guard gen == doctorGeneration else { return }
                doctorState = .installFailed(String(describing: error))
                // A FAILED attempt shouldn't count against future
                // re-prompting — updateAttempted only exists to suppress
                // the Update button after a SUCCESSFUL update still
                // reports outdated/legacy (see its doc comment). No-op
                // when this run came from the plain Install flow.
                updateAttempted = false
                return
            }
            guard gen == doctorGeneration else { return }
            // Re-test; if the daemon still isn't up, surface why
            // (e.g. release binary built against a newer glibc).
            let result = await PeerHostDoctor.test(
                sshTarget: draft.sshTarget, port: draft.sshPort,
                identityFile: draft.identityFile,
                remoteSocket: draft.remoteSocket
            )
            guard gen == doctorGeneration else { return }
            switch result {
            case .ok(let details, _):
                relayTestDetails = details
                guard let resolved = await resolveConnectedState(
                    socketPath: details.connectedSocket, draft: draft, gen: gen
                ) else { return }
                guard gen == doctorGeneration else { return }
                doctorState = resolved
                await refreshHealthBaseline(draft: draft, gen: gen)
                await refreshHardeningStatus(draft: draft, gen: gen)
            case .daemonMissing:
                doctorState = .diagnosing
                let raw = await PeerHostDoctor.diagnose(
                    sshTarget: draft.sshTarget, port: draft.sshPort,
                    identityFile: draft.identityFile
                )
                guard gen == doctorGeneration else { return }
                doctorState = .diagnosed(PeerHostDoctor.summarizeDiagnosis(raw))
            case .relayFailed(let details, let message):
                relayTestDetails = details
                doctorState = .relayFailed(socket: details.connectedSocket, message: message)
                await refreshDaemonSnapshot(draft: draft, gen: gen)
            case .appNotRunning(let details, let installedVersion):
                relayTestDetails = details
                testedHostKind = .app
                doctorState = .appNotRunning(
                    socket: details.connectedSocket,
                    version: installedVersion
                )
                await refreshBinaryInventory(draft: draft, gen: gen)
                await refreshDaemonSnapshot(draft: draft, gen: gen)
            case .sshFailed(let msg):
                doctorState = .sshFailed(msg)
            }
        }
    }

    /// Probes the agent-notification stack and publishes the result —
    /// runs after any Test that proved SSH works. A failed probe leaves
    /// the lane at `.idle` rather than inventing a red state: the daemon
    /// line already reports connectivity problems, and this lane only
    /// speaks when it actually measured something.
    /// Ask the host which term-mesh binaries it would actually run.
    ///
    /// Separate from the version probe next to it because the two ask
    /// different questions: that one asks the login shell, this one searches
    /// the PATH the app launches agents with. A host can answer "current" to
    /// the first while every agent on it runs a copy years old out of
    /// `$HOME/.local/bin`, which is searched first — and nothing said so
    /// until a leader failed with an error naming a symbol that no longer
    /// exists.
    @discardableResult
    private func refreshBinaryInventory(draft: PeerHostProfile, gen: Int) async -> Bool {
        guard gen == doctorGeneration else { return false }
        let inventory = await PeerHostDoctor.binaryInventory(
            sshTarget: draft.sshTarget, port: draft.sshPort,
            identityFile: draft.identityFile
        )
        guard gen == doctorGeneration else { return false }
        binaryInventory = inventory
        let warnings = inventory.map(PeerHostDoctor.inventoryWarnings) ?? []
        binaryWarnings = warnings
        for warning in warnings {
            RemoteWorkLog.info("\(draft.sshTarget): \(warning)")
        }
        return inventory != nil
    }

    /// Not `validatedDraft()`: that surfaces a form error, which opening the
    /// editor must not do. A field edit bumps `doctorGeneration` and drops
    /// this result.
    private func refreshHardeningOnOpen() {
        var draft = profile
        draft.sshTarget = draft.sshTarget.trimmingCharacters(in: .whitespaces)
        guard !draft.sshTarget.isEmpty else { return }
        let gen = doctorGeneration
        Task { await refreshHardeningStatus(draft: draft, gen: gen) }
    }

    private func refreshHardeningStatus(draft: PeerHostProfile, gen: Int) async {
        guard gen == doctorGeneration else { return }
        let measured = await PeerHostDoctor.hardeningStatus(
            sshTarget: draft.sshTarget, port: draft.sshPort,
            identityFile: draft.identityFile
        )
        guard gen == doctorGeneration else { return }
        hardeningStatus = measured
        if measured != .unknown { hardenInstall = measured == .hardened }
    }

    private func refreshHealthBaseline(draft: PeerHostProfile, gen: Int) async {
        guard gen == doctorGeneration else { return }
        let measured = await PeerHostDoctor.healthBaseline(
            sshTarget: draft.sshTarget, port: draft.sshPort,
            identityFile: draft.identityFile
        )
        guard gen == doctorGeneration else { return }
        healthBaseline = measured
        if let measured, measured.verdict != .healthy {
            RemoteWorkLog.info("\(draft.sshTarget): peer health \(measured.verdict.rawValue)")
            // Freeze it here or lose it. This baseline exists only while this
            // sheet is open; by the time someone files a report the host has
            // often recovered, and the measurement that explained the failure
            // is gone. Reuses the probe that just ran — no extra round trip.
            DiagnosticsCaptureStore.shared.recordUnhealthyHost(
                sshTarget: draft.sshTarget,
                health: measured
            )
        }
    }

    /// Mac hosts only — the probe answers `exit 44` elsewhere, which arrives
    /// here as nil and leaves the row silent. A Linux host's daemon is
    /// supposed to outlive every app, so there is nothing to report there.
    @discardableResult
    private func refreshDaemonSnapshot(draft: PeerHostProfile, gen: Int) async -> Bool {
        guard gen == doctorGeneration else { return false }
        let snapshot = await PeerHostDoctor.daemonSnapshot(
            sshTarget: draft.sshTarget, port: draft.sshPort,
            identityFile: draft.identityFile
        )
        guard gen == doctorGeneration else { return false }
        daemonSnapshot = snapshot
        let protectedOwners = relayTestDetails.map {
            verifiedRelayOwnerPIDs(details: $0)
        } ?? []
        let stale = snapshot.map {
            PeerHostDoctor.staleDaemons(
                in: $0,
                protecting: protectedOwners
            )
        } ?? []
        staleDaemons = stale
        if !stale.isEmpty {
            RemoteWorkLog.info(
                "\(draft.sshTarget): \(stale.count) term-meshd process(es) here serve nothing — "
                    + "pid \(stale.map { String($0.pid) }.joined(separator: ", "))"
            )
        }
        return snapshot != nil
    }

    private func refreshAgentStack(draft: PeerHostProfile, gen: Int) async {
        guard gen == doctorGeneration else { return }
        agentStackState = .checking
        let status = await PeerHostDoctor.checkAgentStack(
            sshTarget: draft.sshTarget, port: draft.sshPort,
            identityFile: draft.identityFile
        )
        guard gen == doctorGeneration else { return }
        #if DEBUG
        if let status {
            dlog("peer.doctor.agentStack notify=\(status.notifyPath ?? "nil") title=\(status.titlePath ?? "nil") hooks=\(status.hooksWired) claude=\(status.hasClaude) python3=\(status.hasPython3)")
        } else {
            dlog("peer.doctor.agentStack probe failed")
        }
        #endif
        // The editor shows this as a badge that the next Test overwrites.
        // Keeping it in the log means "was the host ever equipped, and when
        // did that change" is answerable after the fact.
        if let status {
            RemoteWorkLog.debug(
                "Agent stack on \(draft.sshTarget): scripts=\(status.scriptsInstalled) hooks=\(status.hooksWired) claude=\(status.hasClaude) python3=\(status.hasPython3)"
            )
        } else {
            RemoteWorkLog.debug("Agent stack probe failed on \(draft.sshTarget)")
        }
        agentStackState = status.map { .status($0) } ?? .idle
    }

    /// Installs the agent stack against the exact target the last Test
    /// probed — same `testedDraft` + generation + in-flight discipline
    /// as `runInstall()`.
    private func runAgentStackInstall() {
        guard let draft = testedDraft else { return }
        guard case .status(let status) = agentStackState else {
            // `.installFailed` retry: re-probe first so the install gets
            // a current status (claude/python3 presence steer it).
            Task {
                let gen = doctorGeneration
                await refreshAgentStack(draft: draft, gen: gen)
                await refreshBinaryInventory(draft: draft, gen: gen)
                guard gen == doctorGeneration,
                      case .status = agentStackState else { return }
                runAgentStackInstall()
            }
            return
        }
        let gen = doctorGeneration
        agentStackState = .installing
        agentInstallInFlight = true
        Task {
            defer { agentInstallInFlight = false }
            do {
                let summary = try await PeerHostDoctor.installAgentStack(
                    sshTarget: draft.sshTarget, port: draft.sshPort,
                    identityFile: draft.identityFile, status: status
                )
                guard gen == doctorGeneration else { return }
                agentStackState = .installed(summary)
                // Install can land partial (scripts up, hooks skipped for
                // a missing python3 — installAgentStack returns rather
                // than throws), so re-probe: the lane then shows the true
                // state (green complete, or orange with what's still
                // missing) instead of a static "set up" that might not be.
                await refreshAgentStack(draft: draft, gen: gen)
                await refreshBinaryInventory(draft: draft, gen: gen)
            } catch {
                guard gen == doctorGeneration else { return }
                agentStackState = .installFailed(String(describing: error))
            }
        }
    }

    /// Resolves the post-connect version-comparison state for a live
    /// socket — shared by `runTest()` and the post-install retest in
    /// `runInstall()` so both paths render identical outcomes. A failed
    /// version probe or a failed latest-release lookup never downgrades
    /// a successful Test result; it only narrows the state to
    /// `.okVersionUnknown`.
    private func resolveConnectedState(
        socketPath: String,
        draft: PeerHostProfile,
        gen: Int
    ) async -> DoctorState? {
        guard gen == doctorGeneration else { return nil }
        guard let probed = await PeerHostDoctor.checkVersion(
            sshTarget: draft.sshTarget, port: draft.sshPort, identityFile: draft.identityFile
        ) else {
            guard gen == doctorGeneration else { return nil }
            #if DEBUG
            dlog("peer.doctor.version state=unknown remote=nil latest=n/a")
            #endif
            let hostKind = await PeerHostDoctor.checkHostKind(
                sshTarget: draft.sshTarget, port: draft.sshPort,
                identityFile: draft.identityFile
            )
            guard gen == doctorGeneration else { return nil }
            testedHostKind = hostKind
            return .okVersionUnknown(socket: socketPath)
        }
        guard gen == doctorGeneration else { return nil }
        let installed = probed.version
        testedHostKind = probed.hostKind
        guard let latest = await PeerDaemonVersion.fetchLatestRelease() else {
            guard gen == doctorGeneration else { return nil }
            #if DEBUG
            dlog("peer.doctor.version state=unknown remote=\(installed) latest=nil")
            #endif
            return .okVersionUnknown(socket: socketPath)
        }
        guard gen == doctorGeneration else { return nil }
        switch PeerDaemonVersion.compare(installed: installed, latest: latest) {
        case .upToDate:
            #if DEBUG
            dlog("peer.doctor.version state=upToDate remote=\(installed) latest=\(latest)")
            #endif
            return .okUpToDate(socket: socketPath, version: installed)
        case .outdated(let latestTag):
            #if DEBUG
            dlog("peer.doctor.version state=outdated remote=\(installed) latest=\(latestTag)")
            #endif
            return .updateAvailable(socket: socketPath, remote: installed, latest: latestTag)
        case .legacy:
            #if DEBUG
            dlog("peer.doctor.version state=legacy remote=\(installed) latest=\(latest)")
            #endif
            return .legacyDaemon(socket: socketPath, remote: installed)
        case .unknown:
            #if DEBUG
            dlog("peer.doctor.version state=unknown remote=\(installed) latest=\(latest)")
            #endif
            return .okVersionUnknown(socket: socketPath)
        }
    }

    // MARK: - Subviews

    /// LAN-discovered peers as tappable chips: tap fills target/socket
    /// (same semantics as the legacy dialog's "Discovered on LAN" popup —
    /// the bare hostname; prepend user@ manually when needed).
    private var discoveredChips: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Discovered on LAN")
                .font(.caption)
                .foregroundColor(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(discovered, id: \.serviceName) { peer in
                        Button {
                            profile.sshTarget = peer.hostname
                            profile.remoteSocket = peer.socketPath ?? ""
                            if profile.displayName.isEmpty {
                                profile.displayName = peer.serviceName
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "bonjour")
                                    .font(.system(size: 9))
                                Text(peer.serviceName)
                                    .font(.system(size: 11))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                        }
                        .buttonStyle(.plain)
                        .help("\(peer.hostname)\(peer.socketPath.map { " · \($0)" } ?? "")")
                    }
                }
            }
        }
    }

    private var colorSwatches: some View {
        HStack(spacing: 6) {
            ForEach(Self.colorChoices, id: \.self) { hex in
                Button {
                    profile.colorHex = hex
                } label: {
                    Circle()
                        .fill(hex.flatMap { NSColor(hex: $0) }.map { Color(nsColor: $0) }
                              ?? Color.secondary.opacity(0.25))
                        .frame(width: 16, height: 16)
                        .overlay(
                            Circle().strokeBorder(
                                profile.colorHex == hex ? Color.accentColor : .clear,
                                lineWidth: 2
                            )
                        )
                        .overlay {
                            if hex == nil {
                                Image(systemName: "slash.circle")
                                    .font(.system(size: 9))
                                    .foregroundColor(.secondary)
                            }
                        }
                }
                .buttonStyle(.plain)
                .help(hex ?? "No color")
            }
        }
    }

    private var symbolPicker: some View {
        HStack(spacing: 6) {
            ForEach(Self.symbolChoices, id: \.self) { name in
                Button {
                    profile.symbolName = name
                } label: {
                    Image(systemName: name ?? "network")
                        .font(.system(size: 11))
                        .frame(width: 22, height: 20)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(profile.symbolName == name
                                      ? Color.accentColor.opacity(0.25)
                                      : Color.secondary.opacity(0.1))
                        )
                }
                .buttonStyle(.plain)
                .help(name ?? "Default")
            }
        }
    }

    // MARK: - Save

    /// Same validation surface the tunnel/probe enforce at spawn time,
    /// surfaced here at edit time so a bad profile fails in the form,
    /// not on first connect. Returns nil (and sets `validationError`)
    /// on any invalid field. Shared by Save and the doctor actions.
    private func validatedDraft() -> PeerHostProfile? {
        var draft = profile
        draft.displayName = draft.displayName.trimmingCharacters(in: .whitespaces)
        draft.sshTarget = draft.sshTarget.trimmingCharacters(in: .whitespaces)
        draft.remoteSocket = draft.remoteSocket.trimmingCharacters(in: .whitespaces)

        // KEY=VALUE per line; a line without `=` is noise, an invalid key is
        // refused loudly rather than silently dropped at launch time.
        var environment: [String: String] = [:]
        for line in environmentText.split(separator: "\n") {
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            guard !trimmedLine.isEmpty, !trimmedLine.hasPrefix("#") else { continue }
            let kv = trimmedLine.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else {
                validationError = "Environment line needs KEY=VALUE: \(trimmedLine)"
                return nil
            }
            let key = String(kv[0]).trimmingCharacters(in: .whitespaces)
            let value = String(kv[1]).trimmingCharacters(in: .whitespaces)
            environment[key] = value
        }
        do {
            try PeerEnsureEnvironment.validate(environment)
        } catch {
            validationError = (error as? LocalizedError)?.errorDescription
                ?? "Invalid peer environment: \(error)"
            return nil
        }
        draft.environment = environment.isEmpty ? nil : environment
        if let identity = draft.identityFile {
            let trimmed = identity.trimmingCharacters(in: .whitespaces)
            draft.identityFile = trimmed.isEmpty ? nil : trimmed
        }

        do {
            try PeerSSHTunnel.validateSshTarget(draft.sshTarget)
            let trimmedPort = portText.trimmingCharacters(in: .whitespaces)
            if trimmedPort.isEmpty {
                draft.sshPort = nil
            } else {
                guard let port = Int(trimmedPort) else {
                    validationError = "Port must be a number"
                    return nil
                }
                try PeerSSHTunnel.validatePort(port)
                draft.sshPort = port
            }
            if let identity = draft.identityFile {
                try PeerSSHTunnel.validateIdentityFile(identity)
            }
            if !draft.remoteSocket.isEmpty {
                try PeerSSHTunnel.validateRemoteSockPath(draft.remoteSocket)
            }
        } catch PeerSSHTunnelError.invalidArgument(let message) {
            validationError = message
            return nil
        } catch {
            validationError = String(describing: error)
            return nil
        }
        validationError = nil
        return draft
    }

    private func validateAndSave() {
        guard let draft = validatedDraft() else { return }
        onSave(draft)
    }

    private func validateAndRepair() {
        guard !repairInFlight, let draft = validatedDraft(), let onRepair else { return }
        repairError = nil
        repairGeneration += 1
        let generation = repairGeneration
        repairInFlight = true
        repairTask?.cancel()
        repairTask = Task {
            let result = await onRepair(draft)
            guard generation == repairGeneration else { return }
            repairTask = nil
            repairInFlight = false
            switch result {
            case .started:
                onCancel()
            case .blocked(let message):
                repairError = message
            }
        }
    }

    private func invalidateRepairState() {
        repairTask?.cancel()
        repairTask = nil
        repairInFlight = false
        repairGeneration += 1
        repairError = nil
    }

    /// Binding for optional String fields ("" ↔ nil).
    private func optionalBinding(_ keyPath: WritableKeyPath<PeerHostProfile, String?>) -> Binding<String> {
        Binding(
            get: { profile[keyPath: keyPath] ?? "" },
            set: { profile[keyPath: keyPath] = $0.isEmpty ? nil : $0 }
        )
    }
}
