import Foundation
import Darwin
import CryptoKit

enum PeerPortSource: String, Codable, Sendable {
    case ttyListener
    case dockerPublished
}

enum PeerPortScope: Hashable, Codable, Sendable {
    case surface(workspaceID: UUID, surfaceID: UUID)
    case hostDocker
}

enum PeerPortAddressFamily: String, Codable, Sendable {
    case ipv4
    case ipv6
    case unknown
}

enum PeerPortAvailability: String, Codable, Sendable {
    case available
    case stale
    case unavailable
}

struct PeerPortEndpoint: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let source: PeerPortSource
    let scope: PeerPortScope
    let addressFamily: PeerPortAddressFamily
    let bindAddress: String
    let hostPort: UInt16
    let incarnation: String
    let availability: PeerPortAvailability
    let loopbackVerified: Bool

    var isActionable: Bool {
        guard source == .ttyListener,
              availability == .available, hostPort > 0, !incarnation.isEmpty else { return false }
        return bindAddress == "127.0.0.1" || (bindAddress == "0.0.0.0" && loopbackVerified)
    }
}

struct PeerPortListenerIdentity: Hashable, Sendable {
    let pid: Int32
    let processStart: String
    let socketIdentity: String

    var stableValue: String { "pid:\(pid):\(processStart):socket:\(socketIdentity)" }
}

struct PeerPortListenerCandidate: Equatable, Sendable {
    let pid: Int32
    let fileDescriptor: String
    let socketIdentity: String
    let addressFamily: PeerPortAddressFamily
    let bindAddress: String
    let hostPort: UInt16
}

struct PeerPortInventory {
    static let sourceLimit = 256

    enum ParseResult: Equatable {
        case complete([PeerPortListenerCandidate])
        case incomplete
    }

    static func parseLsof(
        _ output: String,
        limit: Int = sourceLimit,
        lookupSocketIdentity: ((Int32, Int32) -> String?)? = nil
    ) -> ParseResult {
        guard output.utf8.count <= 256 * 1024 else { return .incomplete }
        var records: [(pid: Int32, fd: String?, identity: String?, name: String?)] = []
        var pid: Int32?
        var fd: String?
        var identity: String?
        var name: String?

        func flush() {
            if let pid, let name { records.append((pid, fd, identity, name)) }
            fd = nil
            identity = nil
            name = nil
        }

        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let marker = line.first else { continue }
            let value = String(line.dropFirst())
            switch marker {
            case "p":
                flush()
                guard let parsed = Int32(value), parsed > 1 else { return .incomplete }
                pid = parsed
            case "f":
                flush()
                fd = value
            case "i": identity = value
            case "n": name = value
            default: continue
            }
        }
        flush()
        guard records.count <= limit else { return .incomplete }
        if !output.isEmpty, records.isEmpty { return .incomplete }

        let parsed = records.compactMap { record -> PeerPortListenerCandidate? in
            guard let name = record.name, let (bind, port) = parseSocketName(name),
                  let fd = record.fd, let descriptor = Int32(fd), descriptor >= 0,
                  let identity = record.identity ?? (lookupSocketIdentity ?? socketIdentity)(record.pid, descriptor),
                  !identity.isEmpty else { return nil }
            let family: PeerPortAddressFamily
            if bind.contains(":") { family = .ipv6 }
            else if bind == "*" { family = .unknown }
            else if IPv4Address.isValid(bind) { family = .ipv4 }
            else { family = .unknown }
            return PeerPortListenerCandidate(
                pid: record.pid,
                fileDescriptor: fd,
                socketIdentity: identity,
                addressFamily: family,
                bindAddress: bind,
                hostPort: port
            )
        }
        if !records.isEmpty, parsed.count != records.count { return .incomplete }
        return .complete(parsed)
    }

    private static let socketIdentityKey = SymmetricKey(size: .bits256)

    private static func socketIdentity(pid: Int32, descriptor: Int32) -> String? {
        var info = socket_fdinfo()
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        guard proc_pidfdinfo(pid, descriptor, PROC_PIDFDSOCKETINFO, &info, size) == size,
              info.psi.soi_protocol == IPPROTO_TCP,
              info.psi.soi_so != 0 else { return nil }
        let handle = "\(info.psi.soi_so):\(info.psi.soi_pcb)"
        return HMAC<SHA256>.authenticationCode(for: Data(handle.utf8), using: socketIdentityKey)
            .map { String(format: "%02x", $0) }.joined()
    }

    static func parseSocketName(_ name: String) -> (String, UInt16)? {
        let local = name.components(separatedBy: "->").first ?? name
        if local.hasPrefix("*") {
            guard let port = UInt16(local.dropFirst().trimmingCharacters(in: CharacterSet(charactersIn: ":"))), port > 0 else { return nil }
            return ("*", port)
        }
        if local.hasPrefix("[") {
            guard let close = local.firstIndex(of: "]"), local.index(after: close) < local.endIndex,
                  local[local.index(after: close)] == ":",
                  let port = UInt16(local[local.index(close, offsetBy: 2)...]), port > 0 else { return nil }
            return (String(local[local.index(after: local.startIndex)..<close]), port)
        }
        guard let colon = local.lastIndex(of: ":"),
              let port = UInt16(local[local.index(after: colon)...]), port > 0 else { return nil }
        return (String(local[..<colon]), port)
    }

    static func parseDockerInspect(_ data: Data) -> [PeerPortEndpoint]? {
        guard data.count <= 128 * 1024,
              let containers = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              containers.count == 1,
              let container = containers.first,
              let containerID = container["Id"] as? String,
              containerID.count == 64,
              containerID.allSatisfy(\.isHexDigit) else { return nil }

        let networkSettings = container["NetworkSettings"] as? [String: Any]
        guard let ports = networkSettings?["Ports"] as? [String: Any] else { return [] }
        let containerDigest = SHA256.hash(data: Data(containerID.lowercased().utf8))
            .map { String(format: "%02x", $0) }.joined()
        var result: [PeerPortEndpoint] = []

        for (containerPort, value) in ports {
            guard containerPort.hasSuffix("/tcp") else { continue }
            guard let portText = containerPort.split(separator: "/", omittingEmptySubsequences: false).first,
                  let servicePort = UInt16(portText), servicePort > 0 else { return nil }
            if value is NSNull { continue }
            guard let bindings = value as? [[String: Any]] else { return nil }
            for binding in bindings {
                guard let hostIP = binding["HostIp"] as? String,
                      let hostPortText = binding["HostPort"] as? String,
                      let hostPort = UInt16(hostPortText), hostPort > 0,
                      let family = addressFamily(of: hostIP) else { return nil }
                let incarnation = "docker:\(containerDigest):\(servicePort)/tcp:\(hostIP):\(hostPort)"
                let digest = SHA256.hash(data: Data(incarnation.utf8))
                let endpointID = Data(digest.prefix(16)).map { String(format: "%02x", $0) }.joined()
                result.append(PeerPortEndpoint(
                    id: endpointID,
                    source: .dockerPublished,
                    scope: .hostDocker,
                    addressFamily: family,
                    bindAddress: hostIP,
                    hostPort: hostPort,
                    incarnation: incarnation,
                    availability: .available,
                    loopbackVerified: false
                ))
                guard result.count <= sourceLimit else { return nil }
            }
        }
        return result
    }

    private static func addressFamily(of address: String) -> PeerPortAddressFamily? {
        var ipv4 = in_addr()
        if address.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 { return .ipv4 }
        var ipv6 = in6_addr()
        if address.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 { return .ipv6 }
        return nil
    }
}

struct PeerPortScanResult: Sendable {
    let availability: PeerPortAvailability
    let endpoints: [PeerPortEndpoint]
    let scannedSources: Set<PeerPortSource>
    let failedSources: Set<PeerPortSource>
}

final class PeerPortInventoryScanner: @unchecked Sendable {
    static let shared = PeerPortInventoryScanner()

    private let queue = DispatchQueue(label: "com.termmesh.peer-port-inventory", qos: .utility)
    private let lock = NSLock()
    private var pendingSurfaces: [String: [@MainActor @Sendable (PeerPortScanResult) -> Void]] = [:]

    func scan(
        workspaceID: UUID,
        surfaceID: UUID,
        ttyName: String,
        includeDocker: Bool = true,
        completion: @escaping @MainActor @Sendable (PeerPortScanResult) -> Void
    ) {
        let key = "\(workspaceID.uuidString):\(surfaceID.uuidString):\(includeDocker)"
        lock.lock()
        if var completions = pendingSurfaces[key] {
            if completions.count < PeerPortInventory.sourceLimit {
                completions.append(completion)
                pendingSurfaces[key] = completions
                lock.unlock()
                return
            }
            lock.unlock()
            Task { @MainActor in
                completion(PeerPortScanResult(
                    availability: .unavailable,
                    endpoints: [],
                    scannedSources: includeDocker ? [.ttyListener, .dockerPublished] : [.ttyListener],
                    failedSources: includeDocker ? [.ttyListener, .dockerPublished] : [.ttyListener]
                ))
            }
            return
        }
        guard pendingSurfaces.count < PeerPortInventory.sourceLimit else {
            lock.unlock()
            Task { @MainActor in
                completion(PeerPortScanResult(
                    availability: .unavailable,
                    endpoints: [],
                    scannedSources: includeDocker ? [.ttyListener, .dockerPublished] : [.ttyListener],
                    failedSources: includeDocker ? [.ttyListener, .dockerPublished] : [.ttyListener]
                ))
            }
            return
        }
        pendingSurfaces[key] = [completion]
        lock.unlock()
        queue.async { [self] in
            let deadline = DispatchTime.now() + 5
            let ttyRows = Self.ttyEndpoints(
                workspaceID: workspaceID,
                surfaceID: surfaceID,
                ttyName: ttyName,
                deadline: deadline
            )
            let docker = includeDocker ? Self.dockerPublishedPorts(deadline: deadline) : nil
            let scannedSources: Set<PeerPortSource> = includeDocker ? [.ttyListener, .dockerPublished] : [.ttyListener]
            let successfulSources: Set<PeerPortSource> = Set([
                ttyRows == nil ? nil : PeerPortSource.ttyListener,
                includeDocker && docker != nil ? PeerPortSource.dockerPublished : nil
            ].compactMap { $0 })
            let failedSources = scannedSources.subtracting(successfulSources)
            let endpoints = ((ttyRows ?? []) + (docker ?? [])).sorted { $0.id < $1.id }
            let availability: PeerPortAvailability = successfulSources.isEmpty ? .unavailable : .available
            let result = PeerPortScanResult(
                availability: availability,
                endpoints: endpoints,
                scannedSources: scannedSources,
                failedSources: failedSources
            )
            lock.lock()
            let completions = pendingSurfaces.removeValue(forKey: key) ?? []
            lock.unlock()
            Task { @MainActor in
                completions.forEach { $0(result) }
            }
        }
    }

    private static func ttyEndpoints(
        workspaceID: UUID,
        surfaceID: UUID,
        ttyName: String,
        deadline: DispatchTime
    ) -> [PeerPortEndpoint]? {
        guard validTTYName(ttyName),
              let pids = processIDs(ttyName, deadline: deadline),
              let listeners = listeners(pids: pids, deadline: deadline),
              let starts = processStarts(pids: pids, deadline: deadline) else { return nil }
        return listeners.map { row in
            PeerPortEndpoint(
                id: endpointID(for: "tty:\(row.pid):\(starts[row.pid] ?? "unknown"):socket:\(row.socketIdentity):\(row.addressFamily.rawValue):\(row.bindAddress):\(row.hostPort)"), source: .ttyListener,
                scope: .surface(workspaceID: workspaceID, surfaceID: surfaceID),
                addressFamily: row.addressFamily, bindAddress: row.bindAddress,
                hostPort: row.hostPort,
                incarnation: "pid:\(row.pid):start:\(starts[row.pid] ?? "unknown"):socket:\(row.socketIdentity):\(row.addressFamily.rawValue):\(row.bindAddress):\(row.hostPort)",
                availability: .available, loopbackVerified: false
            )
        }
    }

    private static func endpointID(for incarnation: String) -> String {
        let digest = SHA256.hash(data: Data(incarnation.utf8))
        return Data(digest.prefix(16)).map { String(format: "%02x", $0) }.joined()
    }

    private static func validTTYName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count < 128 && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "/" || $0 == ".") }
    }

    private static func processIDs(_ tty: String, deadline: DispatchTime) -> [Int32]? {
        guard let data = run("/bin/ps", ["-t", tty, "-o", "pid="], limit: 128 * 1024, deadline: deadline),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let values = text.split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
        guard values.count <= PeerPortInventory.sourceLimit else { return nil }
        return Array(Set(values.filter { $0 > 1 })).sorted()
    }

    private static func listeners(pids: [Int32], deadline: DispatchTime) -> [PeerPortListenerCandidate]? {
        guard !pids.isEmpty else { return [] }
        let csv = pids.map(String.init).joined(separator: ",")
        guard let data = run("/usr/sbin/lsof", ["-nP", "-a", "-p", csv, "-iTCP", "-sTCP:LISTEN", "-Fpnfi"], limit: 256 * 1024, deadline: deadline, allowPartialLsof: true),
              let text = String(data: data, encoding: .utf8),
              case let .complete(rows) = PeerPortInventory.parseLsof(text) else { return nil }
        return rows
    }

    private static func processStarts(pids: [Int32], deadline: DispatchTime) -> [Int32: String]? {
        guard !pids.isEmpty else { return [:] }
        let csv = pids.map(String.init).joined(separator: ",")
        guard let data = run("/bin/ps", ["-p", csv, "-o", "pid=,lstart="], limit: 128 * 1024, deadline: deadline),
              let text = String(data: data, encoding: .utf8) else { return nil }
        var result: [Int32: String] = [:]
        for line in text.split(separator: "\n") {
            let columns = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard columns.count == 2, let pid = Int32(columns[0]) else { return nil }
            result[pid] = columns[1].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result.count == pids.count ? result : nil
    }

    private static func dockerPublishedPorts(deadline: DispatchTime) -> [PeerPortEndpoint]? {
        let socket = "/var/run/docker.sock"
        var info = stat()
        guard stat(socket, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK else { return [] }
        let docker = [
            "/usr/local/bin/docker",
            "/opt/homebrew/bin/docker",
            "/Applications/Docker.app/Contents/Resources/bin/docker"
        ].first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        guard let docker else { return nil }
        guard let data = run(docker, ["--host", "unix://\(socket)", "ps", "--no-trunc", "--format", "{{.ID}}"], limit: 128 * 1024, deadline: deadline),
              let idsText = String(data: data, encoding: .utf8) else { return nil }
        let ids = idsText.split(whereSeparator: \.isNewline).map(String.init)
        guard ids.count <= PeerPortInventory.sourceLimit else { return nil }
        var result: [PeerPortEndpoint] = []
        for id in ids {
            guard id.count == 64, id.allSatisfy(\.isHexDigit),
                  let inspect = run(docker, ["--host", "unix://\(socket)", "inspect", id], limit: 128 * 1024, deadline: deadline),
                  let endpoints = PeerPortInventory.parseDockerInspect(inspect) else { return nil }
            result.append(contentsOf: endpoints)
            guard result.count <= PeerPortInventory.sourceLimit else { return nil }
        }
        return result
    }

    static func run(_ executable: String, _ arguments: [String], limit: Int, deadline: DispatchTime, allowPartialLsof: Bool = false) -> Data? {
        let process = Process()
        let pipe = Pipe()
        let errorPipe = Pipe()
        let outputLock = NSLock()
        var output = Data()
        var errorOutput = Data()
        var overflow = false
        var errorOverflow = false
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory()]
        process.standardOutput = pipe
        process.standardError = errorPipe
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; return }
            outputLock.lock()
            if output.count + chunk.count > limit { overflow = true }
            else { output.append(chunk) }
            outputLock.unlock()
            if overflow { _ = kill(process.processIdentifier, SIGKILL) }
        }
        errorPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; return }
            outputLock.lock()
            if errorOutput.count + chunk.count > 64 * 1024 { errorOverflow = true }
            else { errorOutput.append(chunk) }
            outputLock.unlock()
            if errorOverflow { _ = kill(process.processIdentifier, SIGKILL) }
        }
        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            return nil
        }
        while process.isRunning && DispatchTime.now() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        let timedOut = process.isRunning
        if timedOut { _ = kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        errorPipe.fileHandleForReading.readabilityHandler = nil
        outputLock.lock(); defer { outputLock.unlock() }
        let partialLsofResult = allowPartialLsof && process.terminationStatus == 1 && errorOutput.isEmpty
        guard !timedOut, !overflow, !errorOverflow, process.terminationStatus == 0 || partialLsofResult else { return nil }
        return output
    }
}

private enum IPv4Address {
    static func isValid(_ address: String) -> Bool {
        let octets = address.split(separator: ".")
        return octets.count == 4 && octets.allSatisfy { part in
            guard let value = UInt8(part) else { return false }
            return String(value) == part
        }
    }
}
