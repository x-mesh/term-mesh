import Foundation
import Darwin
import PeerProto
import CryptoKit

struct PeerPortShareServeSnapshot: Sendable, Equatable {
    let body: Data
    let etag: String
}

struct PeerPortShareForegroundLease: Sendable, Equatable {
    let sessionID: String
    let nodeIdentity: String
    let tailnetDNSName: String
    let tailnetAddresses: [String]
}

enum PeerPortShareWireID {
    /// Shares are minted as lowercase hyphenated UUID strings, and lookups
    /// compare those strings exactly, so the wire's 16 raw bytes must be
    /// rebuilt into the same form rather than hex-joined.
    static func shareID(fromWire bytes: Data) -> String? {
        guard bytes.count == 16 else { return nil }
        let uuid = bytes.withUnsafeBytes { raw -> uuid_t in
            let b = raw.bindMemory(to: UInt8.self)
            return (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                    b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])
        }
        return UUID(uuid: uuid).uuidString.lowercased()
    }
}

enum PeerPortShareServeConfigMutation {
    static func fingerprint(sessionID: String, port: UInt16, proxyPort: UInt16) -> String {
        let entry: [String: Any] = ["TCPForward": "127.0.0.1:\(proxyPort)"]
        return fingerprint(sessionID: sessionID, port: port, entry: entry)
    }

    static func adding(
        to body: Data,
        sessionID: String,
        listenerPort: UInt16,
        proxyPort: UInt16
    ) throws -> (body: Data, fingerprint: String)? {
        guard listenerPort > 0, proxyPort > 0, !sessionID.isEmpty else {
            throw PeerPortShareLocalAPIError.invalidResponse
        }
        let decoded = try JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed])
        var root = try dictionary(decoded)
        var foreground = try dictionary(root["Foreground"])
        var own = try dictionary(foreground[sessionID])
        var ownTCP = try dictionary(own["TCP"])
        let key = String(listenerPort)
        guard try !hasTCPPort(key, in: root, excludingSession: sessionID) else { return nil }
        guard ownTCP[key] == nil else { return nil }
        let entry: [String: Any] = ["TCPForward": "127.0.0.1:\(proxyPort)"]
        ownTCP[key] = entry
        own["TCP"] = ownTCP
        foreground[sessionID] = own
        root["Foreground"] = foreground
        let updated = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        return (updated, fingerprint(sessionID: sessionID, port: listenerPort, entry: entry))
    }

    static func removing(
        from body: Data,
        sessionID: String,
        listenerPort: UInt16,
        proxyPort: UInt16,
        expectedFingerprint: String
    ) throws -> Data? {
        guard var root = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              var foreground = root["Foreground"] as? [String: Any],
              var own = foreground[sessionID] as? [String: Any],
              var ownTCP = own["TCP"] as? [String: Any] else {
            return nil
        }
        let key = String(listenerPort)
        let expectedEntry: [String: Any] = ["TCPForward": "127.0.0.1:\(proxyPort)"]
        guard let current = ownTCP[key] as? [String: Any],
              NSDictionary(dictionary: current).isEqual(to: expectedEntry),
              fingerprint(sessionID: sessionID, port: listenerPort, entry: current) == expectedFingerprint else {
            return nil
        }
        ownTCP.removeValue(forKey: key)
        if ownTCP.isEmpty {
            own.removeValue(forKey: "TCP")
        } else {
            own["TCP"] = ownTCP
        }
        if own.isEmpty {
            foreground.removeValue(forKey: sessionID)
        } else {
            foreground[sessionID] = own
        }
        root["Foreground"] = foreground
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    private static func hasTCPPort(
        _ key: String,
        in root: [String: Any],
        excludingSession sessionID: String
    ) throws -> Bool {
        if try dictionary(root["TCP"])[key] != nil { return true }
        let foreground = try dictionary(root["Foreground"])
        for (candidateSession, value) in foreground where candidateSession != sessionID {
            let config = try dictionary(value)
            if try dictionary(config["TCP"])[key] != nil { return true }
        }
        return false
    }

    private static func dictionary(_ value: Any?) throws -> [String: Any] {
        guard let value, !(value is NSNull) else { return [:] }
        guard let fields = value as? [String: Any] else {
            throw PeerPortShareLocalAPIError.invalidResponse
        }
        return fields
    }

    private static func fingerprint(sessionID: String, port: UInt16, entry: [String: Any]) -> String {
        let serialized = (try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])) ?? Data()
        let payload = Data("\(sessionID):\(port):".utf8) + serialized
        return Data(SHA256.hash(data: payload)).map { String(format: "%02x", $0) }.joined()
    }
}

enum PeerPortShareLocalAPITransaction {
    static func add(
        client: any PeerPortShareLocalAPIClient,
        lease: PeerPortShareForegroundLease,
        mapping: PeerPortShareMapping,
        listenerPort: UInt16,
        proxyPort: UInt16
    ) async throws -> String {
        guard mapping.nodeIdentity == lease.nodeIdentity,
              mapping.foregroundSessionID == lease.sessionID,
              mapping.hostPort == listenerPort else {
            throw PeerPortShareTransactionError.mappingIdentityMismatch
        }
        for attempt in 0..<3 {
            let current = try await client.readServeConfig()
            guard let proposed = try PeerPortShareServeConfigMutation.adding(
                to: current.body,
                sessionID: lease.sessionID,
                listenerPort: listenerPort,
                proxyPort: proxyPort
            ) else {
                throw PeerPortShareTransactionError.tailnetPortConflict
            }
            do {
                try await client.compareAndSetServeConfig(proposed.body, etag: current.etag)
            } catch PeerPortShareLocalAPIError.etagConflict {
                if attempt == 2 { throw PeerPortShareTransactionError.etagConflict }
                continue
            }
            let confirmed = try await client.readServeConfig()
            guard try PeerPortShareServeConfigMutation.removing(
                from: confirmed.body,
                sessionID: lease.sessionID,
                listenerPort: listenerPort,
                proxyPort: proxyPort,
                expectedFingerprint: proposed.fingerprint
            ) != nil else {
                throw PeerPortShareTransactionError.mappingIdentityMismatch
            }
            return proposed.fingerprint
        }
        throw PeerPortShareTransactionError.etagConflict
    }

    static func remove(
        client: any PeerPortShareLocalAPIClient,
        lease: PeerPortShareForegroundLease,
        mapping: PeerPortShareMapping,
        listenerPort: UInt16,
        proxyPort: UInt16
    ) async throws {
        guard mapping.nodeIdentity == lease.nodeIdentity,
              mapping.foregroundSessionID == lease.sessionID,
              mapping.hostPort == listenerPort else {
            throw PeerPortShareTransactionError.unsafeRemoval
        }
        for attempt in 0..<3 {
            let current = try await client.readServeConfig()
            guard let next = try PeerPortShareServeConfigMutation.removing(
                from: current.body,
                sessionID: lease.sessionID,
                listenerPort: listenerPort,
                proxyPort: proxyPort,
                expectedFingerprint: mapping.fingerprint
            ) else {
                let config = try JSONSerialization.jsonObject(with: current.body) as? [String: Any]
                let foreground = config?["Foreground"] as? [String: Any]
                let own = foreground?[lease.sessionID] as? [String: Any]
                let tcp = own?["TCP"] as? [String: Any]
                if tcp?[String(listenerPort)] == nil { return }
                throw PeerPortShareTransactionError.unsafeRemoval
            }
            do {
                try await client.compareAndSetServeConfig(next, etag: current.etag)
                return
            } catch PeerPortShareLocalAPIError.etagConflict {
                if attempt == 2 { throw PeerPortShareTransactionError.etagConflict }
            }
        }
        throw PeerPortShareTransactionError.etagConflict
    }
}

enum PeerPortShareLocalAPIError: Error, Equatable {
    case unavailable
    case invalidResponse
    case etagConflict
    case rejected(status: Int)
}

protocol PeerPortShareLocalAPIClient: Sendable {
    func acquireForegroundLease() async throws -> PeerPortShareForegroundLease
    func isForegroundLeaseLive(_ lease: PeerPortShareForegroundLease) async -> Bool
    func readServeConfig() async throws -> PeerPortShareServeSnapshot
    func compareAndSetServeConfig(_ body: Data, etag: String) async throws
    func closeForegroundLease() async
}

extension PeerPortShareLocalAPIClient {
    func isForegroundLeaseLive(_ lease: PeerPortShareForegroundLease) async -> Bool {
        guard let current = try? await acquireForegroundLease() else { return false }
        return current.sessionID == lease.sessionID && current.nodeIdentity == lease.nodeIdentity
    }
}

struct PeerPortShareLocalAPICredentials: Sendable, Equatable {
    let port: UInt16
    let token: String
}

enum PeerPortShareMacSysCredentials {
    static func read(
        directory: URL = URL(fileURLWithPath: "/Library/Tailscale", isDirectory: true)
    ) throws -> PeerPortShareLocalAPICredentials {
        var directoryStat = stat()
        guard lstat(directory.path, &directoryStat) == 0,
              (directoryStat.st_mode & S_IFMT) == S_IFDIR,
              directoryStat.st_uid == 0,
              (directoryStat.st_mode & 0o022) == 0 else {
            throw PeerPortShareLocalAPIError.unavailable
        }

        let portLink = directory.appendingPathComponent("ipnport")
        var linkStat = stat()
        guard lstat(portLink.path, &linkStat) == 0,
              (linkStat.st_mode & S_IFMT) == S_IFLNK,
              linkStat.st_uid == 0 else {
            throw PeerPortShareLocalAPIError.unavailable
        }
        var linkBytes = [CChar](repeating: 0, count: 32)
        let linkLength = linkBytes.withUnsafeMutableBufferPointer {
            readlink(portLink.path, $0.baseAddress!, $0.count - 1)
        }
        guard linkLength > 0 else { throw PeerPortShareLocalAPIError.unavailable }
        let portText = String(decoding: linkBytes.prefix(linkLength).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard portText.allSatisfy(\.isNumber), let portValue = UInt16(portText), portValue > 0 else {
            throw PeerPortShareLocalAPIError.unavailable
        }

        let tokenURL = directory.appendingPathComponent("sameuserproof-\(portText)")
        let descriptor = open(tokenURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw PeerPortShareLocalAPIError.unavailable }
        defer { Darwin.close(descriptor) }
        var fileStat = stat()
        guard fstat(descriptor, &fileStat) == 0,
              (fileStat.st_mode & S_IFMT) == S_IFREG,
              fileStat.st_uid == 0,
              fileStat.st_gid == 80,
              (fileStat.st_mode & 0o777) == 0o640,
              fileStat.st_nlink == 1,
              fileStat.st_size > 0,
              fileStat.st_size <= 128 else {
            throw PeerPortShareLocalAPIError.unavailable
        }
        var bytes = [UInt8](repeating: 0, count: Int(fileStat.st_size))
        let readCount = bytes.withUnsafeMutableBytes {
            Darwin.read(descriptor, $0.baseAddress, $0.count)
        }
        guard readCount == bytes.count,
              let tokenWithNewline = String(bytes: bytes, encoding: .utf8) else {
            throw PeerPortShareLocalAPIError.unavailable
        }
        let token = tokenWithNewline.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.count >= 20, token.count <= 128, token.allSatisfy(\.isHexDigit) else {
            throw PeerPortShareLocalAPIError.unavailable
        }
        return PeerPortShareLocalAPICredentials(port: portValue, token: token)
    }
}

actor MacSysPeerPortShareLocalAPIClient: PeerPortShareLocalAPIClient {
    private let credentials: PeerPortShareLocalAPICredentials
    private let session: URLSession
    private let leaseSession: URLSession
    private let onForegroundLoss: @Sendable (PeerPortShareForegroundLease) -> Void
    private var leaseTask: Task<Void, Never>?
    private var foregroundLease: PeerPortShareForegroundLease?
    private var acquisitionTask: Task<PeerPortShareForegroundLease, Error>?
    private var leaseGeneration: UInt64 = 0

    init(
        credentials: PeerPortShareLocalAPICredentials? = nil,
        onForegroundLoss: @escaping @Sendable (PeerPortShareForegroundLease) -> Void = { _ in }
    ) throws {
        self.credentials = try credentials ?? PeerPortShareMacSysCredentials.read()
        self.onForegroundLoss = onForegroundLoss
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        session = URLSession(configuration: configuration, delegate: NoRedirectURLSessionDelegate(), delegateQueue: nil)
        let streamConfiguration = URLSessionConfiguration.ephemeral
        streamConfiguration.connectionProxyDictionary = [:]
        streamConfiguration.timeoutIntervalForRequest = .infinity
        streamConfiguration.timeoutIntervalForResource = .infinity
        leaseSession = URLSession(
            configuration: streamConfiguration,
            delegate: NoRedirectURLSessionDelegate(),
            delegateQueue: nil
        )
    }

    func acquireForegroundLease() async throws -> PeerPortShareForegroundLease {
        if let foregroundLease, leaseTask != nil { return foregroundLease }
        if let acquisitionTask { return try await acquisitionTask.value }
        leaseGeneration &+= 1
        let generation = leaseGeneration
        let task = Task { try await self.openForegroundLease(generation: generation) }
        acquisitionTask = task
        do {
            return try await task.value
        } catch {
            if leaseGeneration == generation { acquisitionTask = nil }
            throw error
        }
    }

    private func openForegroundLease(generation: UInt64) async throws -> PeerPortShareForegroundLease {
        var request = makeRequest(path: "/localapi/v0/watch-ipn-bus?mask=18", method: "GET")
        request.timeoutInterval = .infinity
        let session = leaseSession
        let (bytes, sessionID) = try await withThrowingTaskGroup(
            of: (URLSession.AsyncBytes, String).self
        ) { group in
            group.addTask {
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw PeerPortShareLocalAPIError.invalidResponse
                }
                return (bytes, try await Self.firstForegroundSessionID(in: bytes))
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 10_000_000_000)
                throw PeerPortShareLocalAPIError.unavailable
            }
            guard let setup = try await group.next() else {
                throw PeerPortShareLocalAPIError.unavailable
            }
            group.cancelAll()
            return setup
        }
        try Task.checkCancellation()
        let lease = try await readLeaseIdentity(sessionID: sessionID)
        try Task.checkCancellation()
        guard leaseGeneration == generation else { throw CancellationError() }
        let task = Task.detached { [weak self] in
            do {
                for try await line in bytes.lines {
                    if Task.isCancelled { return }
                    guard line.utf8.count <= 64 * 1024,
                          let data = line.data(using: .utf8),
                          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let observedID = Self.foregroundSessionID(in: object) else { continue }
                    if observedID != sessionID { break }
                }
            } catch {}
            await self?.foregroundWatchEnded(generation: generation)
        }
        foregroundLease = lease
        leaseTask = task
        acquisitionTask = nil
        return lease
    }

    func isForegroundLeaseLive(_ lease: PeerPortShareForegroundLease) async -> Bool {
        foregroundLease?.sessionID == lease.sessionID
            && foregroundLease?.nodeIdentity == lease.nodeIdentity
            && leaseTask != nil
    }

    func readServeConfig() async throws -> PeerPortShareServeSnapshot {
        let (data, response) = try await perform(path: "/localapi/v0/serve-config", method: "GET", body: nil, etag: nil)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              data.count <= 1024 * 1024,
              let etag = http.value(forHTTPHeaderField: "ETag"), !etag.isEmpty else {
            throw PeerPortShareLocalAPIError.invalidResponse
        }
        return PeerPortShareServeSnapshot(body: data, etag: etag)
    }

    func compareAndSetServeConfig(_ body: Data, etag: String) async throws {
        guard !etag.isEmpty, body.count <= 1024 * 1024 else { throw PeerPortShareLocalAPIError.invalidResponse }
        let (_, response) = try await perform(path: "/localapi/v0/serve-config", method: "POST", body: body, etag: etag)
        guard let http = response as? HTTPURLResponse else { throw PeerPortShareLocalAPIError.invalidResponse }
        if http.statusCode == 412 { throw PeerPortShareLocalAPIError.etagConflict }
        guard (200..<300).contains(http.statusCode) else {
            throw PeerPortShareLocalAPIError.rejected(status: http.statusCode)
        }
    }

    func closeForegroundLease() async {
        leaseGeneration &+= 1
        let acquisition = acquisitionTask
        acquisitionTask = nil
        let task = leaseTask
        leaseTask = nil
        foregroundLease = nil
        acquisition?.cancel()
        task?.cancel()
    }

    private func foregroundWatchEnded(generation: UInt64) {
        guard leaseGeneration == generation else { return }
        let lostLease = foregroundLease
        foregroundLease = nil
        leaseTask = nil
        if let lostLease { onForegroundLoss(lostLease) }
    }

    private nonisolated static func firstForegroundSessionID(in bytes: URLSession.AsyncBytes) async throws -> String {
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.utf8.count <= 64 * 1024 else {
                throw PeerPortShareLocalAPIError.invalidResponse
            }
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            let sessionID = foregroundSessionID(in: object)
            if let sessionID, !sessionID.isEmpty { return sessionID }
        }
        throw PeerPortShareLocalAPIError.unavailable
    }

    private nonisolated static func foregroundSessionID(in object: [String: Any]) -> String? {
        (object["SessionID"] as? String) ?? (object["sessionID"] as? String)
    }

    private func readLeaseIdentity(sessionID: String) async throws -> PeerPortShareForegroundLease {
        let (data, response) = try await perform(path: "/localapi/v0/status", method: "GET", body: nil, etag: nil)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              data.count <= 1024 * 1024,
              let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let selfNode = status["Self"] as? [String: Any],
              let dnsName = selfNode["DNSName"] as? String,
              !dnsName.isEmpty,
              let nodeID = selfNode["ID"] as? String, !nodeID.isEmpty else {
            throw PeerPortShareLocalAPIError.invalidResponse
        }
        let addresses = selfNode["TailscaleIPs"] as? [String] ?? []
        guard !addresses.isEmpty else { throw PeerPortShareLocalAPIError.unavailable }
        return PeerPortShareForegroundLease(
            sessionID: sessionID,
            nodeIdentity: nodeID,
            tailnetDNSName: dnsName.trimmingCharacters(in: CharacterSet(charactersIn: ".")),
            tailnetAddresses: addresses
        )
    }

    private func makeRequest(path: String, method: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(credentials.port)\(path)")!)
        request.httpMethod = method
        let auth = Data(":\(credentials.token)".utf8).base64EncodedString()
        request.setValue("Basic \(auth)", forHTTPHeaderField: "Authorization")
        request.setValue("18", forHTTPHeaderField: "Tailscale-Cap")
        return request
    }

    private func perform(path: String, method: String, body: Data?, etag: String?) async throws -> (Data, URLResponse) {
        var request = makeRequest(path: path, method: method)
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-Match") }
        let (bytes, response) = try await session.bytes(for: request)
        var data = Data()
        for try await byte in bytes {
            guard data.count < 1024 * 1024 else { throw PeerPortShareLocalAPIError.invalidResponse }
            data.append(byte)
        }
        return (data, response)
    }
}

private final class NoRedirectURLSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct PeerPortShareRuntime: Sendable, Equatable {
    let nodeIdentity: String
    let foregroundSessionID: String
    let tailnetAddress: String
    let etag: String
    let runtimeDiscovered: Bool
    let backendCompatible: Bool
    let authorized: Bool

    var isUsable: Bool {
        runtimeDiscovered && backendCompatible && authorized && !nodeIdentity.isEmpty
            && !foregroundSessionID.isEmpty && !tailnetAddress.isEmpty && !etag.isEmpty
    }
}

struct PeerPortShareMapping: Codable, Sendable, Equatable {
    let shareID: String
    let idempotencyKey: String
    let requesterPeerID: String
    let workspaceID: String
    let surfaceID: String
    let nodeIdentity: String
    let foregroundSessionID: String
    let endpointID: String
    let ownerGeneration: String
    let revision: UInt64
    let hostPort: UInt16
    let proxyPort: UInt16
    let fingerprint: String
}

struct PeerPortShareEndpointIdentity: Sendable, Equatable {
    let endpointID: Data
    let ownerGeneration: Data
    let revision: UInt64
    let surfaceID: Data
}

struct PeerPortShareConfig: Sendable, Equatable {
    let etag: String
    let unmanagedFingerprint: String
    let unmanagedTCPPorts: Set<UInt16>
    let managedMappings: [PeerPortShareMapping]

    func adding(_ mapping: PeerPortShareMapping, expectedETag: String) -> Self? {
        guard etag == expectedETag,
              !unmanagedTCPPorts.contains(mapping.hostPort),
              !managedMappings.contains(where: { $0.hostPort == mapping.hostPort }),
              !managedMappings.contains(where: { $0.shareID == mapping.shareID }) else {
            return nil
        }
        return Self(
            etag: etag,
            unmanagedFingerprint: unmanagedFingerprint,
            unmanagedTCPPorts: unmanagedTCPPorts,
            managedMappings: managedMappings + [mapping]
        )
    }

    func removing(shareID: String, fingerprint: String, expectedETag: String) -> Self? {
        guard etag == expectedETag,
              let index = managedMappings.firstIndex(where: {
                  $0.shareID == shareID && $0.fingerprint == fingerprint
              }) else { return nil }
        var next = managedMappings
        next.remove(at: index)
        return Self(
            etag: etag,
            unmanagedFingerprint: unmanagedFingerprint,
            unmanagedTCPPorts: unmanagedTCPPorts,
            managedMappings: next
        )
    }
}

enum PeerPortShareJournalState: String, Codable, Sendable {
    case pending
    case active
    case revoking
    case cleanupPending
}

struct PeerPortShareJournalEntry: Codable, Sendable, Equatable {
    let mapping: PeerPortShareMapping
    var state: PeerPortShareJournalState
}

protocol PeerPortShareJournalStore: Sendable {
    func load() throws -> [PeerPortShareJournalEntry]
    func save(_ entries: [PeerPortShareJournalEntry]) throws
}

struct FilePeerPortShareJournal: PeerPortShareJournalStore {
    let fileURL: URL

    static func forBundle(_ bundleIdentifier: String?) -> Self {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("term-mesh", isDirectory: true)
        guard let bundleIdentifier, bundleIdentifier != PeerFederationSettings.productionBundleIdentifier else {
            return Self(fileURL: support.appendingPathComponent("peer-port-share-journal.json"))
        }
        let directory = support.appendingPathComponent(
            "peer-port-share-\(PeerFederationSettings.shortDigest(bundleIdentifier))",
            isDirectory: true
        )
        return Self(fileURL: directory.appendingPathComponent("journal.json"))
    }

    func load() throws -> [PeerPortShareJournalEntry] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        guard (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600 else {
            throw CocoaError(.fileReadNoPermission)
        }
        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode([PeerPortShareJournalEntry].self, from: data)
    }

    func save(_ entries: [PeerPortShareJournalEntry]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard chmod(directory.path, mode_t(S_IRUSR | S_IWUSR | S_IXUSR)) == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let data = try JSONEncoder().encode(entries)
        let temporaryURL = directory.appendingPathComponent(".journal-\(UUID().uuidString)")
        let fileFD = open(temporaryURL.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(S_IRUSR | S_IWUSR))
        guard fileFD >= 0 else { throw CocoaError(.fileReadUnknown) }
        var keepTemporary = true
        defer {
            close(fileFD)
            if keepTemporary { unlink(temporaryURL.path) }
        }
        let writeSucceeded = data.withUnsafeBytes { bytes -> Bool in
            guard let baseAddress = bytes.baseAddress else { return data.isEmpty }
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(fileFD, baseAddress.advanced(by: offset), bytes.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
        guard writeSucceeded, fsync(fileFD) == 0 else { throw CocoaError(.fileWriteUnknown) }
        guard rename(temporaryURL.path, fileURL.path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        keepTemporary = false
        let directoryFD = open(directory.path, O_RDONLY)
        guard directoryFD >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(directoryFD) }
        guard fsync(directoryFD) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

enum PeerPortShareTransactionError: Error, Equatable {
    case hostOptInRequired
    case backendUnavailable
    case attachmentRequired
    case invalidRequest
    case staleEndpoint
    case etagConflict
    case tailnetPortConflict
    case mappingIdentityMismatch
    case unsafeRemoval
    case idempotencyConflict
}

enum PeerPortShareTransactionPolicy {
    static func validate(
        request: Termmesh_Peer_V1_PortsServeRequest,
        context: PeerPortShareAuthorizationContext,
        hostOptedIn: Bool,
        runtime: PeerPortShareRuntime?
    ) -> PeerPortShareTransactionError? {
        guard hostOptedIn else { return .hostOptInRequired }
        guard let runtime, runtime.isUsable else { return .backendUnavailable }
        guard context.authenticatedPeerID.count == 16,
              !context.attachedSurfaceIDs.isEmpty else { return .attachmentRequired }
        guard request.requestID.count == 16,
              request.endpointID.count == 16,
              !request.ownerGeneration.isEmpty,
              request.idempotencyKey.count == 16,
              request.confirm else { return .invalidRequest }
        return nil
    }

    static func validateEndpoint(
        request: Termmesh_Peer_V1_PortsServeRequest,
        endpoint: PeerPortShareEndpointIdentity,
        context: PeerPortShareAuthorizationContext
    ) -> PeerPortShareTransactionError? {
        guard context.attachedSurfaceIDs.contains(endpoint.surfaceID) else {
            return .attachmentRequired
        }
        guard request.endpointID == endpoint.endpointID,
              request.ownerGeneration == endpoint.ownerGeneration,
              request.revision == endpoint.revision else {
            return .staleEndpoint
        }
        return nil
    }

    static func canRetryAfterETagConflict(
        retries: Int,
        current: PeerPortShareConfig,
        expectedUnmanagedFingerprint: String,
        mapping: PeerPortShareMapping
    ) -> Bool {
        retries < 3
            && current.unmanagedFingerprint == expectedUnmanagedFingerprint
            && !current.unmanagedTCPPorts.contains(mapping.hostPort)
            && !current.managedMappings.contains(where: { $0.hostPort == mapping.hostPort })
    }

    static func canRemove(
        mapping: PeerPortShareMapping,
        current: PeerPortShareConfig,
        runtime: PeerPortShareRuntime
    ) -> Bool {
        guard runtime.isUsable,
              runtime.nodeIdentity == mapping.nodeIdentity,
              runtime.foregroundSessionID == mapping.foregroundSessionID else { return false }
        return current.managedMappings.contains {
            $0.shareID == mapping.shareID && $0.fingerprint == mapping.fingerprint
        }
    }

    static func transition(
        _ state: PeerPortShareJournalState,
        to next: PeerPortShareJournalState
    ) -> PeerPortShareJournalState? {
        switch (state, next) {
        case (.pending, .active), (.pending, .cleanupPending),
             (.active, .revoking), (.active, .cleanupPending), (.revoking, .cleanupPending),
             (.revoking, .pending):
            return next
        default:
            return nil
        }
    }

    static func journalPending(
        _ mapping: PeerPortShareMapping,
        store: any PeerPortShareJournalStore
    ) throws -> PeerPortShareJournalEntry {
        var entries = try store.load()
        if let existing = entries.first(where: {
            $0.mapping.idempotencyKey == mapping.idempotencyKey
                && $0.mapping.requesterPeerID == mapping.requesterPeerID
        }) {
            guard existing.mapping == mapping else { throw PeerPortShareTransactionError.idempotencyConflict }
            return existing
        }
        let pending = PeerPortShareJournalEntry(mapping: mapping, state: .pending)
        entries.append(pending)
        try store.save(entries)
        return pending
    }

    static func persistTransition(
        _ next: PeerPortShareJournalState,
        for mapping: PeerPortShareMapping,
        store: any PeerPortShareJournalStore
    ) throws {
        var entries = try store.load()
        guard let index = entries.firstIndex(where: { $0.mapping == mapping }),
              let state = transition(entries[index].state, to: next) else {
            throw PeerPortShareTransactionError.mappingIdentityMismatch
        }
        entries[index].state = state
        try store.save(entries)
    }
}

actor PeerPortSharePortSerialiser {
    private var heldPorts = Set<UInt16>()
    private var waiters: [UInt16: [CheckedContinuation<Void, Never>]] = [:]

    func withLock<T: Sendable>(
        port: UInt16,
        operation: @MainActor @Sendable () async throws -> T
    ) async rethrows -> T {
        await acquire(port)
        do {
            let value = try await operation()
            release(port)
            return value
        } catch {
            release(port)
            throw error
        }
    }

    private func acquire(_ port: UInt16) async {
        guard !heldPorts.contains(port) else {
            await withCheckedContinuation { waiters[port, default: []].append($0) }
            return
        }
        heldPorts.insert(port)
    }

    private func release(_ port: UInt16) {
        if var queue = waiters[port], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[port] = queue.isEmpty ? nil : queue
            next.resume()
        } else {
            heldPorts.remove(port)
        }
    }
}

/// Retries pending share cleanup on a backoff schedule.
///
/// An attempt reads the journal once. A request that arrives while an attempt
/// runs records an entry that attempt never saw, so the request re-arms the
/// loop instead of being dropped.
@MainActor
final class PeerPortShareCleanupRetrier {
    private let delays: [Duration]
    private let attempt: @MainActor () async -> Bool
    private var task: Task<Void, Never>?
    private var requested = false

    init(delays: [Duration], attempt: @escaping @MainActor () async -> Bool) {
        self.delays = delays
        self.attempt = attempt
    }

    func schedule() {
        requested = true
        guard task == nil else { return }
        task = Task { [weak self] in await self?.run() }
    }

    func cancel() {
        task?.cancel()
        task = nil
        requested = false
    }

    private func run() async {
        for delay in delays {
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            requested = false
            if await attempt(), !requested { break }
        }
        guard !Task.isCancelled else { return }
        task = nil
        if requested { schedule() }
    }
}
