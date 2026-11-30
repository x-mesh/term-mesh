import Foundation

/// File-backed session log for sampled diagnostics providers.
///
/// Only a UI session can enable recording; there is no marker or environment
/// source. Field keys and values are reduced to a token alphabet so a caller
/// cannot write free text, paths, or terminal bytes through this type.
final class DiagnosticSessionRecorder: @unchecked Sendable {
    typealias Clock = () -> Date

    static let defaultMaxBytes: UInt64 = 8 * 1024 * 1024
    static let maxValueLength = 64
    private static let formatVersion = 1

    let id: String
    let url: URL

    private let maxBytes: UInt64
    private let clock: Clock
    private let lock = NSLock()
    private let pid = ProcessInfo.processInfo.processIdentifier

    private var state: DiagnosticTraceState = .stopped
    private var endReason: DiagnosticTraceEndReason?
    private var bytesWritten: UInt64 = 0
    private var eventCount: UInt64 = 0
    private var writeSucceeded: Bool?
    private var writeFailure: String?
    private var startedAt: Date?
    private var stoppedAt: Date?
    private var wroteHeader = false
    private var session: UInt64 = 0

    init(
        id: String,
        directory: URL? = nil,
        maxBytes: UInt64 = DiagnosticSessionRecorder.defaultMaxBytes,
        clock: @escaping Clock = Date.init
    ) {
        self.id = Self.token(id)
        self.maxBytes = maxBytes
        self.clock = clock
        let base = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("term-mesh", isDirectory: true)
        let tag = Self.token(ProcessInfo.processInfo.environment["TERMMESH_TAG"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        let name = tag.isEmpty ? "diag-\(self.id).log" : "diag-\(self.id)-\(tag).log"
        url = base.appendingPathComponent(name)
        bytesWritten = Self.fileSize(url)
    }

    // MARK: - Session

    @discardableResult
    func start(now: Date? = nil) -> DiagnosticTraceStatus {
        lock.lock(); defer { lock.unlock() }
        let currentNow = now ?? clock()
        // A full or failed log stays ended until Delete clears it.
        if state == .recording || state == .full || state == .failed { return statusLocked() }
        if Self.fileSize(url) >= maxBytes {
            finishLocked(.full, reason: .full, now: currentNow)
            return statusLocked()
        }
        state = .recording
        session &+= 1
        endReason = nil
        writeSucceeded = nil
        writeFailure = nil
        startedAt = currentNow
        stoppedAt = nil
        wroteHeader = false
        return statusLocked()
    }

    @discardableResult
    func stop(reason: DiagnosticTraceEndReason = .user, now: Date? = nil) -> DiagnosticTraceStatus {
        lock.lock(); defer { lock.unlock() }
        if state == .recording {
            finishLocked(.stopped, reason: reason, now: now ?? clock())
        }
        return statusLocked()
    }

    func status() -> DiagnosticTraceStatus {
        lock.lock(); defer { lock.unlock() }
        return statusLocked()
    }

    /// The recording session a sample belongs to. Pass it back to `record`
    /// so a write queued in one session never lands in the next one.
    var currentSession: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return session
    }

    /// Appends one event line. Returns false, and writes nothing, unless the
    /// session is recording and, when given, is still `session`.
    @discardableResult
    func record(_ event: String, fields: [(key: String, value: String)], session expected: UInt64? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard state == .recording, expected == nil || expected == session else { return false }
        let stamp = Self.timestamp(clock())
        var line = "\(stamp) \(Self.token(event))"
        for field in fields {
            let key = Self.token(field.key)
            guard !key.isEmpty else { continue }
            line += " \(key)=\(Self.token(String(field.value.prefix(Self.maxValueLength))))"
        }
        guard writeLocked(line) else { return false }
        eventCount += 1
        writeSucceeded = true
        return true
    }

    // MARK: - Files

    func previewTail(maxBytes: Int = 12 * 1024) -> String {
        lock.lock(); defer { lock.unlock() }
        guard let handle = FileHandle(forReadingAtPath: url.path) else { return "" }
        defer { try? handle.close() }
        guard let length = try? handle.seekToEnd() else { return "" }
        let count = min(UInt64(max(0, maxBytes)), length)
        try? handle.seek(toOffset: length - count)
        guard let data = try? handle.read(upToCount: Int(count)) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    func export(to destination: URL) throws {
        lock.lock(); defer { lock.unlock() }
        // Copy beside the destination first, so a failed copy leaves an
        // existing export in place. NSSavePanel has already confirmed replacing it.
        let staged = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).partial")
        try FileManager.default.copyItem(at: url, to: staged)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
            } else {
                try FileManager.default.moveItem(at: staged, to: destination)
            }
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
    }

    @discardableResult
    func delete() -> DiagnosticTraceDeleteResult {
        lock.lock(); defer { lock.unlock() }
        if state == .recording { finishLocked(.stopped, reason: .user, now: clock()) }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            state = .stopped
            endReason = nil
            bytesWritten = 0
            eventCount = 0
            writeSucceeded = nil
            writeFailure = nil
            startedAt = nil
            stoppedAt = nil
            wroteHeader = false
            return .deleted(externalRecordingRemains: false)
        } catch {
            state = .failed
            endReason = .writeFailure
            writeSucceeded = false
            writeFailure = error.localizedDescription
            stoppedAt = clock()
            return .failed(error.localizedDescription, externalRecordingRemains: false)
        }
    }

    // MARK: - Tokens

    /// Keeps `[A-Za-z0-9._:-]` and replaces every other scalar with `_`.
    static func token(_ value: String) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.map { scalar in
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9", ".", "_", ":", "-": scalar
            default: "_"
            }
        }))
    }

    // MARK: - Private

    private func statusLocked() -> DiagnosticTraceStatus {
        DiagnosticTraceStatus(
            state: state, endReason: endReason,
            enablement: DiagnosticTraceEnablement(uiSession: state == .recording, marker: false, environment: false),
            bytesWritten: bytesWritten, eventCount: eventCount, writeSucceeded: writeSucceeded,
            writeFailure: writeFailure, startedAt: startedAt, stoppedAt: stoppedAt
        )
    }

    private func finishLocked(_ newState: DiagnosticTraceState, reason: DiagnosticTraceEndReason, now: Date) {
        state = newState
        endReason = reason
        stoppedAt = now
    }

    private func writeLocked(_ line: String) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            if !FileManager.default.fileExists(atPath: url.path) {
                guard FileManager.default.createFile(
                    atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]
                ) else { throw CocoaError(.fileWriteUnknown) }
            }
            guard let handle = FileHandle(forWritingAtPath: url.path) else { throw CocoaError(.fileNoSuchFile) }
            defer { try? handle.close() }
            let end = try handle.seekToEnd()
            let prefix = (!wroteHeader || end == 0) ? header() + "\n" : ""
            let data = Data((prefix + line + "\n").utf8)
            guard end + UInt64(data.count) <= maxBytes else {
                finishLocked(.full, reason: .full, now: clock())
                return false
            }
            try handle.write(contentsOf: data)
            bytesWritten = end + UInt64(data.count)
            wroteHeader = true
            return true
        } catch {
            state = .failed
            endReason = .writeFailure
            stoppedAt = clock()
            writeSucceeded = false
            writeFailure = error.localizedDescription
            return false
        }
    }

    private func header() -> String {
        "# diag provider=\(id) v=\(Self.formatVersion) wall=\(Self.timestamp(clock())) pid=\(pid)"
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func fileSize(_ url: URL) -> UInt64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
    }
}
