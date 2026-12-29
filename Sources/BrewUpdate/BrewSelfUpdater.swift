import Foundation
import AppKit
import Combine
import Network

/// Phase 1: detect whether term-mesh was installed via the `x-mesh/tap/term-mesh`
/// (stable) or `x-mesh/tap/term-mesh@preview` (preview) cask and, if so,
/// periodically check whether a newer version of that cask is available.
/// No UI yet — exposes an ObservableObject so Phase 2 can bind to it.

enum BrewSelfUpdateState: Equatable {
    case unsupported                                    // brew binary not found, or term-mesh not installed via cask
    case idle
    case checking
    case upToDate
    case outdated(installed: String, latest: String)
    case downloading(installed: String, latest: String, message: String)
    case readyToInstall(installed: String, latest: String)
    case error(message: String)
}

struct BrewOutdatedInfo: Equatable, Sendable {
    let installed: String
    let latest: String
}

struct BrewRunError: Error, CustomStringConvertible, Sendable {
    let message: String
    var description: String { message }
}

@MainActor
final class BrewSelfUpdateViewModel: ObservableObject {
    @Published private(set) var state: BrewSelfUpdateState = .idle
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var lastTapRefreshAt: Date?
    @Published private(set) var brewBinaryPath: String?
    @Published private(set) var caskToken: String = UpdateChannel.stable.caskToken
    /// The channel the installed cask belongs to; nil when no term-mesh cask is installed.
    @Published private(set) var channel: UpdateChannel?
    /// The channel the user chose. Differs from `channel` only while a switch
    /// back to stable waits for a stable release to catch up.
    @Published private(set) var targetChannel: UpdateChannel?
    /// The installed preview version a pending switch to stable is waiting for.
    @Published private(set) var waitingForStable: String?
    /// The stable version a pending switch is ready to install.
    @Published private(set) var stableSwitchVersion: String?

    /// True for any state that reflects "an update has been detected" (outdated, downloading, ready).
    var hasPendingUpdate: Bool {
        switch state {
        case .outdated, .downloading, .readyToInstall: return true
        default: return false
        }
    }

    var isOutdated: Bool {
        if case .outdated = state { return true }
        return false
    }

    var isReadyToInstall: Bool {
        if case .readyToInstall = state { return true }
        return false
    }

    var outdatedInfo: BrewOutdatedInfo? {
        switch state {
        case let .outdated(installed, latest),
             let .readyToInstall(installed, latest):
            return BrewOutdatedInfo(installed: installed, latest: latest)
        case let .downloading(installed, latest, _):
            return BrewOutdatedInfo(installed: installed, latest: latest)
        default:
            return nil
        }
    }

    fileprivate func update(state: BrewSelfUpdateState) { self.state = state }
    fileprivate func update(brewBinaryPath: String?) { self.brewBinaryPath = brewBinaryPath }
    fileprivate func recordCheck(at date: Date) { self.lastCheckedAt = date }
    func recordTapRefresh(at date: Date) { self.lastTapRefreshAt = date }
    fileprivate func update(caskToken: String, channel: UpdateChannel?) {
        self.caskToken = caskToken
        self.channel = channel
    }
    fileprivate func update(targetChannel: UpdateChannel?) { self.targetChannel = targetChannel }
    fileprivate func update(waitingForStable: String?, stableSwitchVersion: String?) {
        self.waitingForStable = waitingForStable
        self.stableSwitchVersion = stableSwitchVersion
    }
}

@MainActor
protocol BrewUpdatePreparation: AnyObject {
    func prepareForUpdate() throws
    func finishPreparingUpdate()
    func cancelPreparingUpdate()
}

extension AppDelegate: BrewUpdatePreparation {}

@MainActor
final class BrewSelfUpdater {
    @MainActor
    struct RestartActions {
        let applicationsInstall: Bool
        let helperPath: () -> String?
        let preparation: () -> (any BrewUpdatePreparation)?
        let showAlert: (NSAlert) -> NSApplication.ModalResponse
        let launch: (Process) throws -> Void
        let terminate: (Bool) -> Void
        let caskUpgradeIsQuittingApp: () -> Bool
        /// Terminals whose shell runs in the app and is busy; the update ends them.
        let appShellsRunningWork: () -> Int
        /// Get the progress window ready for an update to this version, and
        /// return its directory. Nil updates without a window.
        let prepareProgressWindow: (_ version: String, _ caskToken: String) -> String?

        static var live: Self {
            Self(
                applicationsInstall: BrewSelfUpdater.isApplicationsInstall,
                helperPath: BrewSelfUpdater.bundledHelperPath,
                preparation: { AppDelegate.shared },
                showAlert: { $0.runModal() },
                launch: { try $0.run() },
                terminate: { waitForHelper in
                    if waitForHelper {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
                    } else {
                        NSApp.terminate(nil)
                    }
                },
                caskUpgradeIsQuittingApp: { BrewSelfUpdater.caskUpgradeIsQuittingApp() },
                appShellsRunningWork: { DaemonOwnedPanes.appShellsRunningWork() },
                prepareProgressWindow: { version, caskToken in
                    do {
                        return try UpdateProgressWindow.prepare(
                            version: version, caskToken: caskToken, shellCount: DaemonOwnedPanes.shownKeys().count
                        )
                    } catch {
                        // An update without its window still works.
                        UpdateLogStore.shared.append("brew self-update: no progress window — \(error.localizedDescription)")
                        return nil
                    }
                }
            )
        }
    }

    /// Written by the cask's `uninstall early_script` when `brew upgrade` or
    /// `brew reinstall` is about to quit a running app, and removed by the new
    /// cask's postflight when it relaunches the app. Keep the path in step with
    /// `render_cask` in scripts/update-homebrew-cask.sh.
    nonisolated static let caskUpgradeMarkerPath =
        NSHomeDirectory() + "/Library/Caches/term-mesh/brew-cask-upgrade"
    /// The script runs just before brew quits the app. An older marker was left
    /// by `brew uninstall` or a failed upgrade, not by the quit happening now.
    nonisolated static let caskUpgradeMarkerLifetime: TimeInterval = 120

    nonisolated static func caskUpgradeIsQuittingApp(
        markerPath: String = caskUpgradeMarkerPath, now: Date = Date()
    ) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: markerPath),
              let modified = attributes[.modificationDate] as? Date else { return false }
        let age = now.timeIntervalSince(modified)
        return age > -caskUpgradeMarkerLifetime && age < caskUpgradeMarkerLifetime
    }

    private let restart: RestartActions

    nonisolated static let defaultOutdatedInterval: TimeInterval = 30 * 60      // 30 min
    nonisolated static let defaultRefreshInterval: TimeInterval = 6 * 60 * 60   // 6 h
    /// How stale the tap may be before an outdated check refreshes it first.
    /// Deliberately between the outdated (30 min) and refresh (6 h) cadences:
    /// short enough that the pill's `latest` rarely lags the true newest cask,
    /// long enough that `brew update` isn't run on every 30 min outdated poll.
    nonisolated static let defaultTapStalenessInterval: TimeInterval = 2 * 60 * 60  // 2 h
    /// How recent a `brew update` must be for the helper to skip its own, which
    /// the user would wait for with the app closed.
    nonisolated static let helperTapFreshness: TimeInterval = 10 * 60
    nonisolated static let initialDelay: TimeInterval = 60                       // 60 s after start

    enum Defaults {
        static let enabled = "BrewSelfUpdateEnabled"
        static let outdatedInterval = "BrewSelfUpdateOutdatedInterval"
        static let refreshInterval = "BrewSelfUpdateRefreshInterval"
        /// Raw `UpdateChannel` the user chose; absent means the installed one.
        static let targetChannel = "BrewSelfUpdateTargetChannel"
    }

    let viewModel: BrewSelfUpdateViewModel
    private let caskToken: String
    private let installedChannel: UpdateChannel?
    /// Optional bridge into the UpdateViewModel pill — when set, all brew states
    /// are mirrored into UpdateState so the pill UI surfaces them.
    private weak var bridgedPillModel: UpdateViewModel?
    private var stateBridgeCancellable: AnyCancellable?
    private let timerQueue = DispatchQueue(label: "term-mesh.brew-self-update.timer", qos: .utility)
    private var outdatedTimer: DispatchSourceTimer?
    private var refreshTimer: DispatchSourceTimer?
    private var startWorkItem: DispatchWorkItem?
    private var isRunningCheck = false
    private var isRunningRefresh = false
    private var isRunningFetch = false
    /// Set once the upgrade helper is running. Until this process quits, a
    /// second helper would run its own `brew upgrade` against the same
    /// Caskroom, and the two remove each other's install.
    private var helperSpawned = false

    /// True for the in-app update and for a `brew upgrade` run outside the
    /// app: both relaunch the app, so both keep its Projects for the relaunch.
    var isRestartingForUpdate: Bool {
#if DEBUG
        if let directory = SessionRestoreSettings.stateDirectoryOverride(),
           FileManager.default.fileExists(atPath: directory + "/simulate-update-quit") { return true }
#endif
        return helperSpawned || restart.caskUpgradeIsQuittingApp()
    }
    /// Set while the ready-to-install pill stands for a channel switch rather
    /// than an upgrade of the installed cask.
    private var pendingSwitch: UpdateChannel?
    private let pathMonitor = NWPathMonitor()
    private var isOnline = true
    /// Cached brew binary path captured once at init; reused on background tasks
    /// so we don't have to hop back to the main actor before spawning a process.
    private let cachedBrewPath: String?

#if DEBUG
    init(testingRestart restart: RestartActions, state: BrewSelfUpdateState) {
        self.restart = restart
        caskToken = UpdateChannel.stable.caskToken
        installedChannel = .stable
        cachedBrewPath = "/test/bin/brew"
        viewModel = BrewSelfUpdateViewModel()
        viewModel.update(state: state)
    }
#endif

    /// `caskToken` nil means: follow the cask the Caskroom says is installed.
    init(caskToken: String? = nil,
         viewModel: BrewSelfUpdateViewModel? = nil) {
        self.restart = .live
        var channel = UpdateChannel.installed { Self.caskroomPath(for: $0) != nil }
#if DEBUG
        // Shows the channel UI of a brew install in a DerivedData build.
        if let forced = ProcessInfo.processInfo.environment["TERMMESH_BREW_FORCE_CHANNEL"] {
            channel = UpdateChannel(rawValue: forced)
        }
#endif
        let token = caskToken ?? (channel ?? .stable).caskToken
        self.caskToken = token
        self.installedChannel = channel
        self.viewModel = viewModel ?? BrewSelfUpdateViewModel()
        let path = Self.locateBrewBinary()
        self.cachedBrewPath = path
        self.viewModel.update(brewBinaryPath: path)
        self.viewModel.update(caskToken: token, channel: channel)
        // A finished switch leaves the stored choice equal to the installed
        // channel; drop it so "absent" keeps meaning "follow the install".
        if Self.storedTargetChannel == channel {
            UserDefaults.standard.removeObject(forKey: Defaults.targetChannel)
        }
        self.viewModel.update(targetChannel: Self.storedTargetChannel ?? channel)
        if channel == .stable, Self.caskroomPath(for: UpdateChannel.preview.caskToken) != nil {
            UpdateLogStore.shared.append(
                "brew self-update: both term-mesh casks are installed; following \(token)"
            )
        }
        UserDefaults.standard.register(defaults: [
            Defaults.enabled: true,
            Defaults.outdatedInterval: Self.defaultOutdatedInterval,
            Defaults.refreshInterval: Self.defaultRefreshInterval,
        ])
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.isOnline = online }
        }
        pathMonitor.start(queue: timerQueue)
    }

    deinit {
        outdatedTimer?.cancel()
        refreshTimer?.cancel()
        startWorkItem?.cancel()
        pathMonitor.cancel()
    }

    /// Mirror all brew states into UpdateViewModel so the pill UI surfaces them.
    /// Idempotent — calling again just updates the bridged target.
    func bridgeToPill(_ updateModel: UpdateViewModel) {
        bridgedPillModel = updateModel
        stateBridgeCancellable?.cancel()
        stateBridgeCancellable = viewModel.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                self?.applyToPill(state)
            }
        applyToPill(viewModel.state)
    }

    private func applyToPill(_ state: BrewSelfUpdateState) {
        guard let updateModel = bridgedPillModel else { return }
        switch state {
        case .checking:
            updateModel.state = .checking
        case .upToDate:
            updateModel.state = .upToDate(dismiss: { [weak updateModel] in
                updateModel?.state = .idle
            })
            let duration = UpdateTiming.noUpdateDisplayDuration
            DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak updateModel] in
                guard case .upToDate = updateModel?.state else { return }
                updateModel?.state = .idle
            }
        case let .outdated(installed, latest):
            updateModel.state = .updateAvailable(
                installed: installed,
                latest: latest,
                install: { [weak self] in _ = self?.triggerInstallAndRestart() },
                dismiss: { [weak updateModel] in updateModel?.state = .idle }
            )
        case let .downloading(installed, latest, message):
            updateModel.state = .downloading(installed: installed, latest: latest, message: message)
        case let .readyToInstall(installed, latest):
            updateModel.state = .readyToInstall(
                installed: installed,
                latest: latest,
                install: { [weak self] in _ = self?.triggerInstallAndRestart() },
                dismiss: { [weak updateModel] in updateModel?.state = .idle }
            )
        case .error(let message):
            updateModel.state = .error(
                message: message,
                retry: { [weak self] in self?.refreshNow() },
                dismiss: { [weak updateModel] in updateModel?.state = .idle }
            )
        case .unsupported, .idle:
            if case .idle = updateModel.state { return }
            if case .checking = updateModel.state { return }
            updateModel.state = .idle
        }
    }

    /// Start periodic polling. Safe to call multiple times.
    func start() {
#if DEBUG
        if applyDebugForceReadyIfNeeded() {
            // DEBUG override active — skip the real polling chain.
            return
        }
#endif
        guard UserDefaults.standard.bool(forKey: Defaults.enabled) else {
            UpdateLogStore.shared.append("brew self-update disabled by user defaults")
            viewModel.update(state: .unsupported)
            return
        }
        guard cachedBrewPath != nil else {
            UpdateLogStore.shared.append("brew self-update: brew binary not found")
            viewModel.update(state: .unsupported)
            return
        }
        guard isInstalledViaCask() else {
            UpdateLogStore.shared.append("brew self-update: \(caskToken) cask not installed")
            viewModel.update(state: .unsupported)
            return
        }
        // No point polling when the running bundle isn't where brew installs it
        // (e.g. DEV builds in DerivedData) — we'd never be able to trigger the
        // upgrade anyway. DEBUG force-overrides above bypass this entirely.
        guard Self.isApplicationsInstall else {
            UpdateLogStore.shared.append("brew self-update: app not running from /Applications — polling skipped")
            viewModel.update(state: .unsupported)
            return
        }
        // Reconcile running process vs disk bundle BEFORE the 60 s outdated
        // check. When `brew upgrade --cask` runs externally (manual brew CLI,
        // multi-machine sync, smoke-test) the disk bundle is replaced but
        // macOS keeps the old binary mapped into the running process. The
        // periodic `brew outdated` poll then reports "up-to-date" (disk vs
        // tap match) and the user is silently running stale code with no
        // pill. This check covers that gap by comparing `Bundle.main`'s
        // cached version (frozen at process launch) against the on-disk
        // Info.plist (re-read fresh).
        if let stale = Self.detectStaleRunningBinary() {
            viewModel.update(state: .readyToInstall(installed: stale.running, latest: stale.disk))
            UpdateLogStore.shared.append(
                "brew self-update: stale running binary detected running=\(stale.running) disk=\(stale.disk) — pill shown immediately"
            )
            // Still arm the periodic timers so a subsequent brew-cask bump
            // is detected normally; just skip the 60 s initial outdated
            // check so the immediate stale-restart pill isn't clobbered.
            scheduleOutdatedTimer()
            scheduleRefreshTimer()
            return
        }
        scheduleInitialCheck()
        scheduleOutdatedTimer()
        scheduleRefreshTimer()
    }

    /// Return `(running, disk)` when the version cached by `Bundle.main` at
    /// process launch differs from the version in the on-disk Info.plist of
    /// the same bundle. nil when they match (the common case) or when the
    /// disk plist can't be read.
    nonisolated static func detectStaleRunningBinary() -> (running: String, disk: String)? {
        guard let running = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
              !running.isEmpty
        else { return nil }
        let plistPath = Bundle.main.bundlePath + "/Contents/Info.plist"
        guard let dict = NSDictionary(contentsOfFile: plistPath),
              let disk = dict["CFBundleShortVersionString"] as? String,
              !disk.isEmpty
        else { return nil }
        return running != disk ? (running, disk) : nil
    }

#if DEBUG
    /// Honors `TERMMESH_BREW_FORCE_READY=<installed>:<latest>` to jump
    /// straight into the readyToInstall state, skipping detection and fetch.
    /// Returns true if an override was applied.
    private func applyDebugForceReadyIfNeeded() -> Bool {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["TERMMESH_BREW_FORCE_READY"], !raw.isEmpty else { return false }
        let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
            UpdateLogStore.shared.append("brew self-update: DEBUG TERMMESH_BREW_FORCE_READY malformed (\(raw)) — expected installed:latest")
            return false
        }
        viewModel.update(state: .readyToInstall(installed: parts[0], latest: parts[1]))
        UpdateLogStore.shared.append("brew self-update: DEBUG forced .readyToInstall \(parts[0]) → \(parts[1])")
        prefetchReleaseNotes(for: parts[1])
        return true
    }
#endif

    /// Force an outdated check immediately. Used by Phase 2's "Check now" button.
    func checkNow() { runOutdatedCheck() }

    /// Force a tap refresh (`brew update`) followed by an outdated check.
    /// Immediately publishes .checking so the pill shows a spinner without delay.
    func refreshNow() {
        viewModel.update(state: .checking)
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.runTapRefresh()
            await MainActor.run { self.runOutdatedCheck() }
        }
    }

    /// DEBUG dry runs answer alerts in the log, so a socket-driven check never
    /// blocks on a modal it cannot click.
    private func runAlert(_ alert: NSAlert) -> NSApplication.ModalResponse {
#if DEBUG
        if ProcessInfo.processInfo.environment["TERMMESH_BREW_DRY_RUN"] == "1" {
            UpdateLogStore.shared.append("brew self-update: DRY_RUN — alert \"\(alert.messageText)\" answered with its first button")
            return .alertFirstButtonReturn
        }
#endif
        return restart.showAlert(alert)
    }

    // MARK: - Channel

    private static var storedTargetChannel: UpdateChannel? {
        UserDefaults.standard.string(forKey: Defaults.targetChannel).flatMap(UpdateChannel.init(rawValue:))
    }

    private static var runningVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? ""
    }

    /// True when a switch back to stable is chosen and the updater has stopped
    /// offering preview builds until stable catches up.
    private var awaitsStableSwitch: Bool {
        installedChannel == .preview && Self.storedTargetChannel == .stable
    }

    /// Apply the channel picked in Settings.
    func selectChannel(_ target: UpdateChannel) {
        guard let installed = installedChannel else { return }
        let plan = ChannelSwitchPlan.make(
            installed: installed, target: target,
            installedVersion: Self.runningVersion, stableVersion: nil
        )
        UpdateLogStore.shared.append("brew self-update: channel \(installed.rawValue) → \(target.rawValue) plan=\(plan)")
        switch plan {
        case .none:
            UserDefaults.standard.removeObject(forKey: Defaults.targetChannel)
            viewModel.update(targetChannel: installed)
            viewModel.update(waitingForStable: nil, stableSwitchVersion: nil)
            if case .readyToInstall = viewModel.state, pendingSwitch != nil {
                pendingSwitch = nil
                viewModel.update(state: .idle)
            }
            runOutdatedCheck()
        case .switchNow(let channel):
            confirmAndSwitch(to: channel)
        case .waitForStable, .switchToStable:
            UserDefaults.standard.set(target.rawValue, forKey: Defaults.targetChannel)
            viewModel.update(targetChannel: target)
            runOutdatedCheck()
        }
    }

    /// Checks that the tap offers the target cask before anything quits: a
    /// stable release does not create the preview cask, so before the first
    /// preview is published, switching would quit, uninstall, fail and roll back.
    private func confirmAndSwitch(to channel: UpdateChannel) {
        guard installedChannel != nil, isApplicationsInstall, let brew = cachedBrewPath else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            var offered = Self.runBrewCaskVersion(brew: brew, channel: channel)
            // The local tap can predate the release that added the cask; refresh it
            // once before telling the user the channel does not exist.
            if case .failure = offered, case .success = Self.runBrewUpdate(brew: brew) {
                offered = Self.runBrewCaskVersion(brew: brew, channel: channel)
            }
            await self?.finishConfirmAndSwitch(to: channel, offered: offered)
        }
    }

    private func finishConfirmAndSwitch(to channel: UpdateChannel, offered: Result<String, BrewRunError>) {
        guard let installed = installedChannel else { return }
        let version: String
        switch offered {
        case .success(let value):
            version = value
        case .failure(let err):
            UpdateLogStore.shared.append("brew self-update: \(channel.fullCaskName) is not available — \(err.message)")
            let alert = NSAlert()
            alert.messageText = "The \(channel.displayName) channel is not available yet."
            alert.informativeText = "Homebrew could not find \(channel.fullCaskName). term-mesh stays on \(installed.displayName)."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            runAlert(alert)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Switch term-mesh to the \(channel.displayName) channel?"
        alert.informativeText = "term-mesh will quit, replace the \(installed.caskToken) cask with \(channel.caskToken) via Homebrew, and relaunch automatically."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Restart and Switch")
        alert.addButton(withTitle: "Cancel")
        guard runAlert(alert) == .alertFirstButtonReturn else {
            UpdateLogStore.shared.append("brew self-update: user cancelled channel switch to \(channel.rawValue)")
            return
        }
        spawnHelper(switchTo: channel, version: version, description: "switch \(installed.caskToken) → \(channel.caskToken)")
    }

    /// Instead of `brew outdated`: read the stable cask's version and offer the
    /// switch once it reaches the installed preview.
    private func runStableCatchUpCheck(brew: String) {
        isRunningCheck = true
        viewModel.update(state: .checking)
        let installedVersion = Self.runningVersion
        Task.detached(priority: .utility) { [weak self] in
            let result = Self.runBrewCaskVersion(brew: brew, channel: .stable)
            await self?.applyStableCatchUp(result, installedVersion: installedVersion)
        }
    }

    private func applyStableCatchUp(_ result: Result<String, BrewRunError>, installedVersion: String) {
        isRunningCheck = false
        viewModel.recordCheck(at: Date())
        switch result {
        case .failure(let err):
            viewModel.update(state: .error(message: err.message))
            UpdateLogStore.shared.append("brew self-update: stable version check failed — \(err.message)")
        case .success(let stable):
            let plan = ChannelSwitchPlan.make(
                installed: .preview, target: .stable,
                installedVersion: installedVersion, stableVersion: stable
            )
            switch plan {
            case .switchToStable(let version):
                pendingSwitch = .stable
                viewModel.update(waitingForStable: nil, stableSwitchVersion: version)
                viewModel.update(state: .readyToInstall(installed: installedVersion, latest: version))
                UpdateLogStore.shared.append("brew self-update: stable \(version) reached preview \(installedVersion) — switch ready")
                prefetchReleaseNotes(for: version)
            default:
                pendingSwitch = nil
                viewModel.update(waitingForStable: installedVersion, stableSwitchVersion: nil)
                viewModel.update(state: .upToDate)
                UpdateLogStore.shared.append("brew self-update: waiting for stable to reach \(installedVersion) (stable=\(stable))")
            }
        }
    }

    /// True only when the running app bundle lives under `/Applications/` —
    /// prevents wrecking a DerivedData / DEV install with a `brew upgrade`.
    var isApplicationsInstall: Bool { restart.applicationsInstall }

    nonisolated static var isApplicationsInstall: Bool {
#if DEBUG
        if ProcessInfo.processInfo.environment["TERMMESH_BREW_FORCE_APPLICATIONS_OK"] == "1" {
            return true
        }
#endif
        let path = Bundle.main.bundlePath
        return path.hasPrefix("/Applications/")
    }

    /// True if all preconditions for a one-click upgrade are satisfied:
    /// running from /Applications, brew + cask installed, and a fetched
    /// update is waiting in the cache.
    var canTriggerRestartAndUpgrade: Bool {
        guard isApplicationsInstall else { return false }
        guard cachedBrewPath != nil else { return false }
        if case .readyToInstall = viewModel.state { return true }
        return false
    }

    /// Confirm with the user, spawn the helper detached, and quit the app.
    /// The helper waits for the process to exit, runs `brew upgrade --cask --force`,
    /// and relaunches the new bundle.
    @discardableResult
    func triggerInstallAndRestart() -> Bool {
        if helperSpawned {
            UpdateLogStore.shared.append("brew self-update: helper already spawned — asking to quit again instead of spawning another")
            restart.terminate(false)
            return false
        }
        guard canTriggerRestartAndUpgrade else {
            UpdateLogStore.shared.append("brew self-update: triggerInstall blocked — preconditions unmet")
            return false
        }
        guard case let .readyToInstall(installed, latest) = viewModel.state else { return false }

        let alert = NSAlert()
        if let target = pendingSwitch {
            alert.messageText = "Switch term-mesh to \(target.displayName) \(latest)?"
            alert.informativeText = "term-mesh will quit, replace the \(caskToken) cask (\(installed)) with \(target.caskToken) via Homebrew, and relaunch automatically."
        } else {
            alert.messageText = "Update term-mesh from \(installed) to \(latest)?"
            alert.informativeText = "term-mesh will quit, install the update via Homebrew, and relaunch automatically."
        }
        // The update quits the app like Cmd+Q does, so it names the same loss.
        let endingWork = restart.appShellsRunningWork()
        if endingWork > 0 {
            alert.informativeText += "\n\n" + String(
                format: LanguageSettings.localized(DaemonOwnedPanes.endsWorkFormat),
                endingWork
            )
        }
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Restart and Update")
        alert.addButton(withTitle: "Later")

        if let notes = BrewReleaseNotesService.shared.cachedNotes(for: latest), !notes.isEmpty {
            let trimmed = latest.trimmingCharacters(in: .whitespaces)
            let tag = trimmed.hasPrefix("v") ? trimmed : "v\(trimmed)"
            let releaseURL = URL(string: "https://github.com/x-mesh/term-mesh/releases/tag/\(tag)")
            alert.accessoryView = BrewReleaseNotesAccessoryView.nsHostingView(
                markdown: notes,
                version: latest,
                releaseURL: releaseURL
            )
        }

        let response = runAlert(alert)
        guard response == .alertFirstButtonReturn else {
            UpdateLogStore.shared.append("brew self-update: user cancelled restart-and-update")
            return false
        }
        return spawnHelper(switchTo: pendingSwitch, version: latest, description: "\(installed) → \(latest)")
    }

    /// Spawn the detached helper and quit. `switchTo` nil upgrades the
    /// installed cask; otherwise the helper replaces it with that channel's cask.
    @discardableResult
    private func spawnHelper(switchTo target: UpdateChannel?, version: String, description: String) -> Bool {
        guard let helper = restart.helperPath() else {
            UpdateLogStore.shared.append("brew self-update: helper script missing from bundle")
            viewModel.update(state: .error(message: "Update helper not found in app bundle."))
            return false
        }
        guard let brew = cachedBrewPath else { return false }
        let appPath = Bundle.main.bundlePath
        let callerPid = String(ProcessInfo.processInfo.processIdentifier)
        var arguments = [helper, brew, caskToken, appPath, callerPid]
        if let target, let installed = installedChannel {
            arguments += [target.fullCaskName, installed.fullCaskName]
        }

#if DEBUG
        if ProcessInfo.processInfo.environment["TERMMESH_BREW_DRY_RUN"] == "1" {
            UpdateLogStore.shared.append("brew self-update: DRY_RUN — would spawn /bin/bash \(arguments.joined(separator: " ")); skipping spawn and terminate")
            return true
        }
#endif

        guard let appDelegate = restart.preparation() else {
            viewModel.update(state: .error(message: "Update preparation is unavailable."))
            return false
        }
        UpdateLogStore.shared.append("brew self-update: spawning helper for \(description) (caller pid=\(callerPid))")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["TERMMESH_UPDATE_PROGRESS_DIR"] =
            restart.prepareProgressWindow(version, target?.caskToken ?? caskToken)
        let tapIsFresh = viewModel.lastTapRefreshAt.map { Date().timeIntervalSince($0) < Self.helperTapFreshness } ?? false
        environment["TERMMESH_BREW_TAP_IS_FRESH"] = tapIsFresh ? "1" : nil
        process.environment = environment
        // Detach by giving the child a fresh stdio + no pipes back to us.
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try appDelegate.prepareForUpdate()
            try restart.launch(process)
            helperSpawned = true
            appDelegate.finishPreparingUpdate()
        } catch {
            appDelegate.cancelPreparingUpdate()
            UpdateLogStore.shared.append("brew self-update: helper spawn failed — \(error.localizedDescription)")
            let alert = NSAlert()
            alert.messageText = "Could not prepare or start update"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            _ = restart.showAlert(alert)
            return false
        }

        // Give the helper a moment to start its wait loop before we exit.
        restart.terminate(true)
        return true
    }

    /// Locate the bundled helper script, falling back to a DEBUG-time
    /// repo-relative path so debug builds without the script bundled
    /// still work for development.
    nonisolated static func bundledHelperPath() -> String? {
        if let url = Bundle.main.url(forResource: "brew-upgrade-helper", withExtension: "sh"),
           FileManager.default.isExecutableFile(atPath: url.path) {
            return url.path
        }
        return nil
    }

    // MARK: - Scheduling

    private func scheduleInitialCheck() {
        startWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task.detached(priority: .utility) { await self?.runTapRefresh() }
        }
        startWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.initialDelay, execute: item)
    }

    private func scheduleOutdatedTimer() {
        outdatedTimer?.cancel()
        let interval = max(60, UserDefaults.standard.double(forKey: Defaults.outdatedInterval))
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(30))
        timer.setEventHandler { [weak self] in
            Task { @MainActor in self?.runOutdatedCheck() }
        }
        outdatedTimer = timer
        timer.resume()
    }

    private func scheduleRefreshTimer() {
        refreshTimer?.cancel()
        let interval = max(60 * 60, UserDefaults.standard.double(forKey: Defaults.refreshInterval))
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(60))
        timer.setEventHandler { [weak self] in
            Task.detached(priority: .utility) { await self?.runTapRefresh() }
        }
        refreshTimer = timer
        timer.resume()
    }

    // MARK: - Commands

    private func runOutdatedCheck() {
        guard !isRunningCheck else { return }
        guard let brew = cachedBrewPath else { return }
        // Tap staleness guard: `brew outdated`'s `current_version` only reflects
        // what the LOCAL tap knows. If the tap hasn't been refreshed recently it
        // can report an intermediate version (e.g. 0.136.0 when 0.137.0 is out),
        // so the pill shows an older `latest` and the user has to update twice.
        // Refresh the tap first; runTapRefresh() chains back into this method,
        // and by then lastTapRefreshAt is fresh so we fall through to the real
        // check (no infinite loop).
        if shouldRefreshTapBeforeCheck() {
            UpdateLogStore.shared.append("brew self-update: tap stale before outdated check — refreshing first")
            Task.detached(priority: .utility) { [weak self] in await self?.runTapRefresh() }
            return
        }
        if awaitsStableSwitch {
            runStableCatchUpCheck(brew: brew)
            return
        }
        let cask = caskToken
        isRunningCheck = true
        viewModel.update(state: .checking)
        let checkStart = Date()
        Task.detached(priority: .utility) { [weak self] in
            let result = Self.runBrewOutdated(brew: brew, cask: cask)
            let elapsed = -checkStart.timeIntervalSinceNow
            let minDuration = UpdateTiming.minimumCheckDisplayDuration
            if elapsed < minDuration {
                try? await Task.sleep(nanoseconds: UInt64((minDuration - elapsed) * 1_000_000_000))
            }
            await self?.applyOutdatedResult(result)
        }
    }

    private func applyOutdatedResult(_ result: Result<BrewOutdatedInfo?, BrewRunError>) {
        isRunningCheck = false
        viewModel.recordCheck(at: Date())
        switch result {
        case .success(let info):
            if let info {
                // Skip re-fetch if the version we already prepared matches.
                if case let .readyToInstall(_, latest) = viewModel.state, latest == info.latest {
                    UpdateLogStore.shared.append("brew self-update: still ready to install \(info.latest)")
                    return
                }
                if case let .downloading(_, latest, _) = viewModel.state, latest == info.latest {
                    return
                }
                viewModel.update(state: .outdated(installed: info.installed, latest: info.latest))
                UpdateLogStore.shared.append("brew self-update: outdated installed=\(info.installed) latest=\(info.latest)")
                triggerFetchIfNeeded(info: info)
            } else {
                // brew는 disk plist 기준으로 판단하므로, 외부에서 cask가
                // 업그레이드된 뒤에는 disk=tap 일치라 "up-to-date"가 떨어진다.
                // 이때 실행 중 프로세스(Bundle.main 캐시)가 구 버전이면
                // 영원히 펄이 안 뜬다. 주기 폴마다 stale 재검사로 보완.
                if let stale = Self.detectStaleRunningBinary() {
                    viewModel.update(state: .readyToInstall(installed: stale.running, latest: stale.disk))
                    UpdateLogStore.shared.append(
                        "brew self-update: stale running binary on periodic check running=\(stale.running) disk=\(stale.disk) — pill shown"
                    )
                    prefetchReleaseNotes(for: stale.disk)
                } else {
                    viewModel.update(state: .upToDate)
                    UpdateLogStore.shared.append("brew self-update: up-to-date")
                }
            }
        case .failure(let err):
            // Don't clobber readyToInstall on a transient outdated-check failure.
            if case .readyToInstall = viewModel.state {
                UpdateLogStore.shared.append("brew self-update: outdated check failed but keeping readyToInstall — \(err.message)")
                return
            }
            viewModel.update(state: .error(message: err.message))
            UpdateLogStore.shared.append("brew self-update: outdated check failed — \(err.message)")
        }
    }

    // MARK: - Fetch

    private func triggerFetchIfNeeded(info: BrewOutdatedInfo) {
        guard !isRunningFetch else { return }
        guard isOnline else {
            UpdateLogStore.shared.append("brew self-update: skipping fetch — offline")
            return
        }
        guard let brew = cachedBrewPath else { return }
        isRunningFetch = true
        viewModel.update(state: .downloading(installed: info.installed, latest: info.latest, message: "Downloading update…"))
        UpdateLogStore.shared.append("brew self-update: fetching cask \(caskToken) for \(info.latest)")
        let cask = caskToken
        let started = Date()
        Task.detached(priority: .utility) { [weak self] in
            let result = Self.runBrewFetch(brew: brew, cask: cask)
            await self?.applyFetchResult(result, info: info, startedAt: started)
        }
    }

    private func applyFetchResult(_ result: Result<Void, BrewRunError>,
                                  info: BrewOutdatedInfo,
                                  startedAt: Date) {
        isRunningFetch = false
        let duration = String(format: "%.1f", -startedAt.timeIntervalSinceNow)
        switch result {
        case .success:
            viewModel.update(state: .readyToInstall(installed: info.installed, latest: info.latest))
            UpdateLogStore.shared.append("brew self-update: fetch ok \(info.latest) in \(duration)s — ready to install")
            prefetchReleaseNotes(for: info.latest)
        case .failure(let err):
            viewModel.update(state: .error(message: err.message))
            UpdateLogStore.shared.append("brew self-update: fetch failed in \(duration)s — \(err.message)")
        }
    }

    /// Kick off a background fetch of GitHub release notes so the NSAlert
    /// can render them inline when the user clicks "Restart and Update".
    /// Failures are silent — the alert just falls back to a notes-less layout.
    private func prefetchReleaseNotes(for version: String) {
        Task { @MainActor in
            _ = await BrewReleaseNotesService.shared.notes(for: version)
        }
    }

    /// Whether an outdated check should refresh the tap (`brew update`) first so
    /// the reported `latest` reflects the true newest cask version rather than a
    /// stale intermediate. Returns false when offline / Low Power Mode (so the
    /// check still runs against the existing tap and never stalls) or when a
    /// refresh is already in flight. Otherwise true if the tap has never been
    /// refreshed or the last refresh is older than the tap-staleness interval.
    private func shouldRefreshTapBeforeCheck() -> Bool {
        guard isOnline else { return false }
        if isRunningRefresh { return false }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return false }
        guard let last = viewModel.lastTapRefreshAt else { return true }
        return Date().timeIntervalSince(last) >= Self.defaultTapStalenessInterval
    }

    private func runTapRefresh() async {
        if isRunningRefresh { return }
        isRunningRefresh = true
        defer { isRunningRefresh = false }
        guard let brew = cachedBrewPath else { return }
        let online = isOnline
        guard online else {
            UpdateLogStore.shared.append("brew self-update: skipping `brew update` — offline")
            return
        }
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            UpdateLogStore.shared.append("brew self-update: skipping `brew update` — Low Power Mode")
            return
        }
        let started = Date()
        let result = await Task.detached(priority: .utility) {
            Self.runBrewUpdate(brew: brew)
        }.value
        let duration = String(format: "%.1f", -started.timeIntervalSinceNow)
        switch result {
        case .success:
            UpdateLogStore.shared.append("brew self-update: `brew update` ok duration=\(duration)s")
            // Only stamp the timestamp on success. On failure we leave it stale so
            // shouldRefreshTapBeforeCheck() retries on the next timer tick instead
            // of serving a stale `latest` for the full staleness window.
            viewModel.recordTapRefresh(at: Date())
        case .failure(let err):
            UpdateLogStore.shared.append("brew self-update: `brew update` failed in \(duration)s — \(err.message)")
        }
        // Chain an outdated check regardless: on success it reflects the freshly
        // refreshed tap; on failure it still refreshes the UI against the existing
        // tap. The next retry is driven by the timer because the timestamp stayed
        // stale. isRunningRefresh is still true here, so the chained check won't
        // re-enter the refresh branch.
        await MainActor.run { [weak self] in
            self?.runOutdatedCheck()
        }
    }

    // MARK: - Detection

    private func isInstalledViaCask() -> Bool {
        Self.caskroomPath(for: caskToken) != nil
    }

    private static func caskroomPath(for token: String) -> URL? {
        let candidates = [
            "/opt/homebrew/Caskroom/\(token)",
            "/usr/local/Caskroom/\(token)",
        ]
        for path in candidates {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    private static func locateBrewBinary() -> String? {
        let candidates = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    // MARK: - Process runners

    /// Runs `brew outdated --cask --json=v2 <token>` and parses the result.
    /// Returns nil if the cask is up to date, an info struct if outdated.
    fileprivate nonisolated static func runBrewOutdated(brew: String, cask: String) -> Result<BrewOutdatedInfo?, BrewRunError> {
        // `brew outdated --json=v2 --cask <token>` exits 1 (yes, one)
        // when the cask is outdated and 0 when up-to-date. The stdout
        // is valid JSON in both cases. `runProcess` treats any
        // non-zero exit as failure, which made every user with a
        // pending update see "Update Failed" with the JSON snippet
        // bleeding through as the error message — exactly the
        // condition we're trying to detect, mistaken for a runtime
        // error. Use the exit-code-tolerant variant and rely on the
        // JSON shape for the actual success/failure decision.
        let result = runProcess(executable: brew,
                                arguments: ["outdated", "--cask", "--json=v2", cask],
                                timeout: 30,
                                allowedExitCodes: [0, 1])
        switch result {
        case .failure(let err):
            return .failure(err)
        case .success(let output):
            guard let data = output.data(using: String.Encoding.utf8) else {
                return .failure(BrewRunError(message: "non-utf8 output"))
            }
            do {
                guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let casks = root["casks"] as? [[String: Any]] else {
                    return .failure(BrewRunError(message: "unexpected json structure"))
                }
                guard let entry = casks.first(where: { ($0["name"] as? String) == cask }) else {
                    return .success(nil)
                }
                let installed: String = {
                    if let arr = entry["installed_versions"] as? [String], let last = arr.last { return last }
                    if let s = entry["installed_version"] as? String { return s }
                    return "unknown"
                }()
                let latest = (entry["current_version"] as? String) ?? "unknown"
                return .success(BrewOutdatedInfo(installed: installed, latest: latest))
            } catch {
                return .failure(BrewRunError(message: "json parse: \(error.localizedDescription)"))
            }
        }
    }

    /// The version the tap offers for `channel`, read from the cask file itself.
    /// `brew info` refuses a cask the user has not trusted (Homebrew 7 tap
    /// trust), and brew trusts a cask only once it is installed by name, so a
    /// stable user asking about preview, or the reverse, would always be refused.
    fileprivate nonisolated static func runBrewCaskVersion(brew: String, channel: UpdateChannel) -> Result<String, BrewRunError> {
        switch runProcess(executable: brew, arguments: ["--repository", UpdateChannel.tap], timeout: 30) {
        case .failure(let err):
            return .failure(err)
        case .success(let output):
            let caskFile = URL(fileURLWithPath: output.trimmingCharacters(in: .whitespacesAndNewlines))
                .appendingPathComponent("Casks/\(channel.caskToken).rb")
            guard let body = try? String(contentsOf: caskFile, encoding: .utf8) else {
                return .failure(BrewRunError(message: "\(channel.fullCaskName) is not in the tap"))
            }
            guard let version = UpdateChannel.caskVersion(inCaskFile: body) else {
                return .failure(BrewRunError(message: "no version in \(caskFile.path)"))
            }
            return .success(version)
        }
    }

    /// Runs `brew update`. Returns success/failure so the caller can decide
    /// whether to record the tap-refresh timestamp (a failed refresh must NOT
    /// be recorded, or the staleness guard would treat the tap as fresh).
    fileprivate nonisolated static func runBrewUpdate(brew: String) -> Result<Void, BrewRunError> {
        switch runProcess(executable: brew, arguments: ["update"], timeout: 180) {
        case .success: return .success(())
        case .failure(let err): return .failure(err)
        }
    }

    /// Runs `brew fetch --cask <token>` to populate the cache without installing.
    /// Safe to call while the app is running.
    fileprivate nonisolated static func runBrewFetch(brew: String, cask: String) -> Result<Void, BrewRunError> {
        switch runProcess(executable: brew, arguments: ["fetch", "--cask", cask], timeout: 600) {
        case .success: return .success(())
        case .failure(let err): return .failure(err)
        }
    }

    /// Wraps Process with stdout capture and a hard timeout. By default
    /// only exit code 0 is treated as success; pass `allowedExitCodes`
    /// to whitelist additional codes (e.g. `brew outdated` exits 1
    /// when there are outdated items, which is a normal "yes" signal,
    /// not an error).
    private nonisolated static func runProcess(executable: String,
                                               arguments: [String],
                                               timeout: TimeInterval,
                                               allowedExitCodes: Set<Int32> = [0]) -> Result<String, BrewRunError> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        // Keep the parent env but force noninteractive defaults so brew never prompts.
        var env = ProcessInfo.processInfo.environment
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        env["HOMEBREW_NO_ANALYTICS"] = "1"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        // Homebrew forces colour whenever HOMEBREW_COLOR is set, even to "0",
        // and the escapes then land in the update log and error text.
        env["HOMEBREW_COLOR"] = nil
        env["HOMEBREW_NO_COLOR"] = "1"
        env["LC_ALL"] = "C"
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return .failure(BrewRunError(message: "spawn: \(error.localizedDescription)"))
        }

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning {
            if Date() >= deadline {
                process.terminate()
                return .failure(BrewRunError(message: "timed out after \(Int(timeout))s"))
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        let stdoutData = (try? stdoutPipe.fileHandleForReading.readToEnd()) ?? Data()
        let stderrData = (try? stderrPipe.fileHandleForReading.readToEnd()) ?? Data()
        let stdout = String(data: stdoutData, encoding: String.Encoding.utf8) ?? ""
        let stderr = String(data: stderrData, encoding: String.Encoding.utf8) ?? ""

        if !allowedExitCodes.contains(process.terminationStatus) {
            let snippet = stderr.isEmpty ? stdout : stderr
            let trimmed = snippet.split(separator: "\n").prefix(3).joined(separator: " ")
            return .failure(BrewRunError(message: "exit=\(process.terminationStatus) \(trimmed)"))
        }
        return .success(stdout)
    }
}
