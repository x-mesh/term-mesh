import XCTest
#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class PeerPortInventoryTests: XCTestCase {
    func testMacOSLsofOutputKeepsEveryDescriptorForOneProcess() throws {
        let output = "p12\nf3\nn127.0.0.1:56127\nf4\nn127.0.0.1:56128\n"
        let result = PeerPortInventory.parseLsof(output) { pid, descriptor in
            "socket-\(pid)-\(descriptor)"
        }
        guard case let .complete(rows) = result else {
            return XCTFail("expected both listener records")
        }
        XCTAssertEqual(rows.map(\.hostPort), [56127, 56128])
        XCTAssertEqual(rows.map(\.socketIdentity), ["socket-12-3", "socket-12-4"])
    }

    func testSocketNameParsesIPv4WildcardIPv6AndRejectsInvalidPorts() {
        XCTAssertEqual(PeerPortInventory.parseSocketName("127.0.0.1:3000")?.1, 3000)
        XCTAssertEqual(PeerPortInventory.parseSocketName("*:443")?.0, "*")
        XCTAssertEqual(PeerPortInventory.parseSocketName("[::1]:8080")?.0, "::1")
        XCTAssertNil(PeerPortInventory.parseSocketName("127.0.0.1:65536"))
        XCTAssertNil(PeerPortInventory.parseSocketName("127.0.0.1:0"))
    }

    func testIncompleteOrOversizedScanCannotBecomeAnEmptyInventory() {
        guard case let .complete(rows) = PeerPortInventory.parseLsof("p12\nf3\ni12345\nn127.0.0.1:3000\n") else {
            return XCTFail("valid scan should be complete")
        }
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].pid, 12)
        XCTAssertEqual(rows[0].hostPort, 3000)
        XCTAssertEqual(PeerPortInventory.parseLsof(String(repeating: "x", count: 300_000)), .incomplete)
        XCTAssertEqual(PeerPortInventory.parseLsof("pbad\nf3\nn127.0.0.1:3000\n"), .incomplete)
    }

    func testEndpointActionsFailClosedUnlessFreshAndLoopbackSafe() {
        func endpoint(_ bind: String, _ availability: PeerPortAvailability, verified: Bool = false) -> PeerPortEndpoint {
            PeerPortEndpoint(
                id: "opaque", source: .ttyListener,
                scope: .surface(workspaceID: UUID(), surfaceID: UUID()),
                addressFamily: .ipv4, bindAddress: bind, hostPort: 8080,
                incarnation: "listener", availability: availability, loopbackVerified: verified
            )
        }
        XCTAssertTrue(endpoint("127.0.0.1", .available).isActionable)
        XCTAssertFalse(endpoint("0.0.0.0", .available).isActionable)
        XCTAssertTrue(endpoint("0.0.0.0", .available, verified: true).isActionable)
        XCTAssertFalse(endpoint("127.0.0.1", .stale).isActionable)
    }

    func testDockerInspectIncludesOnlyPublishedTCPMappings() throws {
        let inspect = """
        [{
          "Id": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
          "NetworkSettings": {
            "Ports": {
              "8080/tcp": [{"HostIp": "127.0.0.1", "HostPort": "49153"}],
              "8443/tcp": [{"HostIp": "0.0.0.0", "HostPort": "49154"}],
              "9000/tcp": null,
              "5353/udp": [{"HostIp": "127.0.0.1", "HostPort": "49155"}]
            }
          }
        }]
        """.data(using: .utf8)!

        let endpoints = try XCTUnwrap(PeerPortInventory.parseDockerInspect(inspect))
        XCTAssertEqual(Set(endpoints.map(\.hostPort)), [49153, 49154])
        XCTAssertEqual(Set(endpoints.map(\.bindAddress)), ["127.0.0.1", "0.0.0.0"])
        XCTAssertTrue(endpoints.allSatisfy { $0.source == .dockerPublished && $0.scope == .hostDocker })
        XCTAssertTrue(endpoints.allSatisfy { !$0.isActionable })
        XCTAssertTrue(endpoints.allSatisfy { !$0.loopbackVerified })
    }

    func testDockerInspectRejectsMalformedPublishedTCPBinding() {
        let inspect = """
        [{
          "Id": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
          "NetworkSettings": {"Ports": {"8080/tcp": [{"HostIp": "example.invalid", "HostPort": "49153"}]}}
        }]
        """.data(using: .utf8)!

        XCTAssertNil(PeerPortInventory.parseDockerInspect(inspect))
    }
}
