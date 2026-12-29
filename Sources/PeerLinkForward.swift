import Darwin
import Foundation

/// One `ssh -L` from 127.0.0.1 on this Mac to a port on the pane's host.
final class PeerLinkForward: @unchecked Sendable {
    enum Failure: LocalizedError {
        case ssh(String)
        case notListening(Int)
        case forbidden

        var errorDescription: String? {
            switch self {
            case .ssh(let detail):
                return String(localized: "SSH could not connect: \(detail)")
            case .notListening(let port):
                return String(localized: "Nothing answers on port \(String(port)) there. The server may have stopped.")
            case .forbidden:
                return String(localized: "The SSH server on that machine does not allow port forwarding.")
            }
        }
    }

    let localPort: Int
    private let process: Process
    private let errors: SSHPipeTail

    var isRunning: Bool { process.isRunning }
    var pid: Int32 { process.processIdentifier }

    private init(process: Process, errors: SSHPipeTail, localPort: Int) {
        self.process = process
        self.errors = errors
        self.localPort = localPort
    }

    func stop() {
        guard process.isRunning else { return }
        process.terminate()
    }

    static func arguments(
        target: String, sshPort: Int?, identityFile: String?, remotePort: Int, localPort: Int,
        owner: pid_t = getpid()
    ) throws -> [String] {
        try PeerSSHTunnel.validateSshTarget(target)
        try PeerSSHTunnel.validatePort(remotePort)
        try PeerSSHTunnel.validatePort(localPort)
        var auth: [String] = []
        if let sshPort {
            try PeerSSHTunnel.validatePort(sshPort)
            auth += ["-p", String(sshPort)]
        }
        if let identityFile {
            try PeerSSHTunnel.validateIdentityFile(identityFile)
            auth += ["-i", (identityFile as NSString).expandingTildeInPath]
        }
        return [
            "-T", "-N",
            "-S", "none",
            // Unused, since `-S none` comes first. It names the owning app for
            // `PeerSSHTunnel.sweepStaleTunnels`, which ends the ssh processes
            // a crashed app left behind.
            "-o", "ControlPath=/tmp/tm-peer-ssh-\(owner)-link.sock",
            "-o", "ControlMaster=no",
            "-o", "ControlPersist=no",
            "-o", "LogLevel=INFO",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ConnectTimeout=\(PeerSSHTunnel.sshConnectTimeoutSeconds)",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "-o", "StrictHostKeyChecking=accept-new",
            // The pane is already connected, so a prompt has nowhere to show.
            "-o", "BatchMode=yes",
        ] + auth + [
            // `localhost` on the far side also reaches a server that listens
            // on ::1 only, as Vite does.
            "-L", "127.0.0.1:\(localPort):localhost:\(remotePort)",
            "--", target,
        ]
    }

    /// Start ssh and return once the far server accepts a connection.
    static func start(
        target: String, sshPort: Int?, identityFile: String?, remotePort: Int, localPort: Int
    ) async throws -> PeerLinkForward {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = try arguments(
            target: target, sshPort: sshPort, identityFile: identityFile,
            remotePort: remotePort, localPort: localPort
        )
        let errorPipe = Pipe()
        process.standardError = errorPipe
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let errors = SSHPipeTail()
        errors.attach(errorPipe)
        try process.run()
        let forward = PeerLinkForward(process: process, errors: errors, localPort: localPort)
        do {
            try await forward.waitUntilServing(remotePort: remotePort)
        } catch {
            forward.stop()
            throw error
        }
        return forward
    }

    private func waitUntilServing(remotePort: Int) async throws {
        let deadline = Date().addingTimeInterval(PeerSSHTunnel.forwardSocketDeadlineSeconds)
        while true {
            guard process.isRunning else {
                throw Failure.ssh(errors.snapshot(waitForEOFUpTo: 1, lines: 2))
            }
            switch await Self.offMain({ Self.probe(port: self.localPort) }) {
            case .open: return
            case .closed:
                // ssh accepted and hung up: it could not reach the far port.
                let detail = errors.snapshot(waitForEOFUpTo: 0, lines: 4).lowercased()
                throw detail.contains("prohibited") ? Failure.forbidden : Failure.notListening(remotePort)
            case .refused:
                guard Date() < deadline else {
                    throw Failure.ssh(errors.snapshot(waitForEOFUpTo: 0, lines: 2))
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    enum Probe { case refused, closed, open }

    /// Connect to 127.0.0.1:`port` and see whether the far end hangs up. ssh
    /// accepts before it dials, so a connect alone proves nothing. A server
    /// that waits for a request keeps the connection open.
    static func probe(port: Int, patience: Int32 = 400) -> Probe {
        guard let fd = connectLoopback(port: port, family: AF_INET) else { return .refused }
        defer { close(fd) }
        var state = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&state, 1, patience) > 0 else { return .open }
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, MSG_PEEK) > 0 ? .open : .closed
    }

    /// Name of the program that already serves `port` here on IPv4 or IPv6,
    /// nil when the port is free. A browser tries ::1 first for `localhost`,
    /// so a server on ::1 alone would take the link.
    static func listener(on port: Int) async -> String? {
        await offMain {
            let used = [AF_INET, AF_INET6].contains { family in
                guard let fd = connectLoopback(port: port, family: family) else { return false }
                close(fd)
                return true
            }
            return used ? listenerName(port: port) ?? String(localized: "Another program") : nil
        }
    }

    private static func connectLoopback(port: Int, family: Int32) -> Int32? {
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let result: Int32
        if family == AF_INET {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(UInt16(port).bigEndian)
            address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        } else {
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = in_port_t(UInt16(port).bigEndian)
            address.sin6_addr = in6addr_loopback
            result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
        guard result == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    private static func listenerName(port: Int) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fc"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n").first { $0.hasPrefix("c") }.map { String($0.dropFirst()) }
    }

    private static func offMain<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }
}
