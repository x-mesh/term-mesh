import AppKit
import Carbon.HIToolbox

/// Privacy-safe input tracing for IME composition and focus changes.
///
/// The recorder accepts shape-only fields and never stores input text, raw
/// terminal bytes, clipboard contents, or the process environment. The hot
/// path uses a lock-protected writer and does not publish UI state.
enum IMETrace {
    private static let directoryURL = FileManager.default.urls(
        for: .cachesDirectory, in: .userDomainMask
    )[0].appendingPathComponent("term-mesh", isDirectory: true)

    static var markerPath: String { directoryURL.appendingPathComponent("ime-trace.on").path }

    private static var defaultPath: String {
        let tag = ProcessInfo.processInfo.environment["TERMMESH_TAG"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let safeTag = tag.unicodeScalars.map { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_"
                ? String(scalar) : "_"
        }.joined()
        let name = safeTag.isEmpty ? "ime-trace.log" : "ime-trace-\(safeTag).log"
        return directoryURL.appendingPathComponent(name).path
    }

    private static let pid = ProcessInfo.processInfo.processIdentifier
    static let maxLogBytes: UInt64 = 8 * 1024 * 1024
    private static let enabledTTL: TimeInterval = 1.0
    private static let lock = NSLock()
    private static var uiSessionEnabled = false
    private static var cachedMarker = false
    private static var cachedEnvironment = false
    private static var cachedAt: TimeInterval = -1
    private static var wroteHeader = false
    private static var state: DiagnosticTraceState = .stopped
    private static var endReason: DiagnosticTraceEndReason?
    private static var bytesWritten: UInt64 = 0
    private static var eventCount: UInt64 = 0
    private static var writeSucceeded: Bool?
    private static var writeFailure: String?
    private static var startedAt: Date?
    private static var stoppedAt: Date?

    private static var testPath: String?
    private static var testMaxBytes: UInt64?
    private static var testMarker: Bool?
    private static var testEnvironment: Bool?
    private static var testClock: (() -> Date)?

    // MARK: - Enablement

    static var path: String {
        lock.lock(); defer { lock.unlock() }
        return testPath ?? defaultPath
    }

    static var isEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        refreshExternalLocked()
        return enablementLocked().effective
    }

    static func enablement() -> DiagnosticTraceEnablement {
        lock.lock(); defer { lock.unlock() }
        refreshExternalLocked()
        return enablementLocked()
    }

    static func status() -> DiagnosticTraceStatus {
        lock.lock(); defer { lock.unlock() }
        refreshExternalLocked()
        stopWhenNoSourceLocked(now: clockLocked())
        activateExternalRecordingLocked()
        return statusLocked()
    }

    @discardableResult
    static func startUISession(now: Date? = nil) -> DiagnosticTraceStatus {
        lock.lock(); defer { lock.unlock() }
        refreshExternalLocked()
        let currentNow = now ?? clockLocked()
        stopWhenNoSourceLocked(now: currentNow)
        if state == .full || state == .failed { return statusLocked() }
        if fileSizeLocked() >= effectiveMaxBytesLocked() {
            finishLocked(.full, reason: .full, now: currentNow)
            return statusLocked()
        }
        uiSessionEnabled = true
        if state != .recording {
            state = .recording
            endReason = nil
            startedAt = currentNow
            stoppedAt = nil
        }
        return statusLocked()
    }

    @discardableResult
    static func stopUISession(
        reason: DiagnosticTraceEndReason = .user,
        now: Date? = nil
    ) -> DiagnosticTraceStatus {
        lock.lock(); defer { lock.unlock() }
        refreshExternalLocked()
        uiSessionEnabled = false
        let currentNow = now ?? clockLocked()
        if state == .recording {
            if enablementLocked().external {
                endReason = .uiStoppedExternalActive
            } else {
                finishLocked(.stopped, reason: reason, now: currentNow)
            }
        }
        return statusLocked()
    }

    static func previewTail(maxBytes: Int = 12 * 1024) -> String {
        lock.lock(); defer { lock.unlock() }
        let url = URL(fileURLWithPath: testPath ?? defaultPath)
        guard let handle = FileHandle(forReadingAtPath: url.path) else { return "" }
        defer { try? handle.close() }
        guard let length = try? handle.seekToEnd() else { return "" }
        let count = min(UInt64(max(0, maxBytes)), length)
        try? handle.seek(toOffset: length - count)
        guard let data = try? handle.read(upToCount: Int(count)) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func export(to url: URL) throws {
        lock.lock(); defer { lock.unlock() }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: testPath ?? defaultPath), to: url)
    }

    @discardableResult
    static func delete() -> DiagnosticTraceDeleteResult {
        lock.lock(); defer { lock.unlock() }
        refreshExternalLocked()
        uiSessionEnabled = false
        let externalRemains = enablementLocked().external
        do {
            let url = URL(fileURLWithPath: testPath ?? defaultPath)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            resetRecordingStateLocked()
            return .deleted(externalRecordingRemains: externalRemains)
        } catch {
            state = .failed
            endReason = .writeFailure
            writeSucceeded = false
            writeFailure = error.localizedDescription
            stoppedAt = clockLocked()
            return .failed(error.localizedDescription, externalRecordingRemains: externalRemains)
        }
    }

    static func configureForTesting(
        path: String,
        maxBytes: UInt64 = maxLogBytes,
        marker: Bool? = nil,
        environment: Bool? = nil,
        clock: @escaping () -> Date = Date.init
    ) {
        lock.lock(); defer { lock.unlock() }
        testPath = path
        testMaxBytes = maxBytes
        testMarker = marker
        testEnvironment = environment
        testClock = clock
        resetRecordingStateLocked()
        uiSessionEnabled = false
        cachedAt = -1
    }

    static func resetTestingConfiguration() {
        lock.lock(); defer { lock.unlock() }
        testPath = nil
        testMaxBytes = nil
        testMarker = nil
        testEnvironment = nil
        testClock = nil
        resetRecordingStateLocked()
        uiSessionEnabled = false
        cachedAt = -1
    }

    // MARK: - Privacy-safe input values

    static func keyLabel(keyCode: UInt16) -> String {
        switch Int(keyCode) {
        case kVK_Return: return "return"
        case kVK_Tab: return "tab"
        case kVK_Space: return "space"
        case kVK_CapsLock: return "capsLock"
        case kVK_JIS_Kana: return "jisKana"
        case kVK_JIS_Eisu: return "jisEisu"
        case kVK_F18: return "f18"
        case kVK_ANSI_KeypadEnter: return "keypadEnter"
        default: return isCharacterKey(keyCode) ? "char" : "control"
        }
    }

    static func isCharacterKey(_ keyCode: UInt16) -> Bool {
        switch Int(keyCode) {
        case kVK_Return, kVK_Tab, kVK_Space: return false
        case 0x00...0x32: return true
        case kVK_ANSI_KeypadDecimal, kVK_ANSI_KeypadMultiply, kVK_ANSI_KeypadPlus,
             kVK_ANSI_KeypadDivide, kVK_ANSI_KeypadMinus, kVK_ANSI_KeypadEquals,
             0x52...0x59, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9,
             kVK_JIS_Yen, kVK_JIS_Underscore, kVK_JIS_KeypadComma: return true
        default: return false
        }
    }

    static func shape(_ text: String) -> String {
        var syllable = 0, jamo = 0, ascii = 0, control = 0, other = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0xAC00...0xD7A3: syllable += 1
            case 0x1100...0x11FF, 0x3130...0x318F, 0xA960...0xA97F, 0xD7B0...0xD7FF: jamo += 1
            case 0x20...0x7E: ascii += 1
            case 0x00...0x1F, 0x7F: control += 1
            default: other += 1
            }
        }
        var parts = ["n=\(text.unicodeScalars.count)"]
        if syllable > 0 { parts.append("syl=\(syllable)") }
        if jamo > 0 { parts.append("jamo=\(jamo)") }
        if ascii > 0 { parts.append("ascii=\(ascii)") }
        if control > 0 { parts.append("ctl=\(control)") }
        if other > 0 { parts.append("other=\(other)") }
        return parts.joined(separator: ",")
    }

    static func modsLabel(_ flags: NSEvent.ModifierFlags) -> String {
        let device = flags.intersection(.deviceIndependentFlagsMask)
        var names: [String] = []
        if device.contains(.capsLock) { names.append("caps") }
        if device.contains(.shift) { names.append("shift") }
        if device.contains(.control) { names.append("ctrl") }
        if device.contains(.option) { names.append("opt") }
        if device.contains(.command) { names.append("cmd") }
        if device.contains(.function) { names.append("fn") }
        return names.isEmpty ? "-" : names.joined(separator: "+")
    }

    static func currentInputSourceID() -> String {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return "nil" }
        let id = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
        return shortSourceID(id)
    }

    static func shortSourceID(_ id: String) -> String {
        for prefix in ["com.apple.inputmethod.", "com.apple.keylayout."] where id.hasPrefix(prefix) {
            return String(id.dropFirst(prefix.count))
        }
        return id
    }

    // MARK: - Observers and recording

    private static var observers: [NSObjectProtocol] = []

    @MainActor
    static func installObservers() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let named: [(Notification.Name, String)] = [
            (NSTextInputContext.keyboardSelectionDidChangeNotification, "src.changed"),
            (NSWindow.didBecomeKeyNotification, "window.becomeKey"),
            (NSWindow.didResignKeyNotification, "window.resignKey"),
            (NSApplication.didBecomeActiveNotification, "app.becomeActive"),
            (NSApplication.didResignActiveNotification, "app.resignActive"),
        ]
        for (name, event) in named {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                guard isEnabled else { return }
                var fields = ["src=\(currentInputSourceID())"]
                if let window = note.object as? NSWindow {
                    fields.append("window=\(String(describing: type(of: window)))#\(window.windowNumber)")
                }
                let responder = NSApp.keyWindow?.firstResponder
                fields.append("fr=\(responder.map { String(describing: type(of: $0)) } ?? "nil")")
                if let client = responder as? NSTextInputClient { fields.append("marked=\(client.hasMarkedText() ? 1 : 0)") }
                record(event, surface: nil, fields)
            })
        }
    }

    @discardableResult
    static func record(_ event: String, surface: UUID?, _ fields: [String]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        refreshExternalLocked()
        guard enablementLocked().effective else { return false }
        activateExternalRecordingLocked()
        guard state == .recording else { return false }
        var line = "\(String(format: "%.3f", ProcessInfo.processInfo.systemUptime)) p\(pid) \(safeToken(event))"
        if let surface { line += " surface=\(surface.uuidString.prefix(8))" }
        let safeFields = fields.compactMap(safeField)
        if !safeFields.isEmpty { line += " " + safeFields.joined(separator: " ") }
        guard writeLocked(line) else { return false }
        eventCount += 1
        writeSucceeded = true
        return true
    }

    private static func refreshExternalLocked() {
        let now = ProcessInfo.processInfo.systemUptime
        guard cachedAt < 0 || now - cachedAt >= enabledTTL else { return }
        cachedMarker = testMarker ?? FileManager.default.fileExists(atPath: markerPath)
        cachedEnvironment = testEnvironment ?? (ProcessInfo.processInfo.environment["TERMMESH_IME_TRACE"] != nil)
        cachedAt = now
    }

    private static func enablementLocked() -> DiagnosticTraceEnablement {
        DiagnosticTraceEnablement(uiSession: uiSessionEnabled, marker: cachedMarker, environment: cachedEnvironment)
    }

    private static func activateExternalRecordingLocked() {
        guard enablementLocked().external, state == .stopped else { return }
        state = .recording
        endReason = nil
        startedAt = startedAt ?? clockLocked()
        stoppedAt = nil
    }

    private static func stopWhenNoSourceLocked(now: Date) {
        guard state == .recording, !enablementLocked().effective else { return }
        finishLocked(.stopped, reason: .externalSourceStopped, now: now)
    }

    private static func statusLocked() -> DiagnosticTraceStatus {
        DiagnosticTraceStatus(
            state: state, endReason: endReason, enablement: enablementLocked(),
            bytesWritten: bytesWritten, eventCount: eventCount, writeSucceeded: writeSucceeded,
            writeFailure: writeFailure, startedAt: startedAt, stoppedAt: stoppedAt
        )
    }

    private static func finishLocked(_ newState: DiagnosticTraceState, reason: DiagnosticTraceEndReason, now: Date) {
        state = newState
        endReason = reason
        stoppedAt = now
        uiSessionEnabled = false
    }

    private static func resetRecordingStateLocked() {
        state = .stopped
        endReason = nil
        bytesWritten = fileSizeLocked()
        eventCount = 0
        writeSucceeded = nil
        writeFailure = nil
        startedAt = nil
        stoppedAt = nil
        wroteHeader = false
    }

    private static func fileSizeLocked() -> UInt64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: testPath ?? defaultPath)
        return (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    private static func effectiveMaxBytesLocked() -> UInt64 { testMaxBytes ?? maxLogBytes }
    private static func clockLocked() -> Date { testClock?() ?? Date() }

    private static func writeLocked(_ line: String) -> Bool {
        let url = URL(fileURLWithPath: testPath ?? defaultPath)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            if !FileManager.default.fileExists(atPath: url.path) {
                guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
            }
            guard let handle = FileHandle(forWritingAtPath: url.path) else { throw CocoaError(.fileNoSuchFile) }
            defer { try? handle.close() }
            let end = try handle.seekToEnd()
            let prefix = (!wroteHeader || end == 0) ? header() + "\n" : ""
            let data = Data((prefix + line + "\n").utf8)
            guard end + UInt64(data.count) <= effectiveMaxBytesLocked() else {
                finishLocked(.full, reason: .full, now: clockLocked())
                return false
            }
            try handle.write(contentsOf: data)
            bytesWritten = end + UInt64(data.count)
            wroteHeader = true
            return true
        } catch {
            state = .failed
            endReason = .writeFailure
            stoppedAt = clockLocked()
            uiSessionEnabled = false
            writeSucceeded = false
            writeFailure = error.localizedDescription
            return false
        }
    }

    private static func header() -> String {
        return "# ime-trace start wall=\(ISO8601DateFormatter().string(from: clockLocked())) uptime=\(String(format: "%.3f", ProcessInfo.processInfo.systemUptime)) pid=\(pid)"
    }

    private static let allowedFields: Set<String> = [
        "shape", "inKey", "sel", "repl", "src", "srcChanged", "marked", "window", "fr",
        "result", "hadMarked", "next", "key", "mods", "rep", "lagMs", "accum", "composing",
        "via", "by", "refocus", "reason"
    ]

    private static func safeField(_ field: String) -> String? {
        guard let separator = field.firstIndex(of: "=") else { return nil }
        let name = String(field[..<separator])
        guard allowedFields.contains(name) else { return nil }
        let rawValue = String(field[field.index(after: separator)...])
        if name == "key" {
            guard ["char", "space", "return", "tab", "capsLock", "jisKana", "jisEisu", "f18", "keypadEnter", "control"].contains(rawValue) else { return nil }
        }
        if name == "shape" {
            let shapePattern = #"^n=[0-9]+(,(syl|jamo|ascii|ctl|other)=[0-9]+)*$"#
            guard rawValue.range(of: shapePattern, options: .regularExpression) != nil else { return nil }
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.:, +[]#?()/"))
        let safeValue = rawValue.unicodeScalars.map { allowed.contains($0) ? String($0) : "_" }.joined().prefix(256)
        return "\(name)=\(safeValue)"
    }

    private static func safeToken(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        return String(value.unicodeScalars.map { allowed.contains($0) ? String($0) : "_" }.joined().prefix(80))
    }
}
