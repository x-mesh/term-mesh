import XCTest
import Darwin
#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class PeerPortForwardTests: XCTestCase {
    func testSSHArgumentsUseIsolatedConfigAndLoopbackBind() throws {
        let plan = try PeerPortForwardPlan.make(
            localPort: 3100,
            sshTarget: "test-host",
            remoteLeaseSocket: "/tmp/tpf-aB019C/s"
        )
        XCTAssertEqual(Array(plan.sshArguments.suffix(4)), ["-L", "127.0.0.1:3100:/tmp/tpf-aB019C/s", "--", "test-host"])
        XCTAssertTrue(plan.sshArguments.contains("StrictHostKeyChecking=yes"))
        XCTAssertEqual(Array(plan.sshArguments.prefix(5)), ["-N", "-T", "-F", "/dev/null", "-o"])
        XCTAssertFalse(plan.sshArguments.contains("ClearAllForwardings=yes"))
        XCTAssertFalse(plan.sshArguments.contains(where: { $0.hasPrefix("Include=") }))
        XCTAssertFalse(plan.sshArguments.contains(where: { $0.contains(";" ) || $0.contains("$") }))
    }

    func testUnsafeTargetsAndLeasePathsAreRejected() {
        XCTAssertThrowsError(try PeerPortForwardPlan.make(localPort: 80, sshTarget: "-oProxyCommand=evil", remoteLeaseSocket: "/tmp/a.sock"))
        XCTAssertThrowsError(try PeerPortForwardPlan.make(localPort: 80, sshTarget: "test", remoteLeaseSocket: "relative.sock"))
        XCTAssertThrowsError(try PeerPortForwardPlan.make(localPort: 80, sshTarget: "test", remoteLeaseSocket: "/tmp/../etc/socket"))
        XCTAssertThrowsError(try PeerPortForwardPlan.make(localPort: 80, sshTarget: "test", remoteLeaseSocket: "/tmp/tpf-aB019C/s:22"))
    }

    func testOnlyExplicitHttpSchemesProduceBrowserURLs() throws {
        XCTAssertNil(try PeerPortForwardPlan.browserURL(port: 8080, scheme: nil))
        XCTAssertEqual(try PeerPortForwardPlan.browserURL(port: 8080, scheme: "http")?.absoluteString, "http://127.0.0.1:8080")
        XCTAssertThrowsError(try PeerPortForwardPlan.browserURL(port: 8080, scheme: "ftp"))
    }

    func testTCPIngressLeaseExposesEphemeralIPv4LoopbackPort() throws {
        let endpoint = makeTTYEndpoint(addressFamily: .ipv4, bindAddress: "127.0.0.1")
        let lease = try PeerPortForwardLease(
            endpoint: endpoint,
            ttyName: "/dev/ttys999",
            mode: .ipv4LoopbackTCP,
            revalidateAttachment: { true },
            onStop: { _ in }
        )
        defer { lease.stop() }

        let port = try XCTUnwrap(lease.localPort)
        XCTAssertGreaterThan(port, 0)
        XCTAssertEqual(
            PeerPortForwardPlan.waitForLocalListener(processIdentifier: getpid(), port: port, timeout: 1),
            .ready
        )
        XCTAssertEqual(
            PeerPortForwardPlan.waitForLocalListener(processIdentifier: -1, port: port, timeout: 1),
            .collision
        )

        let clientFD = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(clientFD, 0)
        defer { Darwin.close(clientFD) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: in_addr_t(0x7f000001).bigEndian)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(clientFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(result, 0)
    }

    func testTCPIngressLeaseRejectsUnverifiedOrNonLoopbackTargets() {
        let valid = makeTTYEndpoint(addressFamily: .ipv4, bindAddress: "127.0.0.1")
        XCTAssertTrue(PeerPortForwardLease.isEligibleLoopbackTTYEndpoint(valid))
        XCTAssertFalse(PeerPortForwardLease.isEligibleLoopbackTTYEndpoint(
            makeTTYEndpoint(addressFamily: .ipv6, bindAddress: "::1")
        ))
        XCTAssertFalse(PeerPortForwardLease.isEligibleLoopbackTTYEndpoint(
            makeTTYEndpoint(addressFamily: .ipv4, bindAddress: "0.0.0.0")
        ))
        XCTAssertFalse(PeerPortForwardLease.isEligibleLoopbackTTYEndpoint(
            makeTTYEndpoint(source: .dockerPublished, addressFamily: .ipv4, bindAddress: "127.0.0.1")
        ))
        XCTAssertFalse(PeerPortForwardLease.isEligibleLoopbackTTYEndpoint(
            makeTTYEndpoint(addressFamily: .ipv4, bindAddress: "127.0.0.1", incarnation: "unverified")
        ))
        XCTAssertThrowsError(try PeerPortForwardLease(
            endpoint: makeTTYEndpoint(addressFamily: .ipv4, bindAddress: "0.0.0.0"),
            ttyName: "/dev/ttys999",
            mode: .ipv4LoopbackTCP,
            revalidateAttachment: { true },
            onStop: { _ in }
        ))
    }

    private func makeTTYEndpoint(
        source: PeerPortSource = .ttyListener,
        addressFamily: PeerPortAddressFamily,
        bindAddress: String,
        incarnation: String? = nil
    ) -> PeerPortEndpoint {
        let port: UInt16 = 49152
        let identity = incarnation ?? "pid:\(getpid()):start:fixture:socket:fixture-socket:\(addressFamily.rawValue):\(bindAddress):\(port)"
        return PeerPortEndpoint(
            id: "fixture",
            source: source,
            scope: .surface(workspaceID: UUID(), surfaceID: UUID()),
            addressFamily: addressFamily,
            bindAddress: bindAddress,
            hostPort: port,
            incarnation: identity,
            availability: .available,
            loopbackVerified: false
        )
    }
}
