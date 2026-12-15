import Bonsplit
import Foundation

/// How much the remote-work path says about what it is doing.
enum RemoteWorkLogLevel: String, CaseIterable, Identifiable {
    /// Only what the user needs: a step succeeded, or why one refused.
    case info
    /// Every decision with its inputs — which pane, which paths, which guard
    /// rejected and what it saw.
    case debug

    var id: String { rawValue }
    var label: String { self == .info ? "Info" : "Debug" }
}

/// How urgently a Live Activity line needs attention.
enum RemoteWorkLogSeverity: String, Hashable, Sendable {
    case info
    case warning
    case error
}

/// One remote-work line as the UI shows it.
struct RemoteWorkLogEntry: Identifiable, Equatable, Sendable {
    let id: UInt64
    /// The most recent time this line was emitted; a folded run reports its
    /// latest occurrence, which is what "is this still happening?" asks.
    var date: Date
    let message: String
    let severity: RemoteWorkLogSeverity
    /// Consecutive identical lines are folded rather than repeated, the same
    /// way the file does it. A 15s probe would otherwise push everything else
    /// out of the window within an hour.
    var repeatCount: Int = 1
}

/// The recent remote-work lines, kept in memory so any number of views can
/// read them.
///
/// `RemoteWorkLog.sink` is a single closure owned by whichever view set it
/// last, so a second reader silently stole the first one's lines. More
/// importantly, a sink only ever delivers what happens *after* someone
/// subscribes — and the lines that explain a failure are usually already
/// past by the time anyone opens a panel to look. This keeps them.
@MainActor
final class RemoteWorkLogBuffer: ObservableObject {
    static let shared = RemoteWorkLogBuffer()

    /// Enough to cover the minutes before a sheet was opened, bounded so a
    /// week-long session cannot grow it without limit.
    static let capacity = 2000

    @Published private(set) var entries: [RemoteWorkLogEntry] = []
    private var nextID: UInt64 = 0

    func record(
        _ message: String,
        severity: RemoteWorkLogSeverity,
        at date: Date = Date()
    ) {
        if var last = entries.last, last.message == message, last.severity == severity {
            last.repeatCount += 1
            last.date = date
            entries[entries.count - 1] = last
            return
        }
        nextID += 1
        entries.append(
            RemoteWorkLogEntry(
                id: nextID, date: date, message: message, severity: severity
            )
        )
        if entries.count > Self.capacity {
            entries.removeFirst(entries.count - Self.capacity)
        }
    }

    /// Lines emitted at or after `date`, newest last.
    func entries(since date: Date) -> [RemoteWorkLogEntry] {
        entries.filter { $0.date >= date }
    }

    func clear() {
        entries.removeAll()
    }
}

/// Progress and failures of the remote-work path (peer connections and
/// remote panes).
///
/// This path used to fail invisibly: a guard set `errorMessage` that no view
/// on screen rendered, so a button press looked like nothing had happened at
/// all. Everything now goes to
/// three places at once — the Live Activity list the user is already watching,
/// a file for after the fact, and the shared debug log.
///
/// The file is separate from the app's debug log on purpose: that one is a
/// 500-entry ring that layout tracing floods, so a handful of lines are gone
/// before anyone can read them.
enum RemoteWorkLog {
    /// Receives every emitted line, for the Live Activity list. Set by the
    /// workspace that owns the drawer.
    @MainActor static var sink: ((String, RemoteWorkLogSeverity) -> Void)?

    @MainActor static var level: RemoteWorkLogLevel = .info

    /// Tag-isolated like the daemon's own log, so parallel dev builds do not
    /// interleave.
    static var path: String {
        // A test run writes here too, and it is the same file the installed
        // app is using — a suite exercising mock hosts and `example.invalid`
        // tunnels lands its lines in the middle of the log someone is reading
        // to diagnose a live machine. `TERMMESH_TAG` isolates a tagged dev
        // build, but no test sets one, so isolate on the signal XCTest itself
        // provides.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil {
            return "/tmp/term-mesh-remote-work-tests.log"
        }
        let tag = ProcessInfo.processInfo.environment["TERMMESH_TAG"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return tag.isEmpty ? "/tmp/term-mesh-remote-work.log" : "/tmp/term-mesh-remote-work-\(tag).log"
    }

    /// A line the user should see regardless of level.
    @MainActor static func info(_ message: String) {
        emit(message, at: .info, severity: .info)
    }

    /// A condition that needs attention but has not yet proved the operation failed.
    @MainActor static func warning(_ message: String) {
        emit(message, at: .info, severity: .warning)
    }

    /// A failed operation. Always visible at every log level.
    @MainActor static func error(_ message: String) {
        emit(message, at: .info, severity: .error)
    }

    /// Detail that only matters when something is being diagnosed.
    @MainActor static func debug(_ message: String) {
        emit(message, at: .debug, severity: .info)
    }

    /// `info`, from a thread that is not the main one.
    ///
    /// The paths worth watching most — the SSH tunnel, the relay pump, a file
    /// being copied to a peer — all run off the main actor, while the list
    /// these lines feed lives on it. The file leg is written right here so the
    /// recorded order still matches the order things happened; only the
    /// on-screen leg hops, and it hops per line rather than in a batch so a
    /// hang mid-sequence still shows everything up to it.
    nonisolated static func infoOffMain(_ message: String) {
        emitOffMain(message, at: .info, severity: .info)
    }

    nonisolated static func warningOffMain(_ message: String) {
        emitOffMain(message, at: .info, severity: .warning)
    }

    nonisolated static func errorOffMain(_ message: String) {
        emitOffMain(message, at: .info, severity: .error)
    }

    /// `debug`, from a thread that is not the main one.
    nonisolated static func debugOffMain(_ message: String) {
        emitOffMain(message, at: .debug, severity: .info)
    }

    @MainActor
    private static func emit(
        _ message: String,
        at messageLevel: RemoteWorkLogLevel,
        severity: RemoteWorkLogSeverity
    ) {
        // The file keeps everything: the level is about how much to show, not
        // how much to record, and a failure is usually read after the fact.
        append("[\(messageLevel.rawValue)] [\(severity.rawValue)] \(message)")
        #if DEBUG
        dlog("remotework.\(message)")
        #endif
        guard messageLevel == .info || level == .debug else { return }
        RemoteWorkLogBuffer.shared.record(message, severity: severity)
        sink?(message, severity)
    }

    nonisolated private static func emitOffMain(
        _ message: String,
        at messageLevel: RemoteWorkLogLevel,
        severity: RemoteWorkLogSeverity
    ) {
        append("[\(messageLevel.rawValue)] [\(severity.rawValue)] \(message)")
        #if DEBUG
        dlog("remotework.\(message)")
        #endif
        Task { @MainActor in
            guard messageLevel == .info || level == .debug else { return }
            RemoteWorkLogBuffer.shared.record(message, severity: severity)
            sink?(message, severity)
        }
    }

    private static let queue = DispatchQueue(label: "com.termmesh.remote-work-log")

    /// Built once. A formatter per line was affordable when only the
    /// checkpoint path wrote here; now that every tunnel transition and every
    /// dropped-output gap does, it is not.
    private static let stampFormatter = ISO8601DateFormatter()

    /// Past this, the oldest half of the file is dropped.
    ///
    /// It lives in `/tmp` and a machine that stays connected for a week would
    /// otherwise grow one without limit. A second file to go looking through
    /// is a cost with no matching benefit, so this rewrites in place rather
    /// than rotating — but it keeps the newer half. Truncating to zero, which
    /// is what this used to do, throws away every line at the moment the file
    /// fills: the reader arrives just after the wipe and finds nothing, which
    /// is the worst possible time for the log to be empty.
    private static let maxFileBytes: UInt64 = 8 * 1024 * 1024

    /// Consecutive identical messages are counted, not repeated.
    ///
    /// Two individually reasonable decisions collide here: the file records
    /// every level because "the level is about how much to show, not how much
    /// to record", and `SessionHostPanes` polls the local daemon every 15
    /// seconds, each pass opening a connection whose handshake logs one line
    /// at debug. Measured on a live machine, that one line was **99% of a 7.4
    /// MB log** — a budget whose overflow then discards everything, spent
    /// almost entirely on a sentence already known to be the same.
    ///
    /// Counting rather than suppressing keeps what a repeat actually carries:
    /// that it is still happening, and how often. The tally is flushed when
    /// the message changes, so the run is closed by the line that follows it.
    private static var lastMessage: String?
    private static var repeatCount = 0
    /// Flush a run this long even while it continues, so a repeat that lasts
    /// hours still leaves a trace inside the window a reader is looking at
    /// rather than only when it finally stops.
    static let maxSuppressedRepeats = 200

    private static func append(_ rawMessage: String) {
        let stamp = stampFormatter.string(from: Date())
        let message = sanitizedForFile(rawMessage, homeDirectory: homeDirectory)
        queue.async {
            if message == lastMessage {
                repeatCount += 1
                guard repeatCount >= maxSuppressedRepeats else { return }
                writeLine("\(stamp) [repeat] last message ×\(repeatCount)")
                repeatCount = 0
                return
            }
            if repeatCount > 0 {
                writeLine("\(stamp) [repeat] previous message ×\(repeatCount)")
            }
            lastMessage = message
            repeatCount = 0
            writeLine("\(stamp) \(message)")
        }
    }

    /// Serialized by `queue`; never call directly.
    private static func writeLine(_ line: String) {
        guard let data = "\(line)\n".data(using: .utf8) else { return }
        guard let handle = openOwnFile() else { return }
        defer { try? handle.close() }
        if let size = try? handle.seekToEnd(), size > maxFileBytes {
            dropOldestHalf(handle, size: size)
        }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }

    /// `/tmp` is shared by every account on the Mac, and earlier builds
    /// created this file world-readable. Checked on every write, not once:
    /// a file left by an earlier build, or recreated by another process of
    /// the same tag, would otherwise keep its old mode.
    private nonisolated static let ownerOnlyMode: mode_t = 0o600

    /// The open log, or nil when the file at `path` is not one this account
    /// alone owns and can write.
    ///
    /// The path is predictable and `/tmp` is writable by every account, so
    /// what sits there may be another account's file, a link to one of this
    /// account's own files elsewhere, or a file whose mode or access list
    /// still lets others in. Writing would put remote host names, the account
    /// name and ssh errors into it. So the file is opened without following a
    /// link, checked through that descriptor (not the path, which can change
    /// between a check and the write), narrowed only once it is known to be
    /// ours and nowhere else, and checked again after narrowing.
    private static func openOwnFile() -> FileHandle? {
        let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, ownerOnlyMode)
        guard fd >= 0 else {
            reportRefusal(errno == ELOOP ? "the path is a symbolic link" : "open failed (errno \(errno))")
            return nil
        }
        guard let before = fileState(fd) else {
            close(fd)
            reportRefusal("fstat failed (errno \(errno))")
            return nil
        }
        // Narrowing another account's file fails anyway, and narrowing a
        // second name for one of ours would change that other file: only a
        // file that is ours and has one name gets its mode and entries cut.
        if before.ownerUID == getuid(), before.isRegular, before.linkCount == 1 {
            if before.mode != ownerOnlyMode { _ = fchmod(fd, ownerOnlyMode) }
            if before.hasExtendedACL { removeAccessList(fd) }
        }
        guard let after = fileState(fd) else {
            close(fd)
            reportRefusal("fstat failed (errno \(errno))")
            return nil
        }
        if let reason = fileRefusal(after, currentUID: getuid()) {
            close(fd)
            reportRefusal(reason)
            return nil
        }
        lastRefusal = nil
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    struct LogFileState: Equatable {
        var ownerUID: uid_t
        var mode: mode_t
        var linkCount: nlink_t
        var isRegular: Bool
        var hasExtendedACL: Bool
    }

    /// Why the log must not be written to a file in this state, or nil.
    ///
    /// An access-list entry refuses the file even though only its owner can
    /// add one: `openOwnFile` already removed what it could, so an entry left
    /// here is one the owner could not remove, and it can grant others what
    /// the mode does not.
    nonisolated static func fileRefusal(_ state: LogFileState, currentUID: uid_t) -> String? {
        if !state.isRegular { return "not a regular file" }
        if state.ownerUID != currentUID { return "owned by uid \(state.ownerUID)" }
        if state.linkCount != 1 { return "the file has \(state.linkCount) names" }
        if state.mode != ownerOnlyMode { return "mode \(String(state.mode, radix: 8)) could not be narrowed" }
        if state.hasExtendedACL { return "an access list could not be removed" }
        return nil
    }

    private static func fileState(_ fd: Int32) -> LogFileState? {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        return LogFileState(
            ownerUID: info.st_uid,
            mode: info.st_mode & 0o7777,
            linkCount: info.st_nlink,
            isRegular: info.st_mode & S_IFMT == S_IFREG,
            hasExtendedACL: hasAccessList(fd)
        )
    }

    private static func hasAccessList(_ fd: Int32) -> Bool {
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return false }
        acl_free(UnsafeMutableRawPointer(acl))
        return true
    }

    private static func removeAccessList(_ fd: Int32) {
        guard let empty = acl_init(0) else { return }
        defer { acl_free(UnsafeMutableRawPointer(empty)) }
        _ = acl_set_fd_np(fd, empty, ACL_TYPE_EXTENDED)
    }

    /// Serialized by `queue`.
    private static var lastRefusal: String?

    /// Say once, outside the refused file, why lines stop reaching it.
    ///
    /// Silence would leave a reader of an empty log guessing, and a line per
    /// write would repeat what the first one said. No other path is tried: a
    /// second fixed `/tmp` name is open to the same planting, and a file
    /// elsewhere would not be where readers look. The in-memory lines the UI
    /// shows are unaffected.
    private static func reportRefusal(_ reason: String) {
        guard reason != lastRefusal else { return }
        lastRefusal = reason
        NSLog("[remote-work] not writing %@: %@", path, reason)
    }

    private static let homeDirectory = NSHomeDirectory()

    /// What the file keeps of a line.
    ///
    /// Only the account name goes: the home directory is written as `~`.
    /// Measured on a live log (7.4 MB), 27 lines named the account through
    /// `/Users/<name>` and none held a `.ssh/` path, but ssh stderr reaches
    /// this file through the tunnel's exit reason, and its `Load key` and
    /// `Identity file` lines name a key under the home. The rest of such a
    /// line stays: which key and what ssh said about it (bad permissions,
    /// `Permission denied (publickey)`, a refused forward) are what a reader
    /// diagnoses from, and the in-memory lines the UI shows are unchanged.
    nonisolated static func sanitizedForFile(_ message: String, homeDirectory: String) -> String {
        var home = homeDirectory
        while home.count > 1, home.hasSuffix("/") { home.removeLast() }
        guard home.count > 1, message.contains(home) else { return message }
        // A longer name that merely starts with the home (`/Users/ab2` for
        // `/Users/ab`) is another account's directory.
        let pattern = NSRegularExpression.escapedPattern(for: home) + "(?![A-Za-z0-9._-])"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return message }
        let range = NSRange(message.startIndex..., in: message)
        return regex.stringByReplacingMatches(in: message, range: range, withTemplate: "~")
    }

    /// Keep the newer half, cut at a line boundary.
    ///
    /// Reading half the cap into memory is affordable at this size and happens
    /// once per fill. A mid-line cut would leave a first line that parses as
    /// something it is not, so the surviving text starts after the first
    /// newline it contains.
    private static func dropOldestHalf(_ handle: FileHandle, size: UInt64) {
        let keep = maxFileBytes / 2
        guard (try? handle.seek(toOffset: size - keep)) != nil,
              let tail = try? handle.readToEnd(), !tail.isEmpty
        else {
            try? handle.truncate(atOffset: 0)
            return
        }
        let kept = tailAfterFirstPartialLine(tail)
        try? handle.truncate(atOffset: 0)
        try? handle.seek(toOffset: 0)
        try? handle.write(contentsOf: kept)
    }

    /// Drop everything up to and including the first newline.
    ///
    /// A cut at a byte offset lands mid-line, and the fragment left at the
    /// front would parse as a whole entry — a timestamp-less line, or worse a
    /// plausible one assembled from the tail of a message. Split out because
    /// that is the only judgement in the retention path, and it is not worth
    /// building an 8 MB file to check.
    nonisolated static func tailAfterFirstPartialLine(_ data: Data) -> Data {
        guard let newline = data.firstIndex(of: 0x0A) else { return Data() }
        return data.subdata(in: data.index(after: newline)..<data.endIndex)
    }

    #if DEBUG
    /// Block until every queued line has reached the file. Tests only: the
    /// write is asynchronous, so reading the file without this races it.
    static func drainForTesting() { queue.sync {} }

    /// Consecutive-repeat state is process-wide, so one test's trailing run
    /// would otherwise be counted into the next test's first line.
    static func resetRepeatStateForTesting() {
        queue.sync {
            lastMessage = nil
            repeatCount = 0
        }
    }
    #endif
}
