import Foundation
import Darwin
import Dispatch
import Network

enum PeerPortForwardError: Error, Equatable {
    case invalidEndpoint
    case invalidHostProfile
    case invalidLeaseSocket
    case invalidLocalPort
    case socketCreationFailed
}

final class PeerPortForwardLease: @unchecked Sendable {
    static let lifetime: TimeInterval = 30

    enum ListenerMode: Equatable {
        case unixSocket
        case ipv4LoopbackTCP
    }

    let id = UUID()
    let socketPath: String
    let expiresAt: Date
    private(set) var localPort: UInt16?

    private let endpoint: PeerPortEndpoint
    private let ttyName: String
    private let mode: ListenerMode
    private let queue = DispatchQueue(label: "com.termmesh.peer-port-forward.lease")
    private let revalidateAttachment: @Sendable () async -> Bool
    private let onStop: @Sendable (UUID) -> Void
    private let lock = NSLock()
    private var listenerFD: Int32 = -1
    private var listenerSource: DispatchSourceRead?
    private var expirySource: DispatchSourceTimer?
    private var clients: [UUID: PeerPortForwardBridge] = [:]
    private var socketDevice: dev_t = 0
    private var socketInode: ino_t = 0
    private var stopped = false
    private var reached = false

    init(
        endpoint: PeerPortEndpoint,
        ttyName: String,
        mode: ListenerMode = .unixSocket,
        revalidateAttachment: @escaping @Sendable () async -> Bool,
        onStop: @escaping @Sendable (UUID) -> Void
    ) throws {
        if mode == .ipv4LoopbackTCP, !Self.isEligibleLoopbackTTYEndpoint(endpoint) {
            throw PeerPortForwardError.invalidEndpoint
        }
        self.endpoint = endpoint
        self.ttyName = ttyName
        self.mode = mode
        self.revalidateAttachment = revalidateAttachment
        self.onStop = onStop
        self.expiresAt = mode == .unixSocket ? Date().addingTimeInterval(Self.lifetime) : .distantFuture
        self.localPort = nil
        self.socketPath = mode == .unixSocket ? try Self.makeSocketPath() : ""
        do {
            switch mode {
            case .unixSocket:
                try bindSocket()
            case .ipv4LoopbackTCP:
                localPort = try bindLoopbackTCPSocket()
            }
        } catch {
            if mode == .unixSocket {
                rmdir(URL(fileURLWithPath: socketPath).deletingLastPathComponent().path)
            }
            throw error
        }
        startAccepting()
        if mode == .unixSocket { startExpiry() }
    }

    func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        let fd = listenerFD
        listenerFD = -1
        let source = listenerSource
        listenerSource = nil
        let timer = expirySource
        expirySource = nil
        let active = Array(clients.values)
        clients.removeAll()
        lock.unlock()

        source?.cancel()
        timer?.cancel()
        if fd >= 0 { Darwin.close(fd) }
        active.forEach { $0.cancel() }
        if mode == .unixSocket { unlinkSocketIfOwned() }
        onStop(id)
    }

    var readinessReached: Bool {
        lock.lock()
        defer { lock.unlock() }
        return reached && !stopped && Date() < expiresAt
    }

    private func markReached() {
        lock.lock()
        if !stopped, Date() < expiresAt { reached = true }
        lock.unlock()
    }

    deinit {
        stop()
    }

    private static func makeSocketPath() throws -> String {
        var template = Array("/tmp/tpf-XXXXXX\0".utf8).map { CChar(bitPattern: $0) }
        guard let directory = template.withUnsafeMutableBufferPointer({ buffer in
            mkdtemp(buffer.baseAddress)
        }) else {
            throw PeerPortForwardError.socketCreationFailed
        }
        let path = String(cString: directory) + "/s"
        guard path.utf8.count < MemoryLayout<sockaddr_un>.size - MemoryLayout<sa_family_t>.size else {
            rmdir(String(cString: directory))
            throw PeerPortForwardError.invalidLeaseSocket
        }
        return path
    }

    private func bindSocket() throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PeerPortForwardError.socketCreationFailed }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            Darwin.close(fd)
            throw PeerPortForwardError.socketCreationFailed
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let sunPathSize = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < sunPathSize else {
            Darwin.close(fd)
            throw PeerPortForwardError.invalidLeaseSocket
        }
        withUnsafeMutablePointer(to: &address.sun_path) { tuple in
            tuple.withMemoryRebound(to: CChar.self, capacity: sunPathSize) { chars in
                for (index, byte) in pathBytes.enumerated() { chars[index] = CChar(bitPattern: byte) }
                chars[pathBytes.count] = 0
            }
        }
        #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(socketPath, mode_t(S_IRUSR | S_IWUSR)) == 0,
              listen(fd, 16) == 0 else {
            Darwin.close(fd)
            unlink(socketPath)
            throw PeerPortForwardError.socketCreationFailed
        }
        var info = stat()
        guard lstat(socketPath, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFSOCK else {
            Darwin.close(fd)
            unlink(socketPath)
            throw PeerPortForwardError.socketCreationFailed
        }
        lock.lock()
        listenerFD = fd
        socketDevice = info.st_dev
        socketInode = info.st_ino
        lock.unlock()
    }

    private func bindLoopbackTCPSocket() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PeerPortForwardError.socketCreationFailed }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            Darwin.close(fd)
            throw PeerPortForwardError.socketCreationFailed
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: in_addr_t(0x7f000001).bigEndian)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw PeerPortForwardError.socketCreationFailed
        }
        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        let port = UInt16(bigEndian: assigned.sin_port)
        guard result == 0, port > 0,
              UInt32(bigEndian: assigned.sin_addr.s_addr) == 0x7f000001 else {
            Darwin.close(fd)
            throw PeerPortForwardError.socketCreationFailed
        }
        lock.lock()
        listenerFD = fd
        lock.unlock()
        return port
    }

    private func startAccepting() {
        lock.lock()
        let fd = listenerFD
        lock.unlock()
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPendingConnections() }
        source.setCancelHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let fd = self.listenerFD
            self.listenerFD = -1
            self.lock.unlock()
            if fd >= 0 { Darwin.close(fd) }
        }
        lock.lock()
        listenerSource = source
        lock.unlock()
        source.resume()
    }

    private func startExpiry() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.lifetime)
        timer.setEventHandler { [weak self] in self?.stop() }
        lock.lock()
        expirySource = timer
        lock.unlock()
        timer.resume()
    }

    private func acceptPendingConnections() {
        while true {
            lock.lock()
            let fd = listenerFD
            let isStopped = stopped
            lock.unlock()
            guard fd >= 0, !isStopped else { return }
            let clientFD = accept(fd, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                return
            }
            var noSignal: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            guard isAllowedClient(clientFD) else {
                Darwin.close(clientFD)
                continue
            }
            lock.lock()
            let atCapacity = clients.count >= 16
            lock.unlock()
            if atCapacity {
                Darwin.close(clientFD)
                continue
            }
            let bridgeID = UUID()
            let bridge = PeerPortForwardBridge(fileDescriptor: clientFD, queue: queue) { [weak self] in
                self?.removeClient(bridgeID)
            }
            lock.lock()
            guard !stopped else {
                lock.unlock()
                bridge.cancel()
                return
            }
            clients[bridgeID] = bridge
            lock.unlock()
            Task.detached { [weak self, weak bridge] in
                guard let self, let bridge,
                      await self.revalidateAttachment(),
                      Date() < self.expiresAt,
                      Self.listenerMatches(self.endpoint, ttyName: self.ttyName),
                      let connection = Self.makeConnection(to: self.endpoint.hostPort) else {
                    bridge?.cancel()
                    return
                }
                bridge.start(
                    connection,
                    revalidate: {
                        guard await self.revalidateAttachment() else { return false }
                        return Date() < self.expiresAt
                            && Self.listenerMatches(self.endpoint, ttyName: self.ttyName)
                    },
                    onReady: { self.markReached() }
                )
            }
        }
    }

    private func removeClient(_ id: UUID) {
        lock.lock()
        clients.removeValue(forKey: id)
        lock.unlock()
    }

    private func isAllowedClient(_ fd: Int32) -> Bool {
        switch mode {
        case .unixSocket:
            var peerUID = uid_t.max
            var peerGID = gid_t.max
            return getpeereid(fd, &peerUID, &peerGID) == 0 && peerUID == geteuid()
        case .ipv4LoopbackTCP:
            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getpeername(fd, $0, &length)
                }
            }
            return result == 0
                && address.sin_family == sa_family_t(AF_INET)
                && UInt32(bigEndian: address.sin_addr.s_addr) == 0x7f000001
        }
    }

    private func unlinkSocketIfOwned() {
        var info = stat()
        guard lstat(socketPath, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFSOCK,
              info.st_dev == socketDevice,
              info.st_ino == socketInode else { return }
        unlink(socketPath)
        rmdir(URL(fileURLWithPath: socketPath).deletingLastPathComponent().path)
    }

    private static func makeConnection(to port: UInt16) -> NWConnection? {
        guard port > 0, let nwPort = NWEndpoint.Port(rawValue: port),
              let address = IPv4Address("127.0.0.1") else { return nil }
        return NWConnection(to: .hostPort(host: .ipv4(address), port: nwPort), using: .tcp)
    }

    static func listenerMatches(_ endpoint: PeerPortEndpoint, ttyName: String) -> Bool {
        guard endpoint.source == .ttyListener,
              endpoint.addressFamily == .ipv4,
              endpoint.bindAddress == "127.0.0.1",
              endpoint.hostPort > 0,
              endpoint.availability == .available,
              let expected = ListenerIdentity(endpoint.incarnation, port: endpoint.hostPort) else { return false }
        let deadline = DispatchTime.now() + 2
        guard let tty = PeerPortInventoryScanner.run("/bin/ps", ["-p", String(expected.pid), "-o", "tty="], limit: 256, deadline: deadline),
              URL(fileURLWithPath: String(decoding: tty, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)).lastPathComponent
                    == URL(fileURLWithPath: ttyName).lastPathComponent,
              let start = PeerPortInventoryScanner.run("/bin/ps", ["-p", String(expected.pid), "-o", "lstart="], limit: 256, deadline: deadline),
              String(decoding: start, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == expected.processStart,
              let output = PeerPortInventoryScanner.run("/usr/sbin/lsof", ["-nP", "-a", "-p", String(expected.pid), "-iTCP", "-sTCP:LISTEN", "-Fpnfi"], limit: 64 * 1024, deadline: deadline, allowPartialLsof: true),
              let text = String(data: output, encoding: .utf8),
              case .complete(let listeners) = PeerPortInventory.parseLsof(text) else { return false }
        return listeners.contains {
            $0.pid == expected.pid
                && $0.socketIdentity == expected.socketIdentity
                && $0.addressFamily == .ipv4
                && $0.bindAddress == "127.0.0.1"
                && $0.hostPort == endpoint.hostPort
        }
    }

    static func isEligibleLoopbackTTYEndpoint(_ endpoint: PeerPortEndpoint) -> Bool {
        guard endpoint.source == .ttyListener,
              case .surface = endpoint.scope,
              endpoint.addressFamily == .ipv4,
              endpoint.bindAddress == "127.0.0.1",
              endpoint.hostPort > 0,
              endpoint.availability == .available,
              ListenerIdentity(endpoint.incarnation, port: endpoint.hostPort) != nil else { return false }
        return true
    }

    private struct ListenerIdentity {
        let pid: Int32
        let processStart: String
        let socketIdentity: String

        init?(_ value: String, port: UInt16) {
            guard value.hasPrefix("pid:"),
                  let startRange = value.range(of: ":start:"),
                  let socketRange = value.range(of: ":socket:", range: startRange.upperBound..<value.endIndex),
                  let pid = Int32(value[value.index(value.startIndex, offsetBy: 4)..<startRange.lowerBound]),
                  pid > 1 else { return nil }
            let processStart = String(value[startRange.upperBound..<socketRange.lowerBound])
            let socketTail = String(value[socketRange.upperBound...])
            let suffix = ":ipv4:127.0.0.1:\(port)"
            guard socketTail.hasSuffix(suffix) else { return nil }
            let socketIdentity = String(socketTail.dropLast(suffix.count))
            guard !processStart.isEmpty, !socketIdentity.isEmpty else { return nil }
            self.pid = pid
            self.processStart = processStart
            self.socketIdentity = socketIdentity
        }
    }


}

private final class PeerPortForwardBridge: @unchecked Sendable {
    private var fd: Int32
    private var ioFD: Int32 = -1
    private let queue: DispatchQueue
    private let onClose: @Sendable () -> Void
    private let lock = NSLock()
    private var io: DispatchIO?
    private var connection: NWConnection?
    private var connectionDeadline: DispatchSourceTimer?
    private var closed = false
    private var unixEOF = false
    private var unixFinalSent = false
    private var networkEOF = false

    init(fileDescriptor: Int32, queue: DispatchQueue, onClose: @escaping @Sendable () -> Void) {
        self.fd = fileDescriptor
        self.queue = queue
        self.onClose = onClose
    }

    func start(
        _ connection: NWConnection,
        revalidate: @escaping @Sendable () async -> Bool,
        onReady: @escaping @Sendable () -> Void
    ) {
        lock.lock()
        guard !closed else { lock.unlock(); connection.cancel(); return }
        self.connection = connection
        lock.unlock()
        let deadline = DispatchSource.makeTimerSource(queue: queue)
        deadline.schedule(deadline: .now() + 10)
        deadline.setEventHandler { [weak self] in self?.finish() }
        lock.lock()
        guard !closed else { lock.unlock(); deadline.cancel(); connection.cancel(); return }
        connectionDeadline = deadline
        lock.unlock()
        deadline.resume()
        lock.lock()
        guard !closed, fd >= 0 else {
            lock.unlock()
            connection.cancel()
            return
        }
        let channelFD = fd
        fd = -1
        ioFD = channelFD
        lock.unlock()
        let channel = DispatchIO(type: .stream, fileDescriptor: channelFD, queue: queue) { [weak self] _ in
            self?.finish()
        }
        channel.setLimit(lowWater: 1)
        lock.lock()
        guard !closed else { lock.unlock(); channel.close(flags: .stop); connection.cancel(); return }
        io = channel
        lock.unlock()
        connection.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                Task.detached { [weak self] in
                    guard await revalidate() else { self?.finish(); return }
                    onReady()
                    self?.clearConnectionDeadline()
                    self?.readUnix(channel, connection: connection)
                    self?.readNetwork(channel, connection: connection)
                }
            } else if case .failed = state {
                self?.finish()
            } else if case .cancelled = state {
                self?.finish()
            }
        }
        connection.start(queue: queue)
    }

    func cancel() { finish() }

    private func readUnix(_ channel: DispatchIO, connection: NWConnection) {
        let readLimit = 64 * 1024
        var bytesRead = 0
        channel.read(offset: 0, length: readLimit, queue: queue) { [weak self] done, data, error in
            guard let self else { return }
            if error != 0 {
                self.finish()
                return
            }
            let chunk = data.map { Data($0) } ?? Data()
            bytesRead += chunk.count
            guard !chunk.isEmpty || done else { return }
            let reachedEOF = done && bytesRead < readLimit
            if reachedEOF {
                self.lock.lock()
                self.unixEOF = true
                self.lock.unlock()
            }
            connection.send(
                content: chunk.isEmpty ? nil : chunk,
                contentContext: reachedEOF ? .finalMessage : .defaultMessage,
                isComplete: reachedEOF,
                completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    if error != nil {
                        self.finish()
                    } else if !done {
                        return
                    } else if !reachedEOF {
                        self.readUnix(channel, connection: connection)
                    } else {
                        self.lock.lock()
                        self.unixFinalSent = true
                        let shouldFinish = self.networkEOF
                        self.lock.unlock()
                        if shouldFinish { self.finish() }
                    }
                }
            )
        }
    }

    private func readNetwork(_ channel: DispatchIO, connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                let dispatchData = data.withUnsafeBytes { DispatchData(bytes: $0) }
                channel.write(offset: 0, data: dispatchData, queue: self.queue) { [weak self] done, remaining, writeError in
                    guard let self else { return }
                    if writeError != 0 {
                        self.finish()
                    } else if done {
                        guard remaining?.isEmpty != false else { self.finish(); return }
                        if error != nil {
                            self.finish()
                        } else if complete {
                            self.halfCloseUnixWriteSide()
                        } else {
                            self.readNetwork(channel, connection: connection)
                        }
                    }
                }
            } else if error != nil {
                self.finish()
            } else if complete {
                self.halfCloseUnixWriteSide()
            } else {
                self.readNetwork(channel, connection: connection)
            }
        }
    }

    private func halfCloseUnixWriteSide() {
        lock.lock()
        guard !closed, !networkEOF, ioFD >= 0 else { lock.unlock(); return }
        networkEOF = true
        let shouldFinish = unixEOF && unixFinalSent
        let result = shutdown(ioFD, SHUT_WR)
        let shutdownError = errno
        lock.unlock()
        if result != 0 && shutdownError != ENOTCONN { finish() }
        else if shouldFinish { finish() }
    }

    private func finish() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        let channel = io
        io = nil
        let fd = self.fd
        self.fd = -1
        ioFD = -1
        let connection = self.connection
        self.connection = nil
        let deadline = connectionDeadline
        connectionDeadline = nil
        lock.unlock()
        deadline?.cancel()
        channel?.close(flags: .stop)
        if channel == nil, fd >= 0 { Darwin.close(fd) }
        connection?.cancel()
        onClose()
    }

    private func clearConnectionDeadline() {
        lock.lock()
        let deadline = connectionDeadline
        connectionDeadline = nil
        lock.unlock()
        deadline?.cancel()
    }
}

struct PeerPortForwardPlan: Equatable {
    let localPort: UInt16
    let sshArguments: [String]

    static func make(
        localPort: UInt16,
        sshTarget: String,
        remoteLeaseSocket: String
    ) throws -> PeerPortForwardPlan {
        guard localPort > 0 else { throw PeerPortForwardError.invalidLocalPort }
        guard isSafeSSHHostToken(sshTarget) else { throw PeerPortForwardError.invalidHostProfile }
        let components = remoteLeaseSocket.split(separator: "/", omittingEmptySubsequences: false)
        let path = components.dropFirst(components.dropFirst().first == "private" ? 2 : 1)
        guard components.first?.isEmpty == true, path.count == 3,
              path.first == "tmp", path.last == "s",
              let leaseDirectory = path.dropFirst().first,
              leaseDirectory.hasPrefix("tpf-"),
              leaseDirectory.utf8.count == 10,
              leaseDirectory.dropFirst(4).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            throw PeerPortForwardError.invalidLeaseSocket
        }
        let forward = "127.0.0.1:\(localPort):\(remoteLeaseSocket)"
        return PeerPortForwardPlan(
            localPort: localPort,
            sshArguments: [
                "-N", "-T",
                "-F", "/dev/null",
                "-o", "ExitOnForwardFailure=yes",
                "-o", "StrictHostKeyChecking=yes",
                "-o", "BatchMode=yes",
                "-o", "ConnectTimeout=5",
                "-o", "ControlMaster=no",
                "-o", "ControlPath=none",
                "-L", forward,
                "--", sshTarget
            ]
        )
    }

    static func browserURL(port: UInt16, scheme: String?) throws -> URL? {
        guard port > 0 else { throw PeerPortForwardError.invalidEndpoint }
        guard let scheme else { return nil }
        guard scheme == "http" || scheme == "https" else { throw PeerPortForwardError.invalidEndpoint }
        var components = URLComponents()
        components.scheme = scheme
        components.host = "127.0.0.1"
        components.port = Int(port)
        guard let url = components.url else { throw PeerPortForwardError.invalidEndpoint }
        return url
    }

    static func availableLocalPort() -> UInt16? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: in_addr_t(0x7f000001).bigEndian)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return nil }
        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard result == 0 else { return nil }
        let port = UInt16(bigEndian: assigned.sin_port)
        return port > 0 ? port : nil
    }

    enum LocalListenerState: Sendable, Equatable {
        case ready
        case collision
        case timeout
    }

    static func waitForLocalListener(
        processIdentifier: Int32,
        port: UInt16,
        timeout: TimeInterval = 5
    ) -> LocalListenerState {
        let deadline = DispatchTime.now() + timeout
        while DispatchTime.now() < deadline {
            if let output = PeerPortInventoryScanner.run(
                "/usr/sbin/lsof", ["-nP", "-iTCP@127.0.0.1:\(port)", "-sTCP:LISTEN", "-Fp"],
                limit: 16 * 1024, deadline: deadline, allowPartialLsof: true
            ) {
                let owners = String(decoding: output, as: UTF8.self)
                    .split(whereSeparator: \.isNewline)
                    .compactMap { line -> Int32? in
                        guard line.first == "p" else { return nil }
                        return Int32(line.dropFirst())
                    }
                if Set(owners) == [processIdentifier] { return .ready }
                if !owners.isEmpty { return .collision }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return .timeout
    }

    private static func isSafeSSHHostToken(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 255 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._@-:").contains(scalar)
        } && !value.hasPrefix("-")
    }
}
