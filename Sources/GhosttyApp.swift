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

enum TerminalOpenURLTarget: Equatable {
    case embeddedBrowser(URL)
    case external(URL)

    var url: URL {
        switch self {
        case let .embeddedBrowser(url), let .external(url):
            return url
        }
    }
}

enum TerminalOpenURLContext: Equatable {
    case standard
    case peerRelay
}

/// Relay surfaces are local renderers for a workspace owned by another host.
/// They have no local Workspace to receive an embedded browser panel, so never
/// let their links enter the synchronous workspace/browser mutation path.
func routeTerminalOpenURLTarget(
    _ target: TerminalOpenURLTarget,
    context: TerminalOpenURLContext
) -> TerminalOpenURLTarget {
    guard context == .peerRelay else { return target }
    return .external(target.url)
}

func decodeGhosttyOpenURL(
    _ pointer: UnsafePointer<CChar>?,
    length: UInt
) -> String? {
    guard let pointer, let count = Int(exactly: length) else { return nil }
    return String(data: Data(bytes: pointer, count: count), encoding: .utf8)
}

/// Claude Code turns a bare URL into an OSC 8 link with a pattern that runs to
/// the next space, so the Korean prose `(https://x/a)의` targets
/// `https://x/a)의`. A run of raw Hangul after an ASCII letter, digit, closing
/// bracket or quote is that attached particle, the same boundary the fork's
/// `url.zig` uses for detected links; punctuation may follow it (`a”에서`,
/// `a의」`). It must be cut from the raw text: `URL(string:)` would
/// percent-encode the Hangul into a valid-looking path.
func trimmingHangulProseTail(fromTerminalWebLink value: String) -> String {
    let lowercased = value.lowercased()
    guard lowercased.hasPrefix("http://") || lowercased.hasPrefix("https://") else { return value }

    var scalars = Array(value.unicodeScalars)
    var tailEnd = scalars.count
    while tailEnd > 0, isProseClosingScalar(scalars[tailEnd - 1]) {
        tailEnd -= 1
    }
    var tailStart = tailEnd
    while tailStart > 0, isHangulScalar(scalars[tailStart - 1]) {
        tailStart -= 1
    }
    guard tailStart < tailEnd, tailStart > 0 else { return value }
    let boundary = scalars[tailStart - 1]
    let asciiBoundary = boundary.isASCII
        && (boundary.properties.isAlphabetic || ("0"..."9").contains(boundary) || ")]}".unicodeScalars.contains(boundary))
    guard asciiBoundary || isNonASCIIClosingPunctuation(boundary) else { return value }
    scalars.removeSubrange(tailStart...)

    let openers: [Unicode.Scalar: Unicode.Scalar] = [")": "(", "]": "[", "}": "{"]
    while let last = scalars.last {
        if ".,;:!?".unicodeScalars.contains(last) || isNonASCIIClosingPunctuation(last) {
            scalars.removeLast()
            continue
        }
        guard let opener = openers[last] else { break }
        let opened = scalars.filter { $0 == opener }.count
        let closed = scalars.filter { $0 == last }.count
        guard closed > opened else { break }
        scalars.removeLast()
    }
    return String(String.UnicodeScalarView(scalars))
}

private func isProseClosingScalar(_ scalar: Unicode.Scalar) -> Bool {
    ".,;:!?)]}".unicodeScalars.contains(scalar) || isNonASCIIClosingPunctuation(scalar)
}

/// `”`, `’`, `」` and `。`, but not an opening mark such as `「` or `(`: Hangul
/// after an opening mark (`wiki/(한글)`) is part of the address.
private func isNonASCIIClosingPunctuation(_ scalar: Unicode.Scalar) -> Bool {
    guard !scalar.isASCII else { return false }
    switch scalar.properties.generalCategory {
    case .closePunctuation, .finalPunctuation, .otherPunctuation:
        return true
    default:
        return false
    }
}

private func isHangulScalar(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x1100...0x11FF, 0x3130...0x318F, 0xA960...0xA97F, 0xAC00...0xD7AF, 0xD7B0...0xD7FF:
        return true
    default:
        return false
    }
}

enum GhosttyDefaultBackgroundUpdateScope: Int {
    case unscoped = 0
    case app = 1
    case surface = 2

    var logLabel: String {
        switch self {
        case .unscoped: return "unscoped"
        case .app: return "app"
        case .surface: return "surface"
        }
    }
}

/// Coalesces Ghostty background notifications so consumers only observe
/// the latest runtime background for a burst of updates.
final class GhosttyDefaultBackgroundNotificationDispatcher {
    private let coalescer: NotificationBurstCoalescer
    private let postNotification: ([AnyHashable: Any]) -> Void
    private var pendingUserInfo: [AnyHashable: Any]?
    private var pendingEventId: UInt64 = 0
    private var pendingSource: String = "unspecified"
    private let logEvent: ((String) -> Void)?

    init(
        delay: TimeInterval = 1.0 / 30.0,
        logEvent: ((String) -> Void)? = nil,
        postNotification: @escaping ([AnyHashable: Any]) -> Void = { userInfo in
            NotificationCenter.default.post(
                name: .ghosttyDefaultBackgroundDidChange,
                object: nil,
                userInfo: userInfo
            )
        }
    ) {
        coalescer = NotificationBurstCoalescer(delay: delay)
        self.logEvent = logEvent
        self.postNotification = postNotification
    }

    func signal(backgroundColor: NSColor, opacity: Double, eventId: UInt64, source: String) {
        let signalOnMain = { [self] in
            pendingEventId = eventId
            pendingSource = source
            pendingUserInfo = [
                GhosttyNotificationKey.backgroundColor: backgroundColor,
                GhosttyNotificationKey.backgroundOpacity: opacity,
                GhosttyNotificationKey.backgroundEventId: NSNumber(value: eventId),
                GhosttyNotificationKey.backgroundSource: source
            ]
            logEvent?(
                "bg notify queued id=\(eventId) source=\(source) color=\(backgroundColor.hexString()) opacity=\(String(format: "%.3f", opacity))"
            )
            coalescer.signal { [self] in
                guard let userInfo = pendingUserInfo else { return }
                let eventId = pendingEventId
                let source = pendingSource
                pendingUserInfo = nil
                logEvent?("bg notify flushed id=\(eventId) source=\(source)")
                logEvent?("bg notify posting id=\(eventId) source=\(source)")
                postNotification(userInfo)
                logEvent?("bg notify posted id=\(eventId) source=\(source)")
            }
        }

        if Thread.isMainThread {
            signalOnMain()
        } else {
            DispatchQueue.main.async(execute: signalOnMain)
        }
    }
}

/// What a terminal link needs to be read as a path: the pane's directory as the
/// shell last reported it (nil when unknown) and how to ask whether a path exists.
struct TerminalRelativePathContext {
    let workingDirectory: String?
    let fileExists: (String) -> Bool

    static func live(workingDirectory: String?) -> TerminalRelativePathContext {
        TerminalRelativePathContext(
            workingDirectory: workingDirectory,
            fileExists: { FileManager.default.fileExists(atPath: $0) }
        )
    }
}

/// Drops the position a compiler or test runner appends to a path: a pytest
/// `::node` and a trailing `:line[:col]`, plus the colon that ends a diagnostic.
func strippingTerminalPathSuffix(_ value: String) -> String {
    var path = value
    if let node = path.range(of: "::") {
        path = String(path[..<node.lowerBound])
    }
    while path.hasSuffix(":") { path.removeLast() }
    for _ in 0..<2 {
        guard let colon = path.lastIndex(of: ":") else { break }
        let tail = path[path.index(after: colon)...]
        guard !tail.isEmpty, tail.allSatisfy(\.isASCII), tail.allSatisfy(\.isNumber) else { break }
        path = String(path[..<colon])
    }
    return path
}

private func terminalLinkLooksLikeRelativePath(_ value: String) -> Bool {
    value.hasPrefix("./") || value.hasPrefix("../") || value.hasPrefix("~/") || value.contains("/")
}

/// True when the scheme-less text reads as a web address once the browser
/// resolver has turned it into a URL: `localhost`, an IPv4 or IPv6 literal, or
/// a dotted name whose last label is letters (an IDN label counts in its
/// `xn--` form). The host comes from the normalized URL, so case, a trailing
/// dot, and userinfo do not change the answer.
func terminalLinkStartsWithWebHost(_ value: String) -> Bool {
    guard let url = resolveBrowserNavigableURL(value),
          let host = BrowserInsecureHTTPSettings.normalizeHost(url.host ?? "") else { return false }
    if host == "localhost" || host.contains(":") { return true }
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    if labels.count == 4,
       labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) && Int($0).map { $0 <= 255 } == true }) {
        return true
    }
    guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty }), let last = labels.last else { return false }
    return last.hasPrefix("xn--") || (last.count >= 2 && last.allSatisfy { $0.isASCII && $0.isLetter })
}

/// True for the text the resolver answers with a file-existence check.
func terminalLinkNeedsFileCheck(_ rawValue: String) -> Bool {
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !NSString(string: trimmed).isAbsolutePath else { return false }
    if let scheme = URL(string: trimmed)?.scheme, !scheme.isEmpty { return false }
    return terminalLinkLooksLikeRelativePath(trimmed)
}

/// `relativePaths` turns on reading scheme-less paths as files. With it nil a
/// scheme-less value is treated as a web address, the behaviour relay panes keep.
func resolveTerminalOpenURLTarget(
    _ rawValue: String,
    relativePaths: TerminalRelativePathContext? = nil
) -> TerminalOpenURLTarget? {
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    if NSString(string: trimmed).isAbsolutePath {
        guard relativePaths != nil else {
            return .external(URL(fileURLWithPath: trimmed))
        }
        let path = strippingTerminalPathSuffix(trimmed)
        guard !path.isEmpty else { return nil }
        return .external(URL(fileURLWithPath: path))
    }

    if let parsed = URL(string: trimmed),
       let scheme = parsed.scheme?.lowercased() {
        if scheme == "file", !parsed.path.hasPrefix("/") {
            // `file:23` from a diagnostic is a line number, not a location.
            return nil
        }
        if scheme == "http" || scheme == "https" {
            guard BrowserInsecureHTTPSettings.normalizeHost(parsed.host ?? "") != nil else {
                return .external(parsed)
            }
            return .embeddedBrowser(parsed)
        }
        return .external(parsed)
    }

    if let relativePaths, terminalLinkLooksLikeRelativePath(trimmed) {
        let path = strippingTerminalPathSuffix(trimmed)
        guard !path.isEmpty else { return nil }
        var resolved: String?
        if path.hasPrefix("~/") {
            resolved = NSString(string: path).expandingTildeInPath
        } else if let directory = relativePaths.workingDirectory, !directory.isEmpty {
            resolved = URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: directory, isDirectory: true))
                .standardizedFileURL.path
        }
        if let resolved, relativePaths.fileExists(resolved) {
            return .external(URL(fileURLWithPath: resolved))
        }
        // A file that is not there opens nothing, unless the text starts with
        // a web host: `example.com/docs` has no file behind it and is a page.
        guard terminalLinkStartsWithWebHost(trimmed) else { return nil }
    }

    if let webURL = resolveBrowserNavigableURL(trimmed) {
        guard BrowserInsecureHTTPSettings.normalizeHost(webURL.host ?? "") != nil else {
            return .external(webURL)
        }
        return .embeddedBrowser(webURL)
    }

    guard let fallback = URL(string: trimmed) else { return nil }
    return .external(fallback)
}

final class GhosttySurfaceCallbackContext {
    weak var surfaceView: GhosttyNSView?
    weak var terminalSurface: TerminalSurface?
    let surfaceId: UUID
    let cachedTabId: UUID?
    let renderTokenProbe = RenderTokenProbe()

    init(surfaceView: GhosttyNSView, terminalSurface: TerminalSurface) {
        self.surfaceView = surfaceView
        self.terminalSurface = terminalSurface
        self.surfaceId = terminalSurface.id
        self.cachedTabId = terminalSurface.tabId
    }

    var tabId: UUID? {
        cachedTabId
    }

    var runtimeSurface: ghostty_surface_t? {
        terminalSurface?.surface ?? surfaceView?.terminalSurface?.surface
    }
}

/// Release builds use the probe for Diagnostics' Surface & Render stall check;
/// DEBUG socket tooling uses it for ground-truth frame capture.
enum RenderTokenProbeOutcome: String {
    case presented
    case discarded
    case backendFailed = "backend_failed"
    case unknown
    case rejected
    case timeout

    static func from(failureStatusRawValue status: Int) -> RenderTokenProbeOutcome {
        switch status {
        case Int(GHOSTTY_RENDER_PRESENTATION_DISCARDED.rawValue):
            return .discarded
        case Int(GHOSTTY_RENDER_PRESENTATION_BACKEND_FAILED.rawValue):
            return .backendFailed
        default:
            return .unknown
        }
    }
}

struct RenderTokenProbeResult {
    let token: UInt64
    let outcome: RenderTokenProbeOutcome
    let latencyMilliseconds: Double
    let callbackOnMain: Bool?
    let callbackStatus: Int?
}

final class RenderTokenProbe {
    private struct Pending {
        let token: UInt64
        let startedAt: UInt64
    }

    private let condition = NSCondition()
    private var nextToken: UInt64 = 0
    private var pending: Pending?
    private var completed: RenderTokenProbeResult?

    func begin() -> UInt64? {
        condition.lock()
        defer { condition.unlock() }
        guard pending == nil else { return nil }

        nextToken &+= 1
        if nextToken == 0 { nextToken = 1 }
        pending = Pending(token: nextToken, startedAt: DispatchTime.now().uptimeNanoseconds)
        completed = nil
        return nextToken
    }

    func reject(token: UInt64) {
        complete(
            token: token,
            outcome: .rejected,
            callbackOnMain: nil,
            callbackStatus: nil
        )
    }

    func present(token: UInt64) {
        complete(
            token: token,
            outcome: .presented,
            callbackOnMain: Thread.isMainThread,
            callbackStatus: 0
        )
    }

    func fail(token: UInt64, status: ghostty_render_presentation_status_e) {
        complete(
            token: token,
            outcome: .from(failureStatusRawValue: Int(status.rawValue)),
            callbackOnMain: Thread.isMainThread,
            callbackStatus: Int(status.rawValue)
        )
    }

    /// The finished result for `token`, without waiting; nil while pending.
    func poll(token: UInt64) -> RenderTokenProbeResult? {
        condition.lock()
        defer { condition.unlock() }
        guard let completed, completed.token == token else { return nil }
        return completed
    }

    /// Stops waiting for `token`, so a later `begin` can start a new probe.
    func cancel(token: UInt64) {
        condition.lock()
        defer { condition.unlock() }
        if pending?.token == token { pending = nil }
    }

    func wait(token: UInt64, timeout: TimeInterval) -> RenderTokenProbeResult {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while completed?.token != token && pending?.token == token {
            if !condition.wait(until: deadline) { break }
        }
        if let completed, completed.token == token { return completed }

        let startedAt = pending?.token == token ? pending?.startedAt : nil
        if pending?.token == token { pending = nil }
        let now = DispatchTime.now().uptimeNanoseconds
        return RenderTokenProbeResult(
            token: token,
            outcome: .timeout,
            latencyMilliseconds: Self.milliseconds(from: startedAt, to: now),
            callbackOnMain: nil,
            callbackStatus: nil
        )
    }

    private func complete(
        token: UInt64,
        outcome: RenderTokenProbeOutcome,
        callbackOnMain: Bool?,
        callbackStatus: Int?
    ) {
        condition.lock()
        defer { condition.unlock() }
        guard let pending, pending.token == token else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        self.pending = nil
        completed = RenderTokenProbeResult(
            token: token,
            outcome: outcome,
            latencyMilliseconds: Self.milliseconds(from: pending.startedAt, to: now),
            callbackOnMain: callbackOnMain,
            callbackStatus: callbackStatus
        )
        condition.broadcast()
    }

    private static func milliseconds(from startedAt: UInt64?, to now: UInt64) -> Double {
        guard let startedAt else { return 0 }
        return Double(now &- startedAt) / 1_000_000
    }
}

// Minimal Ghostty wrapper for terminal rendering
// This uses libghostty (GhosttyKit.xcframework) for actual terminal emulation

// MARK: - Ghostty Environment

/// The environment the embedded ghostty library reads.
///
/// This has to finish before `ghostty_init`, and it is not merely tidier that
/// way. `ghostty_init` records the address of the process environment block,
/// and libc moves that block when `setenv` adds a name that was not already
/// there. Every addition after `ghostty_init` therefore leaves ghostty reading
/// an address that no longer holds the environment.
///
/// A Finder, Dock or `brew` launch supplies neither `TERM` nor `TERM_PROGRAM`,
/// so the five values below are all additions and the block does move. Launch
/// the same build from a shell and they already exist, `setenv` overwrites in
/// place, and nothing moves — which is why this only ever showed up for people
/// who start the app the ordinary way.
///
/// What it broke was every ghostty call that resolves an XDG path, which since
/// the zig 0.16 sync reads the recorded block rather than the live environment.
/// The startup config load survived because it runs before this ran at all;
/// what did not were the two things that resolve a path later. "Ghostty
/// Settings…" received an empty path and did nothing, and Reload Configuration
/// built a config with the user's file missing from it — measured as a grid of
/// 48x84 becoming 43x84, the `font-size = 12` in that file having been lost.
enum GhosttyEnvironment {
    private static var configured = false

    /// True once `ghostty_init` has recorded where the environment block lives.
    /// From here on an addition moves the block out from under it.
    private(set) static var ghosttyRecordedEnvironment = false

    /// Safe to call more than once; only the first call touches the
    /// environment. Both entry points into ghostty call it, because either can
    /// be the one that runs first.
    static func configureOnce() {
        guard !configured else { return }
        configured = true
        configure()
    }

    /// Call immediately after `ghostty_init` returns. Arms the check below.
    static func noteGhosttyInitialized() {
        ghosttyRecordedEnvironment = true
    }

    /// Whether writing a name is safe at a given point.
    ///
    /// Overwriting a name that is already there is always safe — libc replaces
    /// that one entry and the block stays put. Adding one is safe only before
    /// `ghostty_init`, because the array has to grow and libc moves it.
    static func writeIsSafe(isAddition: Bool, ghosttyRecordedEnvironment: Bool) -> Bool {
        !isAddition || !ghosttyRecordedEnvironment
    }

    /// Every environment write meant for ghostty goes through here.
    ///
    /// An addition after `ghostty_init` moves the block ghostty recorded, so
    /// this repairs it — `ghostty_sync_environ` hands ghostty the new address.
    /// The repair is not a licence to write late: the ordering is still the
    /// thing to fix, and a DEBUG build says which value to move. But a user
    /// running a release build gets their config either way.
    ///
    /// Both steps are deliberate. Refusing the write would trade a broken
    /// setting for a missing one, and syncing on every write would cost a walk
    /// of the environment for the overwrites that never needed it.
    static func setValue(_ value: String, forName name: String) {
        let isAddition = getenv(name) == nil
        let needsRepair = !writeIsSafe(
            isAddition: isAddition,
            ghosttyRecordedEnvironment: ghosttyRecordedEnvironment
        )
        #if DEBUG
        if needsRepair {
            dlog("ghostty.env.added_after_init name=\(name) — ghostty's recorded environment block has moved; re-syncing, but this write belongs before ghostty_init")
        }
        #endif
        setenv(name, value, 1)
        if needsRepair {
            ghostty_sync_environ()
        }
    }

    static let ghosttyAppResourcesDirectory = "/Applications/Ghostty.app/Contents/Resources/ghostty"

    /// The bundled directory wins over an inherited one. libghostty looks up
    /// `theme = <name>` only there, and themes that ship with term-mesh, such
    /// as Merino Dark, exist in no other copy. A term-mesh launched from a
    /// Ghostty shell inherits Ghostty.app's directory, so every such theme was
    /// dropped and panes drew Ghostty's default colors while the Settings
    /// preview, which searches the bundle itself, showed the theme.
    static func resourcesDirectory(
        inherited: String?,
        bundled: String?,
        ghosttyAppResources: String = ghosttyAppResourcesDirectory,
        fileExists: (String) -> Bool
    ) -> String? {
        if let bundled, fileExists((bundled as NSString).appendingPathComponent("themes")) {
            return bundled
        }
        if let inherited, !inherited.isEmpty {
            return inherited
        }
        if fileExists(ghosttyAppResources) {
            return ghosttyAppResources
        }
        if let bundled, fileExists(bundled) {
            return bundled
        }
        return nil
    }

    private static func configure() {
        let inheritedResourcesDir = getenv("GHOSTTY_RESOURCES_DIR").map { String(cString: $0) }
        if let resolvedResourcesDir = resourcesDirectory(
            inherited: inheritedResourcesDir,
            bundled: Bundle.main.resourceURL?.appendingPathComponent("ghostty").path,
            fileExists: { FileManager.default.fileExists(atPath: $0) }
        ), resolvedResourcesDir != inheritedResourcesDir {
            setValue(resolvedResourcesDir, forName: "GHOSTTY_RESOURCES_DIR")
        }

        if getenv("TERM") == nil {
            setValue("xterm-ghostty", forName: "TERM")
        }

        // A terminal that launched term-mesh leaves its own name here, and the
        // daemon and every headless agent inherit it. Ghostty is what a pane
        // actually is, so the name is set outright rather than only when the
        // slot is empty.
        setValue("ghostty", forName: "TERM_PROGRAM")

        // Warp leaves more than a name: a client version and a protocol
        // version, and a CLI agent finding both will speak Warp's own
        // notification protocol instead of raising a plain one. A pane's
        // environment is a copy of this process's and Ghostty's env_vars can
        // only add to that copy, so the variables have to go from here.
        for key in ProcessInfo.processInfo.environment.keys where key.hasPrefix("WARP_") {
            unsetenv(key)
        }

        if let resourcesDir = getenv("GHOSTTY_RESOURCES_DIR").flatMap({ String(cString: $0) }) {
            let resourcesURL = URL(fileURLWithPath: resourcesDir)
            let resourcesParent = resourcesURL.deletingLastPathComponent()
            let dataDir = resourcesParent.path
            let manDir = resourcesParent.appendingPathComponent("man").path

            appendEnvPathIfMissing(
                "XDG_DATA_DIRS",
                path: dataDir,
                defaultValue: "/usr/local/share:/usr/share"
            )
            appendEnvPathIfMissing("MANPATH", path: manDir)
        }
    }

    private static func appendEnvPathIfMissing(_ key: String, path: String, defaultValue: String? = nil) {
        if path.isEmpty { return }
        var current = getenv(key).flatMap { String(cString: $0) } ?? ""
        if current.isEmpty, let defaultValue {
            current = defaultValue
        }
        if current.split(separator: ":").contains(Substring(path)) {
            return
        }
        let updated = current.isEmpty ? path : "\(current):\(path)"
        setValue(updated, forName: key)
    }
}

// MARK: - Ghostty App Singleton

/// Which of Ghostty's soft-reload requests still need to run; see
/// `GhosttyApp.requestSoftReload`.
struct SoftReloadCoalescer {
    private(set) var fullReloadGeneration: UInt64 = 0
    private(set) var pending = false

    mutating func noteFullReload() {
        fullReloadGeneration &+= 1
    }

    /// The generation to hand back to `takePending`, or nil when a request
    /// is already waiting and this one joins it.
    mutating func request() -> UInt64? {
        guard !pending else { return nil }
        pending = true
        return fullReloadGeneration
    }

    /// Whether the waiting request still needs to run: not when a full reload
    /// happened after it was made.
    mutating func takePending(requestedAt generation: UInt64) -> Bool {
        pending = false
        return generation == fullReloadGeneration
    }
}

class GhosttyApp {
    static let shared = GhosttyApp()
    private static let backgroundLogTimestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// Injected notification service (defaults to singleton for backward compatibility).
    @MainActor lazy var notifications: any NotificationService = TerminalNotificationStore.shared

    private(set) var app: ghostty_app_t?
    private(set) var config: ghostty_config_t?
    private(set) var defaultBackgroundColor: NSColor = .windowBackgroundColor
    private(set) var defaultForegroundColor: NSColor = .textColor
    private(set) var defaultBackgroundOpacity: Double = 1.0
    private static func resolveBackgroundLogURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let explicitPath = environment["TERMMESH_DEBUG_BG_LOG"] ?? environment["CMUX_DEBUG_BG_LOG"],
           !explicitPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: explicitPath)
        }

        if let debugLogPath = environment["TERMMESH_DEBUG_LOG"] ?? environment["CMUX_DEBUG_LOG"],
           !debugLogPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let baseURL = URL(fileURLWithPath: debugLogPath)
            let extensionSeparatorIndex = baseURL.lastPathComponent.lastIndex(of: ".")
            let stem = extensionSeparatorIndex.map { String(baseURL.lastPathComponent[..<$0]) } ?? baseURL.lastPathComponent
            let bgName = "\(stem)-bg.log"
            return baseURL.deletingLastPathComponent().appendingPathComponent(bgName)
        }

        return URL(fileURLWithPath: "/tmp/term-mesh-bg.log")
    }

    let backgroundLogEnabled = {
        if termMeshEnv("DEBUG_BG") == "1" {
            return true
        }
        if termMeshEnv("DEBUG_LOG") != nil {
            return true
        }
        if ProcessInfo.processInfo.environment["GHOSTTYTABS_DEBUG_BG"] == "1" {
            return true
        }
        if UserDefaults.standard.bool(forKey: "termMeshDebugBG") {
            return true
        }
        return UserDefaults.standard.bool(forKey: "GhosttyTabsDebugBG")
    }()
    private let backgroundLogURL = GhosttyApp.resolveBackgroundLogURL()
    private let backgroundLogStartUptime = ProcessInfo.processInfo.systemUptime
    private let backgroundLogLock = NSLock()
    private var backgroundLogSequence: UInt64 = 0
    private var appObservers: [NSObjectProtocol] = []
    private var backgroundEventCounter: UInt64 = 0
    private var defaultBackgroundUpdateScope: GhosttyDefaultBackgroundUpdateScope = .unscoped
    private var softReloads = SoftReloadCoalescer()
    private var defaultBackgroundScopeSource: String = "initialize"
    private lazy var defaultBackgroundNotificationDispatcher: GhosttyDefaultBackgroundNotificationDispatcher =
        // Theme chrome should track terminal theme changes in the same frame.
        // Keep coalescing semantics, but flush in the next main turn instead of waiting ~1 frame.
        GhosttyDefaultBackgroundNotificationDispatcher(delay: 0, logEvent: { [weak self] message in
            guard let self, self.backgroundLogEnabled else { return }
            self.logBackground(message)
        })

    // Scroll lag tracking
    private(set) var isScrolling = false
    private var scrollLagSampleCount = 0
    private var scrollLagTotalMs: Double = 0
    private var scrollLagMaxMs: Double = 0
    private let scrollLagThresholdMs: Double = 25  // Alert if tick takes >25ms during scroll
    private var scrollEndTimer: DispatchWorkItem?

    func markScrollActivity(hasMomentum: Bool, momentumEnded: Bool) {
        // Cancel any pending scroll-end timer
        scrollEndTimer?.cancel()
        scrollEndTimer = nil

        if momentumEnded {
            // Trackpad momentum ended - scrolling is done
            endScrollSession()
        } else if hasMomentum {
            // Trackpad scrolling with momentum - wait for momentum to end
            isScrolling = true
        } else {
            // Mouse wheel or non-momentum scroll - use timeout
            isScrolling = true
            let timer = DispatchWorkItem { [weak self] in
                self?.endScrollSession()
            }
            scrollEndTimer = timer
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: timer)
        }
    }

    private func endScrollSession() {
        guard isScrolling else { return }
        isScrolling = false

        // Report accumulated lag stats if any exceeded threshold
        if scrollLagSampleCount > 0 {
            let avgLag = scrollLagTotalMs / Double(scrollLagSampleCount)
            let maxLag = scrollLagMaxMs
            let samples = scrollLagSampleCount
            let threshold = scrollLagThresholdMs
            if maxLag > threshold {
                SentrySDK.capture(message: "Scroll lag detected") { scope in
                    scope.setLevel(.warning)
                    scope.setContext(value: [
                        "samples": samples,
                        "avg_ms": String(format: "%.2f", avgLag),
                        "max_ms": String(format: "%.2f", maxLag),
                        "threshold_ms": threshold
                    ], key: "scroll_lag")
                }
            }
            // Reset stats
            scrollLagSampleCount = 0
            scrollLagTotalMs = 0
            scrollLagMaxMs = 0
        }
    }

    private init() {
        initializeGhostty()
    }

    #if DEBUG
    private static let initLogPath = "/tmp/term-mesh-ghostty-init.log"

    private static func initLog(_ message: String) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] \(message)\n"
        if let handle = FileHandle(forWritingAtPath: initLogPath) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: initLogPath, contents: line.data(using: .utf8))
        }
    }

    private static func dumpConfigDiagnostics(_ config: ghostty_config_t, label: String) {
        let count = Int(ghostty_config_diagnostics_count(config))
        guard count > 0 else {
            initLog("ghostty diagnostics (\(label)): none")
            return
        }
        initLog("ghostty diagnostics (\(label)): count=\(count)")
        for i in 0..<count {
            let diag = ghostty_config_get_diagnostic(config, UInt32(i))
            let msg = String(cString: diag.message)
            initLog("  [\(i)] \(msg)")
        }
    }
    #endif

    private func initializeGhostty() {
        // Every environment change has to land before ghostty_init, which
        // records where the environment block lives. See GhosttyEnvironment.
        GhosttyEnvironment.configureOnce()

        // Ensure TUI apps can use colors even if NO_COLOR is set in the launcher env.
        if getenv("NO_COLOR") != nil {
            unsetenv("NO_COLOR")
        }
        // Clear CLAUDECODE so terminals spawned by term-mesh don't inherit it
        // from a parent Claude Code session (Claude Code refuses to start
        // inside another CLAUDECODE session).
        if getenv("CLAUDECODE") != nil {
            unsetenv("CLAUDECODE")
        }

        // Initialize Ghostty library first
        let result = ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv)
        // From here the environment block ghostty recorded must not move, so
        // any later addition is a bug worth hearing about.
        GhosttyEnvironment.noteGhosttyInitialized()
        if result != GHOSTTY_SUCCESS {
            Logger.ui.error("Failed to initialize ghostty: \(result, privacy: .public)")
            return
        }

        // Load config
        guard let primaryConfig = ghostty_config_new() else {
            Logger.ui.error("Failed to create ghostty config")
            return
        }

        // Load default config (includes user config). If this fails hard (e.g. due to
        // invalid user config), ghostty_app_new may return nil; we fall back below.
        loadDefaultConfigFilesWithLegacyFallback(primaryConfig)
        updateDefaultBackground(from: primaryConfig, source: "initialize.primaryConfig")

        // Create runtime config with callbacks
        let wakeupCallback: ghostty_runtime_wakeup_cb = { userdata in
            DispatchQueue.main.async {
                GhosttyApp.shared.tick()
            }
        }
        let actionCallback: ghostty_runtime_action_cb = { app, target, action in
            return GhosttyApp.shared.handleAction(target: target, action: action)
        }
        let readClipboardCallback: ghostty_runtime_read_clipboard_cb = { userdata, location, state, mimes, mimeCount, listOnly in
            // STARTED means we will complete the request, so ghostty keeps the
            // request state alive; any other result makes ghostty free it.
            // Mismatching this leaks or double-frees the request — see ghostty
            // src/apprt/embedded.zig `readClipboard`. term-mesh serves text only.
            guard let callbackContext = GhosttyApp.callbackContext(from: userdata),
                  let surface = callbackContext.runtimeSurface else {
                return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
            }

            guard let pasteboard = GhosttyPasteboardHelper.pasteboard(for: location) else {
                return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
            }
            let textMime = GhosttyApp.requestedTextMime(mimes, count: mimeCount)
            let text = GhosttyPasteboardHelper.stringContents(from: pasteboard)
            if textMime == nil && !listOnly { return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE }
            let available = text == nil ? [] : ["text/plain"]
            guard let textMime, !listOnly else {
                GhosttyApp.completeClipboardText(surface, mime: nil, text: "", available: available, state: state)
                return GHOSTTY_CLIPBOARD_READ_STARTED
            }
            let value = text ?? ""

            // A picture or a Finder file pastes as a local PATH, which is what a
            // CLI agent can act on. That path is meaningless on a peer, so when
            // THIS pane is remote the bytes are sent across first and the peer's
            // path is pasted instead. A local pane keeps the local path even
            // while a relay is open — the pane decides, not the app. The copy
            // runs off the main thread and completes later so a multi-megabyte
            // screenshot does not freeze the UI. The clipboard callback already
            // runs on the main actor, which is where the pane graph lives; only
            // the copy moves off it.
            //
            // Returning true keeps only the *request* allocation alive.
            // libghostty does NOT keep the surface alive: `ghostty_surface_free`
            // destroys it synchronously with no pending-request drain, and
            // `ghostty_surface_complete_clipboard_request` dereferences the
            // pointer unconditionally (ghostty src/apprt/embedded.zig). Closing
            // the pane mid-transfer would therefore complete onto freed memory,
            // so the completion below re-checks that the pane still owns this
            // exact surface. There is no exported way to release an abandoned
            // request, so skipping it leaks ghostty's small request allocation —
            // the correct trade against a use-after-free.
            // A path copied in a pane, and one from "Copy Selected Path", can
            // name a file on another host. `PanePathPaste` decides what the
            // pane being pasted into gets. Completed later for the same
            // reasons as the transfer below, with the same freed-surface check.
            let targetPanelId = callbackContext.surfaceId
            let decision = MainActor.assumeIsolated {
                PanePathPaste.decision(for: pasteboard, intoPanel: targetPanelId)
            }
            if case .text = decision {
                GhosttyApp.completeClipboardText(
                    surface, mime: textMime, text: value, available: available, state: state)
                return GHOSTTY_CLIPBOARD_READ_STARTED
            }
            if case .deferred(let resolve) = decision {
                let transferIndicator = MainActor.assumeIsolated {
                    callbackContext.terminalSurface?.hostedView
                }
                transferIndicator?.beginRemotePasteTransfer()
                Task { @MainActor in
                    let resolved = await resolve()
                    transferIndicator?.endRemotePasteTransfer()
                    guard let liveSurface = callbackContext.runtimeSurface, liveSurface == surface else { return }
                    GhosttyApp.completeClipboardText(
                        surface, mime: textMime, text: resolved ?? value, available: available, state: state)
                }
                return GHOSTTY_CLIPBOARD_READ_STARTED
            }

            if let localPath = RemotePasteTransfer.localPath(from: value),
               let target = MainActor.assumeIsolated({
                   RemotePasteTransfer.destination(for: callbackContext)
               }) {
                let transferIndicator = MainActor.assumeIsolated {
                    callbackContext.terminalSurface?.hostedView
                }
                transferIndicator?.beginRemotePasteTransfer()
                DispatchQueue.global(qos: .userInitiated).async {
                    let remotePath = RemotePasteTransfer.send(localPath: localPath, to: target)
                    DispatchQueue.main.async {
                        transferIndicator?.endRemotePasteTransfer()
                        // `value` is already shell-escaped for a local paste.
                        // The peer's copy keeps the original file name
                        // ("Screenshot ... at 16.30.00.png"), so it needs the
                        // same escaping or the shell splits it into arguments.
                        let pasted = remotePath.map(GhosttyNSView.escapeDropForShell) ?? value
                        // `terminalSurface` is weak and its `surface` is cleared
                        // before the free, so a surviving identical pointer means
                        // the pane still owns this surface.
                        guard let liveSurface = callbackContext.runtimeSurface,
                              liveSurface == surface
                        else {
                            #if DEBUG
                            dlog("clipboard.complete.skipped surface=gone")
                            #endif
                            return
                        }
                        GhosttyApp.completeClipboardText(
                            surface, mime: textMime, text: pasted, available: available, state: state)
                    }
                }
                return GHOSTTY_CLIPBOARD_READ_STARTED
            }

            GhosttyApp.completeClipboardText(
                surface, mime: textMime, text: value, available: available, state: state)
            return GHOSTTY_CLIPBOARD_READ_STARTED
        }
        let confirmReadClipboardCallback: ghostty_runtime_confirm_read_clipboard_cb = { userdata, confirm, state, _ in
            guard let callbackContext = GhosttyApp.callbackContext(from: userdata),
                  let surface = callbackContext.runtimeSurface else { return }

            // term-mesh approves clipboard reads without a dialog, as before the
            // 2026-08 ghostty-org merge; complete with exactly what was offered.
            var completion = ghostty_clipboard_complete_s(
                contents: confirm.pointee.contents,
                contents_len: confirm.pointee.contents_len,
                available: confirm.pointee.available,
                available_len: confirm.pointee.available_len,
                confirmed: true,
                remember: false)
            ghostty_surface_complete_clipboard_request(surface, &completion, state)
        }
        let writeClipboardCallback: ghostty_runtime_write_clipboard_cb = { userdata, location, content, len, _ in
            // Write clipboard
            guard len > 0 else { return }
            let sourcePanelId = GhosttyApp.callbackContext(from: userdata)?.surfaceId
            let buffer = UnsafeBufferPointer(start: content, count: Int(len))

            var fallback: String?
            for item in buffer {
                let dataPtr = item.data
                // Contents are length-delimited and not guaranteed to be
                // null-terminated since the 2026-08 ghostty-org merge.
                let value = String(
                    decoding: UnsafeRawBufferPointer(start: dataPtr, count: item.len),
                    as: UTF8.self)

                if String(cString: item.mime).hasPrefix("text/plain") {
                    GhosttyPasteboardHelper.writeString(value, to: location, copiedIn: sourcePanelId)
                    return
                }

                if fallback == nil {
                    fallback = value
                }
            }

            if let fallback {
                GhosttyPasteboardHelper.writeString(fallback, to: location, copiedIn: sourcePanelId)
            }
        }
        let closeSurfaceCallback: ghostty_runtime_close_surface_cb = { userdata, needsConfirmClose in
            guard let callbackContext = GhosttyApp.callbackContext(from: userdata) else { return }
            let callbackSurfaceId = callbackContext.surfaceId
            let callbackTabId = callbackContext.tabId

#if DEBUG
            termMeshWriteChildExitProbe(
                [
                    "probeCloseSurfaceNeedsConfirm": needsConfirmClose ? "1" : "0",
                    "probeCloseSurfaceTabId": callbackTabId?.uuidString ?? "",
                    "probeCloseSurfaceSurfaceId": callbackSurfaceId.uuidString,
                ],
                increments: ["probeCloseSurfaceCbCount": 1]
            )
#endif

            DispatchQueue.main.async {
                // A surface no workspace owns any more is a duplicate or stale callback.
                guard let app = AppDelegate.shared,
                      let owner = app.ghosttyCallbackOwner(
                          surfaceId: callbackSurfaceId,
                          cachedTabId: callbackTabId
                      ) else { return }
                owner.tabManager.closeSurfaceRequestedByGhostty(
                    tabId: owner.workspace.id,
                    surfaceId: callbackSurfaceId,
                    needsConfirmClose: needsConfirmClose
                )
            }
        }
        var runtimeConfig = ghostty_runtime_config_s(
            userdata: Unmanaged.passUnretained(self).toOpaque(),
            supports_selection_clipboard: true,
            wakeup_cb: wakeupCallback,
            action_cb: actionCallback,
            read_clipboard_cb: readClipboardCallback,
            confirm_read_clipboard_cb: confirmReadClipboardCallback,
            write_clipboard_cb: writeClipboardCallback,
            close_surface_cb: closeSurfaceCallback,
            tmux_control_cb: nil)

        // Create app
        if let created = ghostty_app_new(&runtimeConfig, primaryConfig) {
            self.app = created
            self.config = primaryConfig
        } else {
            #if DEBUG
            Self.initLog("ghostty_app_new(primary) failed; attempting fallback config")
            Self.dumpConfigDiagnostics(primaryConfig, label: "primary")
            #endif

            // If the user config is invalid, prefer a minimal fallback configuration so
            // term-mesh still launches with working terminals.
            ghostty_config_free(primaryConfig)

            guard let fallbackConfig = ghostty_config_new() else {
                Logger.ui.error("Failed to create ghostty fallback config")
                return
            }

            loadTermMeshPanePaddingOverride(fallbackConfig)
            ghostty_config_finalize(fallbackConfig)
            updateDefaultBackground(from: fallbackConfig, source: "initialize.fallbackConfig")

            guard let created = ghostty_app_new(&runtimeConfig, fallbackConfig) else {
                #if DEBUG
                Self.initLog("ghostty_app_new(fallback) failed")
                Self.dumpConfigDiagnostics(fallbackConfig, label: "fallback")
                #endif
                Logger.ui.error("Failed to create ghostty app")
                ghostty_config_free(fallbackConfig)
                return
            }

            self.app = created
            self.config = fallbackConfig
        }

        // Notify observers that a usable config is available (initial load).
        NotificationCenter.default.post(name: .ghosttyConfigDidReload, object: nil)

        #if os(macOS)
        if let app, let nsApp = NSApp {
            ghostty_app_set_focus(app, nsApp.isActive)
        }

        appObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let app = self?.app else { return }
            ghostty_app_set_focus(app, true)
        })

        appObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let app = self?.app else { return }
            ghostty_app_set_focus(app, false)
        })

        #endif
    }

    private func loadDefaultConfigFilesWithLegacyFallback(_ config: ghostty_config_t) {
        loadTermMeshBaselineDefaults(config)
        ghostty_config_load_default_files(config)
        loadLegacyGhosttyConfigIfNeeded(config)
        loadTermMeshThemeOverride(config)
        loadTermMeshSettingsOverride(config)
        loadTermMeshCursorShellIntegrationOverride(config)
        loadTermMeshPanePaddingOverride(config)
        ghostty_config_finalize(config)
    }

    /// Shell integration's `cursor` feature asks for a bar at every prompt,
    /// which Ghostty honours over `cursor-style`, so Settings > Cursor Style
    /// had no visible effect at the prompt. Choosing a style turns that
    /// feature off. Runs after every other layer so the features the user
    /// configured are the ones carried forward.
    private func loadTermMeshCursorShellIntegrationOverride(_ config: ghostty_config_t) {
        let cursorStyle = UserDefaults.standard.string(forKey: TerminalSettingsOverride.cursorStyleKey) ?? ""
        guard !cursorStyle.isEmpty else { return }
        guard let contents = Self.cursorShellIntegrationOverrideContents(config: config) else {
            #if DEBUG
            Self.initLog("cursor style override: could not read shell-integration-features")
            #endif
            return
        }
        loadGeneratedConfig(
            named: "cursor-shell-integration-override.ghostty",
            contents: contents,
            into: config
        )
    }

    /// Bit order of Ghostty's `ShellIntegrationFeatures` packed struct
    /// (ghostty/src/config/Config.zig). A config line resets every field it
    /// does not name to Ghostty's default, so each one is written explicitly.
    static let shellIntegrationFeatureNames = ["cursor", "sudo", "title", "ssh-env", "ssh-terminfo", "path"]

    static func cursorShellIntegrationOverrideContents(config: ghostty_config_t) -> String? {
        var bits: UInt32 = 0
        let key = "shell-integration-features"
        guard ghostty_config_get(config, &bits, key, UInt(key.lengthOfBytes(using: .utf8))) else { return nil }
        return cursorShellIntegrationOverrideContents(features: bits)
    }

    static func cursorShellIntegrationOverrideContents(features: UInt32) -> String {
        let parts = shellIntegrationFeatureNames.enumerated().map { index, name in
            index == 0 || features & (1 << UInt32(index)) == 0 ? "no-\(name)" : name
        }
        return """
        # term-mesh cursor style override. Settings > Cursor Style is set, so
        # shell integration must not replace the cursor at the prompt.
        shell-integration-features = \(parts.joined(separator: ","))
        """
    }

    /// Baseline defaults loaded BEFORE user config so user's ~/.config/ghostty/config
    /// can still override. Keeps out-of-the-box behavior sane for common pain points
    /// (e.g. SSHing into servers without xterm-ghostty terminfo).
    private func loadTermMeshBaselineDefaults(_ config: ghostty_config_t) {
        let contents = """
        # term-mesh baseline defaults. User config overrides these.
        shell-integration-features = ssh-env,ssh-terminfo
        # Viewport scrollback keys. Ghostty's built-in defaults for these are
        # not present in term-mesh's programmatically-built config, so restore
        # them explicitly (Shift+PageUp/Down page-scroll, Shift+Home/End jump).
        keybind = shift+page_up=scroll_page_up
        keybind = shift+page_down=scroll_page_down
        keybind = shift+home=scroll_to_top
        keybind = shift+end=scroll_to_bottom
        # Keep a shell prompt on screen while a split is dragged instead of
        # blanking it on every resize step until the shell redraws it.
        resize-keep-prompt = true
        # A colored row, such as a powerline prompt, extends its background
        # through the side padding to the card edge.
        window-padding-color = extend
        """
        loadGeneratedConfig(named: "baseline-defaults.ghostty", contents: contents, into: config)
    }

    /// Pane padding belongs to Settings > Pane Padding, so this loads AFTER the
    /// user's Ghostty config. term-mesh insets the terminal grid itself and
    /// snaps it to whole rows; a `window-padding-y` or `window-padding-balance`
    /// from the user's config would take rows back out of that height and leave
    /// the remainder under the prompt.
    private func loadTermMeshPanePaddingOverride(_ config: ghostty_config_t) {
        loadGeneratedConfig(
            named: "pane-padding-override.ghostty",
            contents: Self.panePaddingOverrideContents(horizontal: PanePaddingSettings.currentHorizontal),
            into: config
        )
    }

    static func panePaddingOverrideContents(horizontal: CGFloat) -> String {
        """
        # term-mesh pane padding. Loaded after the user config: Settings > Pane
        # Padding owns these keys.
        window-padding-y = 0
        window-padding-x = \(Int(horizontal))
        window-padding-balance = false
        """
    }

    private func loadGeneratedConfig(named name: String, contents: String, into config: ghostty_config_t) {
        guard let url = Self.generatedConfigURL(named: name) else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try contents.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            #if DEBUG
            Self.initLog("failed to write \(name): \(error)")
            #endif
            return
        }
        url.path.withCString { path in
            ghostty_config_load_file(config, path)
        }
    }

    private static func generatedConfigURL(named name: String) -> URL? {
        guard let dir = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return nil }
        return dir
            .appendingPathComponent("com.term-mesh.app", isDirectory: true)
            .appendingPathComponent(name)
    }



    /// Load the term-mesh terminal theme override file (if present).
    /// This file is written by TerminalThemeOverride when the user toggles light/dark mode.
    private func loadTermMeshThemeOverride(_ config: ghostty_config_t) {
        guard let url = TerminalThemeOverride.overrideURL(),
              FileManager.default.fileExists(atPath: url.path) else { return }
        url.path.withCString { path in
            ghostty_config_load_file(config, path)
        }
        #if DEBUG
        Self.initLog("loaded term-mesh theme override: \(url.path)")
        #endif
    }

    /// Load the term-mesh terminal settings override file (if present).
    /// This file is written by TerminalSettingsOverride when the user changes font/size/theme in Settings.
    private func loadTermMeshSettingsOverride(_ config: ghostty_config_t) {
        guard let url = TerminalSettingsOverride.overrideURL(),
              FileManager.default.fileExists(atPath: url.path) else { return }
        url.path.withCString { path in
            ghostty_config_load_file(config, path)
        }
        #if DEBUG
        Self.initLog("loaded term-mesh settings override: \(url.path)")
        #endif
    }

    static func shouldLoadLegacyGhosttyConfig(
        newConfigFileSize: Int?,
        legacyConfigFileSize: Int?
    ) -> Bool {
        guard let newConfigFileSize, newConfigFileSize == 0 else { return false }
        guard let legacyConfigFileSize, legacyConfigFileSize > 0 else { return false }
        return true
    }

    static func shouldApplyDefaultBackgroundUpdate(
        currentScope: GhosttyDefaultBackgroundUpdateScope,
        incomingScope: GhosttyDefaultBackgroundUpdateScope
    ) -> Bool {
        incomingScope.rawValue >= currentScope.rawValue
    }

    private func loadLegacyGhosttyConfigIfNeeded(_ config: ghostty_config_t) {
        #if os(macOS)
        // Ghostty 1.3+ prefers `config.ghostty`, but some users still have their real
        // settings in the legacy `config` file. If the new file exists but is empty,
        // load the legacy file as a compatibility fallback.
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let ghosttyDir = appSupport.appendingPathComponent("com.mitchellh.ghostty", isDirectory: true)
        let configNew = ghosttyDir.appendingPathComponent("config.ghostty", isDirectory: false)
        let configLegacy = ghosttyDir.appendingPathComponent("config", isDirectory: false)

        func fileSize(_ url: URL) -> Int? {
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber else { return nil }
            return size.intValue
        }

        guard Self.shouldLoadLegacyGhosttyConfig(
            newConfigFileSize: fileSize(configNew),
            legacyConfigFileSize: fileSize(configLegacy)
        ) else { return }

        configLegacy.path.withCString { path in
            ghostty_config_load_file(config, path)
        }

        #if DEBUG
        Self.initLog("loaded legacy ghostty config because config.ghostty was empty: \(configLegacy.path)")
        #endif
        #endif
    }

    func tick() {
        guard let app = app else { return }

        let start = CACurrentMediaTime()
        ghostty_app_tick(app)
        let elapsedMs = (CACurrentMediaTime() - start) * 1000

        // Track lag during scrolling
        if isScrolling {
            scrollLagSampleCount += 1
            scrollLagTotalMs += elapsedMs
            scrollLagMaxMs = max(scrollLagMaxMs, elapsedMs)
        }
    }

    func reloadConfiguration(soft: Bool = false, source: String = "unspecified") {
        guard let app else {
            logThemeAction("reload skipped source=\(source) soft=\(soft) reason=no_app")
            return
        }
        logThemeAction("reload begin source=\(source) soft=\(soft)")
        resetDefaultBackgroundUpdateScope(source: "reloadConfiguration(source=\(source))")
        if soft, let config {
            ghostty_app_update_config(app, config)
            NotificationCenter.default.post(name: .ghosttyConfigDidReload, object: nil)
            logThemeAction("reload end source=\(source) soft=\(soft) mode=soft")
            return
        }

        guard let newConfig = ghostty_config_new() else {
            logThemeAction("reload skipped source=\(source) soft=\(soft) reason=config_alloc_failed")
            return
        }
        loadDefaultConfigFilesWithLegacyFallback(newConfig)
        ghostty_app_update_config(app, newConfig)
        // Only a reload that reached Ghostty covers a waiting soft reload; one
        // that returned early above must leave it to run.
        softReloads.noteFullReload()
        updateDefaultBackground(
            from: newConfig,
            source: "reloadConfiguration(source=\(source))",
            scope: .unscoped
        )
        DispatchQueue.main.async {
            self.applyBackgroundToKeyWindow()
        }
        if let oldConfig = config {
            ghostty_config_free(oldConfig)
        }
        config = newConfig
        NotificationCenter.default.post(name: .ghosttyConfigDidReload, object: nil)
        logThemeAction("reload end source=\(source) soft=\(soft) mode=full")
    }

    /// A soft reload that Ghostty asked for with `RELOAD_CONFIG`. Main thread only.
    ///
    /// Ghostty asks once for the app and once for every surface whose color
    /// scheme changed, and each request reloads every surface: a dark/light
    /// switch with seven terminals ran nine reloads and updated surfaces 63
    /// times. Requests that arrive together run once. A request made before a
    /// later full reload is dropped, because that reload already applied every
    /// surface's conditional state.
    func requestSoftReload(source: String) {
        guard let generation = softReloads.request() else {
            logThemeAction("reload coalesced source=\(source)")
            return
        }
        DispatchQueue.main.async {
            guard self.softReloads.takePending(requestedAt: generation) else {
                self.logThemeAction("reload skipped source=\(source) reason=superseded_by_full_reload")
                return
            }
            self.reloadConfiguration(soft: true, source: source)
        }
    }

    func openConfigurationInTextEdit() {
        #if os(macOS)
        let path = ghosttyStringValue(ghostty_config_open_path())
        guard !path.isEmpty else { return }
        let fileURL = URL(fileURLWithPath: path)
        let editorURL = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([fileURL], withApplicationAt: editorURL, configuration: configuration)
        #endif
    }

    private func ghosttyStringValue(_ value: ghostty_string_s) -> String {
        defer { ghostty_string_free(value) }
        guard let ptr = value.ptr, value.len > 0 else { return "" }
        let rawPtr = UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self)
        let buffer = UnsafeBufferPointer(start: rawPtr, count: Int(value.len))
        return String(decoding: buffer, as: UTF8.self)
    }

    private func resetDefaultBackgroundUpdateScope(source: String) {
        let previousScope = defaultBackgroundUpdateScope
        let previousScopeSource = defaultBackgroundScopeSource
        defaultBackgroundUpdateScope = .unscoped
        defaultBackgroundScopeSource = "reset:\(source)"
        if backgroundLogEnabled {
            logBackground(
                "default background scope reset source=\(source) previousScope=\(previousScope.logLabel) previousSource=\(previousScopeSource)"
            )
        }
    }

    private func updateDefaultBackground(
        from config: ghostty_config_t?,
        source: String,
        scope: GhosttyDefaultBackgroundUpdateScope = .unscoped
    ) {
        guard let config else { return }

        var resolvedColor = defaultBackgroundColor
        var color = ghostty_config_color_s()
        let bgKey = "background"
        if ghostty_config_get(config, &color, bgKey, UInt(bgKey.lengthOfBytes(using: .utf8))) {
            resolvedColor = NSColor(
                red: CGFloat(color.r) / 255,
                green: CGFloat(color.g) / 255,
                blue: CGFloat(color.b) / 255,
                alpha: 1.0
            )
        }

        var resolvedForegroundColor = defaultForegroundColor
        var foregroundColor = ghostty_config_color_s()
        let foregroundKey = "foreground"
        if ghostty_config_get(
            config,
            &foregroundColor,
            foregroundKey,
            UInt(foregroundKey.lengthOfBytes(using: .utf8))
        ) {
            resolvedForegroundColor = NSColor(
                red: CGFloat(foregroundColor.r) / 255,
                green: CGFloat(foregroundColor.g) / 255,
                blue: CGFloat(foregroundColor.b) / 255,
                alpha: 1.0
            )
        }

        var opacity = defaultBackgroundOpacity
        let opacityKey = "background-opacity"
        _ = ghostty_config_get(config, &opacity, opacityKey, UInt(opacityKey.lengthOfBytes(using: .utf8)))
        applyDefaultBackground(
            color: resolvedColor,
            foregroundColor: resolvedForegroundColor,
            opacity: opacity,
            source: source,
            scope: scope
        )
    }

    private func applyDefaultBackground(
        color: NSColor,
        foregroundColor: NSColor? = nil,
        opacity: Double,
        source: String,
        scope: GhosttyDefaultBackgroundUpdateScope
    ) {
        let previousScope = defaultBackgroundUpdateScope
        let previousScopeSource = defaultBackgroundScopeSource
        guard Self.shouldApplyDefaultBackgroundUpdate(currentScope: previousScope, incomingScope: scope) else {
            if backgroundLogEnabled {
                logBackground(
                    "default background skipped source=\(source) incomingScope=\(scope.logLabel) currentScope=\(previousScope.logLabel) currentSource=\(previousScopeSource) color=\(color.hexString()) opacity=\(String(format: "%.3f", opacity))"
                )
            }
            return
        }

        defaultBackgroundUpdateScope = scope
        defaultBackgroundScopeSource = source
        if let foregroundColor {
            defaultForegroundColor = foregroundColor
        }

        let previousHex = defaultBackgroundColor.hexString()
        let previousOpacity = defaultBackgroundOpacity
        defaultBackgroundColor = color
        defaultBackgroundOpacity = opacity
        let hasChanged = previousHex != defaultBackgroundColor.hexString() ||
            abs(previousOpacity - defaultBackgroundOpacity) > 0.0001
        if hasChanged {
            notifyDefaultBackgroundDidChange(source: source)
        }
        if backgroundLogEnabled {
            logBackground(
                "default background updated source=\(source) scope=\(scope.logLabel) previousScope=\(previousScope.logLabel) previousScopeSource=\(previousScopeSource) previousColor=\(previousHex) previousOpacity=\(String(format: "%.3f", previousOpacity)) color=\(defaultBackgroundColor) opacity=\(String(format: "%.3f", defaultBackgroundOpacity)) changed=\(hasChanged)"
            )
        }
    }

    private func nextBackgroundEventId() -> UInt64 {
        precondition(Thread.isMainThread, "Background event IDs must be generated on main thread")
        backgroundEventCounter &+= 1
        return backgroundEventCounter
    }

    private func notifyDefaultBackgroundDidChange(source: String) {
        let signal = { [self] in
            let eventId = nextBackgroundEventId()
            defaultBackgroundNotificationDispatcher.signal(
                backgroundColor: defaultBackgroundColor,
                opacity: defaultBackgroundOpacity,
                eventId: eventId,
                source: source
            )
        }
        if Thread.isMainThread {
            signal()
        } else {
            DispatchQueue.main.async(execute: signal)
        }
    }

    private func logThemeAction(_ message: String) {
        guard backgroundLogEnabled else { return }
        logBackground("theme action \(message)")
    }

    private func actionLabel(for action: ghostty_action_s) -> String {
        switch action.tag {
        case GHOSTTY_ACTION_RELOAD_CONFIG:
            return "reload_config"
        case GHOSTTY_ACTION_CONFIG_CHANGE:
            return "config_change"
        case GHOSTTY_ACTION_COLOR_CHANGE:
            return "color_change"
        default:
            return String(describing: action.tag)
        }
    }

    private func logAction(_ action: ghostty_action_s, target: ghostty_target_s, tabId: UUID?, surfaceId: UUID?) {
        guard backgroundLogEnabled else { return }
        let targetLabel = target.tag == GHOSTTY_TARGET_SURFACE ? "surface" : "app"
        logBackground(
            "action event target=\(targetLabel) action=\(actionLabel(for: action)) tab=\(tabId?.uuidString ?? "nil") surface=\(surfaceId?.uuidString ?? "nil")"
        )
    }

    private func splitDirection(from direction: ghostty_action_split_direction_e) -> SplitDirection? {
        switch direction {
        case GHOSTTY_SPLIT_DIRECTION_RIGHT: return .right
        case GHOSTTY_SPLIT_DIRECTION_LEFT: return .left
        case GHOSTTY_SPLIT_DIRECTION_DOWN: return .down
        case GHOSTTY_SPLIT_DIRECTION_UP: return .up
        default: return nil
        }
    }

    private func focusDirection(from direction: ghostty_action_goto_split_e) -> NavigationDirection? {
        switch direction {
        // For previous/next, we use left/right as a reasonable default
        // Bonsplit doesn't have cycle-based navigation
        case GHOSTTY_GOTO_SPLIT_PREVIOUS: return .left
        case GHOSTTY_GOTO_SPLIT_NEXT: return .right
        case GHOSTTY_GOTO_SPLIT_UP: return .up
        case GHOSTTY_GOTO_SPLIT_DOWN: return .down
        case GHOSTTY_GOTO_SPLIT_LEFT: return .left
        case GHOSTTY_GOTO_SPLIT_RIGHT: return .right
        default: return nil
        }
    }

    private func resizeDirection(from direction: ghostty_action_resize_split_direction_e) -> ResizeDirection? {
        switch direction {
        case GHOSTTY_RESIZE_SPLIT_UP: return .up
        case GHOSTTY_RESIZE_SPLIT_DOWN: return .down
        case GHOSTTY_RESIZE_SPLIT_LEFT: return .left
        case GHOSTTY_RESIZE_SPLIT_RIGHT: return .right
        default: return nil
        }
    }

    private static func callbackContext(from userdata: UnsafeMutableRawPointer?) -> GhosttySurfaceCallbackContext? {
        guard let userdata else { return nil }
        return Unmanaged<GhosttySurfaceCallbackContext>.fromOpaque(userdata).takeUnretainedValue()
    }

    /// The first requested MIME type term-mesh can serve, or nil. term-mesh only
    /// reads text from the pasteboard, so only the `text/plain` family matches.
    private static func requestedTextMime(
        _ mimes: UnsafePointer<UnsafePointer<CChar>>,
        count: Int
    ) -> String? {
        for index in 0..<count {
            let mime = String(cString: mimes[index])
            if mime.hasPrefix("text/plain") { return mime }
        }
        return nil
    }

    /// Complete a clipboard read with one text representation. The C strings
    /// and buffers only need to live for the duration of the call.
    private static func completeClipboardText(
        _ surface: ghostty_surface_t,
        mime: String?,
        text: String,
        available: [String],
        state: UnsafeMutableRawPointer
    ) {
        let mimeCString = mime.flatMap { strdup($0) }
        let availableCStrings = available.compactMap { strdup($0) }
        defer {
            free(mimeCString)
            availableCStrings.forEach { free($0) }
        }
        // utf8CString is NUL-terminated, so the buffer always has a base
        // address; the length excludes the terminator.
        let textCString = text.utf8CString
        textCString.withUnsafeBufferPointer { textBuf in
            var contents: [ghostty_clipboard_content_s] = []
            if let mimeCString, let data = textBuf.baseAddress {
                contents.append(ghostty_clipboard_content_s(
                    mime: mimeCString, data: data, len: textBuf.count - 1))
            }
            let availablePtrs: [UnsafePointer<CChar>] = availableCStrings.map { UnsafePointer($0) }
            contents.withUnsafeBufferPointer { contentsBuf in
                availablePtrs.withUnsafeBufferPointer { availableBuf in
                    var completion = ghostty_clipboard_complete_s(
                        contents: contentsBuf.baseAddress,
                        contents_len: contentsBuf.count,
                        available: availableBuf.baseAddress,
                        available_len: availableBuf.count,
                        confirmed: false,
                        remember: false)
                    ghostty_surface_complete_clipboard_request(surface, &completion, state)
                }
            }
        }
    }

    private func handleAction(target: ghostty_target_s, action: ghostty_action_s) -> Bool {
        if target.tag != GHOSTTY_TARGET_SURFACE {
            if action.tag == GHOSTTY_ACTION_RELOAD_CONFIG ||
                action.tag == GHOSTTY_ACTION_CONFIG_CHANGE ||
                action.tag == GHOSTTY_ACTION_COLOR_CHANGE {
                logAction(action, target: target, tabId: nil, surfaceId: nil)
            }

            if action.tag == GHOSTTY_ACTION_DESKTOP_NOTIFICATION {
                let actionTitle = String(cString: action.action.desktop_notification.title)
                let actionBody = String(cString: action.action.desktop_notification.body)
                // The app-wide arrival point, taken when the action carries no
                // surface. Logged alongside the surface-scoped one so a missing
                // notification can be told apart from one that arrived and was
                // attributed somewhere unexpected.
                #if DEBUG
                dlog("notify.osc.app title=\(actionTitle) body=\(actionBody.prefix(60))")
                #endif
                DispatchQueue.main.async { [self] in
                    guard let tabManager = AppDelegate.shared?.tabManager,
                          let tabId = tabManager.selectedTabId else {
                        return
                    }
                    let tabTitle = tabManager.titleForTab(tabId) ?? "Terminal"
                    let command = actionTitle.isEmpty ? tabTitle : actionTitle
                    let body = actionBody
                    let surfaceId = tabManager.focusedSurfaceId(for: tabId)
                    notifications.addNotification(
                        tabId: tabId,
                        surfaceId: surfaceId,
                        title: command,
                        subtitle: "",
                        body: body
                    )
                }
                return true
            }

            if action.tag == GHOSTTY_ACTION_RELOAD_CONFIG {
                let soft = action.action.reload_config.soft
                logThemeAction("reload request target=app soft=\(soft)")
                DispatchQueue.main.async {
                    if soft {
                        GhosttyApp.shared.requestSoftReload(source: "action.reload_config.app")
                    } else {
                        GhosttyApp.shared.reloadConfiguration(soft: false, source: "action.reload_config.app")
                    }
                }
                return true
            }

            if action.tag == GHOSTTY_ACTION_COLOR_CHANGE,
               action.action.color_change.kind == GHOSTTY_ACTION_COLOR_KIND_BACKGROUND {
                let change = action.action.color_change
                let resolvedColor = NSColor(
                    red: CGFloat(change.r) / 255,
                    green: CGFloat(change.g) / 255,
                    blue: CGFloat(change.b) / 255,
                    alpha: 1.0
                )
                applyDefaultBackground(
                    color: resolvedColor,
                    opacity: defaultBackgroundOpacity,
                    source: "action.color_change.app",
                    scope: .app
                )
                DispatchQueue.main.async {
                    GhosttyApp.shared.applyBackgroundToKeyWindow()
                }
                return true
            }

            if action.tag == GHOSTTY_ACTION_CONFIG_CHANGE {
                updateDefaultBackground(
                    from: action.action.config_change.config,
                    source: "action.config_change.app",
                    scope: .app
                )
                DispatchQueue.main.async {
                    GhosttyApp.shared.applyBackgroundToKeyWindow()
                }
                return true
            }

            return false
        }
        let callbackContext = Self.callbackContext(from: target.target.surface.flatMap { ghostty_surface_userdata($0) })
        let callbackTabId = callbackContext?.tabId
        let callbackSurfaceId = callbackContext?.surfaceId

        if action.tag == GHOSTTY_ACTION_SHOW_CHILD_EXITED {
            // The child (shell) exited. Ghostty will fall back to printing
            // "Process exited. Press any key..." into the terminal unless the host
            // handles this action. For term-mesh, the correct behavior is to close
            // the panel immediately (no prompt).
#if DEBUG
            dlog(
                "surface.action.showChildExited tab=\(callbackTabId?.uuidString.prefix(5) ?? "nil") " +
                "surface=\(callbackSurfaceId?.uuidString.prefix(5) ?? "nil")"
            )
#endif
#if DEBUG
            termMeshWriteChildExitProbe(
                [
                    "probeShowChildExitedTabId": callbackTabId?.uuidString ?? "",
                    "probeShowChildExitedSurfaceId": callbackSurfaceId?.uuidString ?? "",
                ],
                increments: ["probeShowChildExitedCount": 1]
            )
#endif
            let childExitCode = action.action.child_exited.exit_code
            // Keep host-close async to avoid re-entrant close/deinit while Ghostty is still
            // dispatching this action callback.
            DispatchQueue.main.async {
                if let callbackSurfaceId {
                    // Before the close below shuts the tap hub, so remote viewers
                    // are told this exit status rather than "unknown".
                    PeerHostCoordinator.shared.recordChildExit(
                        forSurfaceId: callbackSurfaceId, exitCode: childExitCode
                    )
                }
                guard let app = AppDelegate.shared,
                      let callbackSurfaceId,
                      let owner = app.ghosttyCallbackOwner(
                          surfaceId: callbackSurfaceId,
                          cachedTabId: callbackTabId
                      ) else { return }
                owner.tabManager.closePanelAfterChildExited(
                    tabId: owner.workspace.id,
                    surfaceId: callbackSurfaceId
                )
            }
            // Always report handled so Ghostty doesn't print the fallback prompt.
            return true
        }

        // Every surface-targeted action dies here when the view cannot be
        // resolved, before any case runs, so a dropped action is indis-
        // tinguishable from one ghostty never sent. Say which it was for the
        // actions we depend on.
        guard let surfaceView = callbackContext?.surfaceView else {
            #if DEBUG
            if action.tag == GHOSTTY_ACTION_PWD {
                dlog("pwd.dropped no surfaceView (tab=\(callbackTabId?.uuidString.prefix(8) ?? "<nil>") surface=\(callbackSurfaceId?.uuidString.prefix(8) ?? "<nil>"))")
            }
            if action.tag == GHOSTTY_ACTION_DESKTOP_NOTIFICATION {
                dlog("notify.dropped no surfaceView (tab=\(callbackTabId?.uuidString.prefix(8) ?? "<nil>") surface=\(callbackSurfaceId?.uuidString.prefix(8) ?? "<nil>"))")
            }
            if action.tag == GHOSTTY_ACTION_PROGRAM_STATUS {
                dlog("program_status.dropped no surfaceView (tab=\(callbackTabId?.uuidString.prefix(8) ?? "<nil>") surface=\(callbackSurfaceId?.uuidString.prefix(8) ?? "<nil>"))")
            }
            #endif
            return false
        }
        if action.tag == GHOSTTY_ACTION_RELOAD_CONFIG ||
            action.tag == GHOSTTY_ACTION_CONFIG_CHANGE ||
            action.tag == GHOSTTY_ACTION_COLOR_CHANGE {
            logAction(
                action,
                target: target,
                tabId: surfaceView.tabId ?? callbackTabId,
                surfaceId: callbackSurfaceId ?? surfaceView.terminalSurface?.id
            )
        }

        switch action.tag {
        case GHOSTTY_ACTION_NEW_SPLIT:
            // Relay pane surfaces live in PeerRelayWorkspaceWindow, not a
            // tabManager workspace. Their tabId is a placeholder UUID that
            // tabManager doesn't know about, so newSplit would silently fail.
            // The relay window's keyMonitor intercepts Cmd+D before it reaches
            // Ghostty (Fix 3). This guard is a safety net for any remaining path.
            if surfaceView.window is PeerRelayWorkspaceWindow {
                #if DEBUG
                dlog("relay.split.ghostty-path blocked — should have been caught by keyMonitor")
                #endif
                return true
            }
            guard let tabId = surfaceView.tabId,
                  let surfaceId = surfaceView.terminalSurface?.id,
                  let direction = splitDirection(from: action.action.new_split) else {
                return false
            }
            DispatchQueue.main.async {
                guard let tabManager = AppDelegate.shared?.tabManager else { return }
                _ = tabManager.newSplit(tabId: tabId, surfaceId: surfaceId, direction: direction)
            }
            return true
        case GHOSTTY_ACTION_GOTO_SPLIT:
            guard let tabId = surfaceView.tabId,
                  let surfaceId = surfaceView.terminalSurface?.id,
                  let direction = focusDirection(from: action.action.goto_split) else {
                return false
            }
            DispatchQueue.main.async {
                guard let tabManager = AppDelegate.shared?.tabManager else { return }
                _ = tabManager.moveSplitFocus(tabId: tabId, surfaceId: surfaceId, direction: direction)
            }
            return true
        case GHOSTTY_ACTION_RESIZE_SPLIT:
            guard let tabId = surfaceView.tabId,
                  let surfaceId = surfaceView.terminalSurface?.id,
                  let direction = resizeDirection(from: action.action.resize_split.direction) else {
                return false
            }
            let amount = action.action.resize_split.amount
            DispatchQueue.main.async {
                guard let tabManager = AppDelegate.shared?.tabManager else { return }
                _ = tabManager.resizeSplit(
                    tabId: tabId,
                    surfaceId: surfaceId,
                    direction: direction,
                    amount: amount
                )
            }
            return true
        case GHOSTTY_ACTION_EQUALIZE_SPLITS:
            guard let tabId = surfaceView.tabId else {
                return false
            }
            DispatchQueue.main.async {
                guard let tabManager = AppDelegate.shared?.tabManager else { return }
                _ = tabManager.equalizeSplits(tabId: tabId)
            }
            return true
        case GHOSTTY_ACTION_TOGGLE_SPLIT_ZOOM:
            guard let tabId = surfaceView.tabId,
                  let surfaceId = surfaceView.terminalSurface?.id else {
                return false
            }
            DispatchQueue.main.async {
                guard let tabManager = AppDelegate.shared?.tabManager else { return }
                _ = tabManager.toggleSplitZoom(tabId: tabId, surfaceId: surfaceId)
            }
            return true
        case GHOSTTY_ACTION_SCROLLBAR:
            let scrollbar = GhosttyScrollbar(c: action.action.scrollbar)
            surfaceView.scrollbar = scrollbar
            NotificationCenter.default.post(
                name: .ghosttyDidUpdateScrollbar,
                object: surfaceView,
                userInfo: [GhosttyNotificationKey.scrollbar: scrollbar]
            )
            return true
        case GHOSTTY_ACTION_CELL_SIZE:
            let cellSize = CGSize(
                width: CGFloat(action.action.cell_size.width),
                height: CGFloat(action.action.cell_size.height)
            )
            surfaceView.cellSize = cellSize
            surfaceView.terminalSurface?.cellSizeDidChange()
            NotificationCenter.default.post(
                name: .ghosttyDidUpdateCellSize,
                object: surfaceView,
                userInfo: [GhosttyNotificationKey.cellSize: cellSize]
            )
            return true
        case GHOSTTY_ACTION_START_SEARCH:
            guard let terminalSurface = surfaceView.terminalSurface else { return true }
            let needle: String? = String(cString: action.action.start_search.needle)
            DispatchQueue.main.async {
                if let searchState = terminalSurface.searchState {
                    if let needle, !needle.isEmpty {
                        searchState.needle = needle
                    }
                } else {
                    terminalSurface.searchState = TerminalSurface.SearchState(needle: needle ?? "")
                }
                NotificationCenter.default.post(name: .ghosttySearchFocus, object: terminalSurface)
            }
            return true
        case GHOSTTY_ACTION_END_SEARCH:
            guard let terminalSurface = surfaceView.terminalSurface else { return true }
            DispatchQueue.main.async {
                terminalSurface.searchState = nil
            }
            return true
        case GHOSTTY_ACTION_SEARCH_TOTAL:
            guard let terminalSurface = surfaceView.terminalSurface else { return true }
            let rawTotal = action.action.search_total.total
            let total: UInt? = rawTotal >= 0 ? UInt(rawTotal) : nil
            DispatchQueue.main.async {
                terminalSurface.searchState?.total = total
            }
            return true
        case GHOSTTY_ACTION_SEARCH_SELECTED:
            guard let terminalSurface = surfaceView.terminalSurface else { return true }
            let rawSelected = action.action.search_selected.selected
            let selected: UInt? = rawSelected >= 0 ? UInt(rawSelected) : nil
            DispatchQueue.main.async {
                terminalSurface.searchState?.selected = selected
            }
            return true
        case GHOSTTY_ACTION_SET_TITLE:
            let title = String(cString: action.action.set_title.title)
            if let tabId = surfaceView.tabId,
               let surfaceId = surfaceView.terminalSurface?.id {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(
                        name: .ghosttyDidSetTitle,
                        object: surfaceView,
                        userInfo: [
                            GhosttyNotificationKey.tabId: tabId,
                            GhosttyNotificationKey.surfaceId: surfaceId,
                            GhosttyNotificationKey.title: title,
                        ]
                    )
                }
            }
            return true
        case GHOSTTY_ACTION_PWD:
            let pwd = String(cString: action.action.pwd.pwd)
            // The only place a working directory is learned from the terminal
            // stream, and it fires for local panes only: Ghostty refuses an
            // OSC 7 whose hostname is not local, so a pane hosted on another
            // machine never reaches here. That is why a remote pane's
            // directory is asked of its host instead (Workspace
            // `scheduleRemotePaneLocationRefresh`) rather than waited for here.
            #if DEBUG
            dlog("pwd.action pwd=\(pwd) tabId=\(surfaceView.tabId?.uuidString.prefix(8) ?? "<nil>") surfaceId=\(surfaceView.terminalSurface?.id.uuidString.prefix(8) ?? "<nil>")")
            #endif
            surfaceView.recordReportedWorkingDirectory(pwd)
            guard let tabId = surfaceView.tabId,
                  let surfaceId = surfaceView.terminalSurface?.id else { return true }
            DispatchQueue.main.async {
                AppDelegate.shared?.tabManager?.updateSurfaceDirectory(
                    tabId: tabId,
                    surfaceId: surfaceId,
                    directory: pwd
                )
            }
            return true
        case GHOSTTY_ACTION_DESKTOP_NOTIFICATION:
            let surfaceId = surfaceView.terminalSurface?.id
            let actionTitle = String(cString: action.action.desktop_notification.title)
            let actionBody = String(cString: action.action.desktop_notification.body)
            // A pane on another machine reports through the same OSC as a
            // local one, so this is also the arrival point for a remote
            // agent asking for a decision. Logged because a notification
            // that never appears is otherwise indistinguishable from one
            // the remote never sent.
            #if DEBUG
            dlog("notify.osc title=\(actionTitle) body=\(actionBody.prefix(60)) tab=\(surfaceView.tabId?.uuidString.prefix(8) ?? "<nil>") surface=\(surfaceId?.uuidString.prefix(8) ?? "<nil>")")
            #endif
            guard let tabId = surfaceView.tabId else {
                #if DEBUG
                dlog("notify.osc dropped — surface has no tab")
                #endif
                return true
            }
            DispatchQueue.main.async { [self] in
                let tabTitle = AppDelegate.shared?.tabManager?.titleForTab(tabId) ?? "Terminal"
                let command = actionTitle.isEmpty ? tabTitle : actionTitle
                let body = actionBody
                // Only while a peer is connected. A local agent notifying is
                // ordinary and would bury the drawer; the same OSC arriving
                // over a relay is the whole point of the notification path,
                // and its absence is the symptom people report.
                if !PeerClientCoordinator.shared.activeConnections().isEmpty {
                    RemoteWorkLog.info("Agent notification in \(tabTitle): \(command)")
                }
                notifications.addNotification(
                    tabId: tabId,
                    surfaceId: surfaceId,
                    title: command,
                    subtitle: "",
                    body: body
                )
            }
            return true
        case GHOSTTY_ACTION_PROGRAM_STATUS:
            // The strings are borrowed for this callback only; only `app` is
            // copied. `msg` and `title` carry command text and are not kept.
            let status = action.action.program_status
            let event: ProgramStatusReducer.Event =
                status.event == GHOSTTY_PROGRAM_STATUS_EVENT_PROMPT_START ? .promptStart : .report
            let rawState: ProgramStatusReducer.RawState
            switch status.state {
            case GHOSTTY_PROGRAM_STATUS_WORKING: rawState = .working
            case GHOSTTY_PROGRAM_STATUS_DONE: rawState = .done
            case GHOSTTY_PROGRAM_STATUS_BLOCKED: rawState = .blocked
            case GHOSTTY_PROGRAM_STATUS_ERROR: rawState = .error
            case GHOSTTY_PROGRAM_STATUS_CLEAR: rawState = .clear
            default: rawState = .idle
            }
            let kind: ProgramStatusKind?
            switch status.kind {
            case GHOSTTY_PROGRAM_STATUS_KIND_PERMISSION: kind = .permission
            case GHOSTTY_PROGRAM_STATUS_KIND_QUESTION: kind = .question
            case GHOSTTY_PROGRAM_STATUS_KIND_AUTH: kind = .auth
            default: kind = nil
            }
            guard let report = ProgramStatusReducer.report(
                event: event,
                state: rawState,
                kind: kind,
                app: status.app.map { String(cString: $0) }
            ) else { return true }
            #if DEBUG
            dlog("program_status.action report=\(report) tab=\((surfaceView.tabId ?? callbackTabId)?.uuidString.prefix(8) ?? "<nil>") surface=\((callbackSurfaceId ?? surfaceView.terminalSurface?.id)?.uuidString.prefix(8) ?? "<nil>")")
            #endif
            guard let surfaceId = callbackSurfaceId ?? surfaceView.terminalSurface?.id else { return true }
            let cachedTabId = surfaceView.tabId ?? callbackTabId
            DispatchQueue.main.async {
                guard let app = AppDelegate.shared,
                      let owner = app.ghosttyCallbackOwner(surfaceId: surfaceId, cachedTabId: cachedTabId) else {
                    #if DEBUG
                    dlog("program_status.dropped no workspace surface=\(surfaceId.uuidString.prefix(8))")
                    #endif
                    return
                }
                owner.workspace.applyProgramStatus(report, panelId: surfaceId)
            }
            return true
        case GHOSTTY_ACTION_COLOR_CHANGE:
            if action.action.color_change.kind == GHOSTTY_ACTION_COLOR_KIND_BACKGROUND {
                let change = action.action.color_change
                surfaceView.backgroundColor = NSColor(
                    red: CGFloat(change.r) / 255,
                    green: CGFloat(change.g) / 255,
                    blue: CGFloat(change.b) / 255,
                    alpha: 1.0
                )
                surfaceView.applySurfaceBackground()
                if backgroundLogEnabled {
                    logBackground("OSC background change tab=\(surfaceView.tabId?.uuidString ?? "unknown") color=\(surfaceView.backgroundColor?.description ?? "nil")")
                }
                DispatchQueue.main.async {
                    surfaceView.applyWindowBackgroundIfActive()
                }
            }
            return true
        case GHOSTTY_ACTION_CONFIG_CHANGE:
            updateDefaultBackground(
                from: action.action.config_change.config,
                source: "action.config_change.surface tab=\(surfaceView.tabId?.uuidString ?? "nil") surface=\(surfaceView.terminalSurface?.id.uuidString ?? "nil")",
                scope: .surface
            )
            if backgroundLogEnabled {
                logBackground(
                    "surface config change deferred terminal bg apply tab=\(surfaceView.tabId?.uuidString ?? "nil") surface=\(surfaceView.terminalSurface?.id.uuidString ?? "nil")"
                )
            }
            return true
        case GHOSTTY_ACTION_RELOAD_CONFIG:
            let soft = action.action.reload_config.soft
            logThemeAction(
                "reload request target=surface tab=\(surfaceView.tabId?.uuidString ?? "nil") surface=\(surfaceView.terminalSurface?.id.uuidString ?? "nil") soft=\(soft)"
            )
            DispatchQueue.main.async {
                // Keep all runtime theme/default-background state in the same path.
                let source = "action.reload_config.surface tab=\(surfaceView.tabId?.uuidString ?? "nil") surface=\(surfaceView.terminalSurface?.id.uuidString ?? "nil")"
                if soft {
                    GhosttyApp.shared.requestSoftReload(source: source)
                } else {
                    GhosttyApp.shared.reloadConfiguration(soft: false, source: source)
                }
            }
            return true
        case GHOSTTY_ACTION_KEY_SEQUENCE:
            DispatchQueue.main.async {
                surfaceView.updateKeySequence(action.action.key_sequence)
            }
            return true
        case GHOSTTY_ACTION_KEY_TABLE:
            DispatchQueue.main.async {
                surfaceView.updateKeyTable(action.action.key_table)
            }
            return true
        case GHOSTTY_ACTION_OPEN_URL:
            let openUrl = action.action.open_url
            // ghostty_action_open_url_s is pointer + length, not a C string.
            // Copy it while the synchronous Ghostty callback still owns the bytes.
            guard let decodedURL = decodeGhosttyOpenURL(openUrl.url, length: openUrl.len) else {
                return false
            }
            // OSC 8 targets and links detected in output are written by
            // whatever runs in the terminal; only `text`/`html` come from
            // Ghostty itself.
            let untrusted = openUrl.kind == GHOSTTY_ACTION_OPEN_URL_KIND_OSC8
                || openUrl.kind == GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN
            let urlString = untrusted ? trimmingHangulProseTail(fromTerminalWebLink: decodedURL) : decodedURL
            if untrusted, UntrustedURL.containsUnsafeCharacters(urlString) {
                // Check the raw text: resolving it to a URL percent-encodes
                // the invisible characters the block alert has to show.
                DispatchQueue.main.async { UntrustedURLOpener.open(urlString) }
                return true
            }
            let context: TerminalOpenURLContext = surfaceView.window is PeerRelayWorkspaceWindow
                ? .peerRelay
                : .standard
            // Relay panes keep the old reading; their directory is not on this machine.
            let relativePaths: TerminalRelativePathContext? = context == .peerRelay
                ? nil
                : .live(workingDirectory: surfaceView.reportedWorkingDirectory())
            // The existence check can stall on a slow mount, and this callback
            // holds the renderer lock, so a path candidate is settled off it.
            if let relativePaths, terminalLinkNeedsFileCheck(urlString) {
                let tabId = surfaceView.tabId
                let surfaceId = surfaceView.terminalSurface?.id
                Self.terminalLinkResolutionQueue.async {
                    guard let resolved = resolveTerminalOpenURLTarget(urlString, relativePaths: relativePaths) else { return }
                    DispatchQueue.main.async {
                        _ = Self.openTerminalLink(resolved, context: context, untrusted: untrusted, tabId: tabId, surfaceId: surfaceId)
                    }
                }
                return true
            }
            guard let resolvedTarget = resolveTerminalOpenURLTarget(urlString, relativePaths: relativePaths) else {
                // Handled with nothing to open. Returning false would let Ghostty
                // run its own opener on the raw text, which is the wrong target.
                return true
            }
            return Self.openTerminalLink(resolvedTarget, context: context, untrusted: untrusted, tabId: surfaceView.tabId, surfaceId: surfaceView.terminalSurface?.id)
        default:
            return false
        }
    }

    private static let terminalLinkResolutionQueue = DispatchQueue(
        label: "term-mesh.terminal-link-resolution",
        qos: .userInitiated
    )

    /// Opens a terminal link outside term-mesh. Untrusted links go through
    /// `UntrustedURLOpener` so executable targets never reach Launch Services.
    private static func openTerminalLinkExternally(_ url: URL, untrusted: Bool) {
        if untrusted {
            UntrustedURLOpener.open(url.absoluteString)
        } else {
            _ = NSWorkspace.shared.open(url)
        }
    }

    private static func openTerminalLink(
        _ resolvedTarget: TerminalOpenURLTarget,
        context: TerminalOpenURLContext,
        untrusted: Bool,
        tabId: UUID?,
        surfaceId: UUID?
    ) -> Bool {
        let target = routeTerminalOpenURLTarget(resolvedTarget, context: context)

        // A relay surface has no local workspace in which to create an
        // embedded browser. Return handled before leaving this callback so
        // Ghostty does not run its fallback opener while holding the
        // renderer mutex; the actual OS open happens asynchronously.
        if context == .peerRelay {
            let urlToOpen = target.url
            #if DEBUG
            dlog("relay.link.open external scheme=\(urlToOpen.scheme ?? "unknown")")
            #endif
            DispatchQueue.main.async {
                openTerminalLinkExternally(urlToOpen, untrusted: untrusted)
            }
            return true
        }
        if !BrowserLinkOpenSettings.openTerminalLinksInTermMeshBrowser() {
            let urlToOpen = target.url
            DispatchQueue.main.async { openTerminalLinkExternally(urlToOpen, untrusted: untrusted) }
            return true
        }
        switch target {
        case let .external(url):
            DispatchQueue.main.async { openTerminalLinkExternally(url, untrusted: untrusted) }
            return true
        case let .embeddedBrowser(url):
            guard let host = BrowserInsecureHTTPSettings.normalizeHost(url.host ?? "") else {
                DispatchQueue.main.async { openTerminalLinkExternally(url, untrusted: untrusted) }
                return true
            }

            // If a host whitelist is configured and this host isn't in it, open externally.
            if !BrowserLinkOpenSettings.hostMatchesWhitelist(host) {
                DispatchQueue.main.async { openTerminalLinkExternally(url, untrusted: untrusted) }
                return true
            }
            guard let tabId, let surfaceId else { return false }
            // Ghostty runs this callback while holding the clicked surface's
            // renderer mutex. Opening the browser moves focus off that surface,
            // and ghostty_surface_set_focus takes the same mutex, so it must run
            // after the callback returns or the main thread deadlocks.
            DispatchQueue.main.async {
                let opened: Bool = {
                    guard let app = AppDelegate.shared,
                          let tabManager = app.tabManagerFor(tabId: tabId) ?? app.tabManager,
                          let workspace = tabManager.tabs.first(where: { $0.id == tabId }) else {
                        return false
                    }
                    if let targetPane = workspace.preferredBrowserTargetPane(fromPanelId: surfaceId) {
                        return workspace.newBrowserSurface(inPane: targetPane, url: url, focus: true) != nil
                    }
                    return workspace.newBrowserSplit(from: surfaceId, orientation: .horizontal, url: url) != nil
                }()
                if !opened {
                    openTerminalLinkExternally(url, untrusted: untrusted)
                }
            }
            return true
        }
    }

    private func applyBackgroundToKeyWindow() {
        guard let window = activeMainWindow() else { return }
        if termMeshShouldUseTransparentBackgroundWindow() {
            window.backgroundColor = .clear
            window.isOpaque = false
            if backgroundLogEnabled {
                logBackground("applied transparent window for behindWindow blur")
            }
        } else {
            let color = defaultBackgroundColor.withAlphaComponent(defaultBackgroundOpacity)
            window.backgroundColor = color
            window.isOpaque = color.alphaComponent >= 1.0
            if backgroundLogEnabled {
                logBackground("applied default window background color=\(color) opacity=\(String(format: "%.3f", color.alphaComponent))")
            }
        }
    }

    private func activeMainWindow() -> NSWindow? {
        let keyWindow = NSApp.keyWindow
        if let raw = keyWindow?.identifier?.rawValue,
           raw == "term-mesh.main" || raw.hasPrefix("term-mesh.main.") {
            return keyWindow
        }
        return NSApp.windows.first(where: { window in
            guard let raw = window.identifier?.rawValue else { return false }
            return raw == "term-mesh.main" || raw.hasPrefix("term-mesh.main.")
        })
    }

    func logBackground(_ message: String) {
        let timestamp = Self.backgroundLogTimestampFormatter.string(from: Date())
        let uptimeMs = (ProcessInfo.processInfo.systemUptime - backgroundLogStartUptime) * 1000
        let frame60 = Int((CACurrentMediaTime() * 60.0).rounded(.down))
        let frame120 = Int((CACurrentMediaTime() * 120.0).rounded(.down))
        let threadLabel = Thread.isMainThread ? "main" : "background"
        backgroundLogLock.lock()
        defer { backgroundLogLock.unlock() }
        backgroundLogSequence &+= 1
        let sequence = backgroundLogSequence
        let line =
            "\(timestamp) seq=\(sequence) t+\(String(format: "%.3f", uptimeMs))ms thread=\(threadLabel) frame60=\(frame60) frame120=\(frame120) term-mesh bg: \(message)\n"
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: backgroundLogURL.path) == false {
                FileManager.default.createFile(atPath: backgroundLogURL.path, contents: nil)
            }
            if let handle = try? FileHandle(forWritingTo: backgroundLogURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        }
    }
}
