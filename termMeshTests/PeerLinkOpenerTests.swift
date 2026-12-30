import Darwin
import XCTest

@testable import term_mesh_DEV

final class PeerLinkOpenerTests: XCTestCase {
    func testLoopbackNamesNeedTheRemotePort() {
        let cases: [(String, Int)] = [
            ("http://localhost:3000/login?a=1", 3000),
            ("http://LOCALHOST:3000", 3000),
            ("http://127.0.0.1:8080/", 8080),
            ("http://127.0.0.2/", 80),
            ("https://[::1]/", 443),
            ("http://0.0.0.0:5173", 5173),
            ("http://app.localhost:4000/", 4000),
        ]
        for (text, port) in cases {
            guard case .loopback(_, let found) = PeerLinkRoute.of(text) else {
                XCTFail("\(text) is not loopback")
                continue
            }
            XCTAssertEqual(found, port, text)
        }
    }

    func testOtherWebLinksOpenAsTheyAre() {
        for text in ["https://example.com/a", "http://10.0.0.4:3000/", "http://127.example.com/", "http://localhost.example.com/"] {
            XCTAssertEqual(PeerLinkRoute.of(text), .direct(URL(string: text)!), text)
        }
    }

    func testOnlyWebLinksOpen() {
        for text in ["file:///etc/passwd", "vscode://x", "mailto:a@b.c", "localhost:3000", "http://a/\nb", ""] {
            XCTAssertEqual(PeerLinkRoute.of(text), .refused, text)
        }
    }

    func testLocalURLKeepsNamesThatReachTheForward() {
        let cases: [(String, Int, String)] = [
            ("http://localhost:3000/a?b=%20c#d", 3000, "http://localhost:3000/a?b=%20c#d"),
            ("http://127.0.0.1:3000/", 3000, "http://127.0.0.1:3000/"),
            ("http://0.0.0.0:3000/", 3000, "http://localhost:3000/"),
            ("http://[::1]:3000/", 3000, "http://localhost:3000/"),
            ("http://localhost:3000/", 50123, "http://localhost:50123/"),
            ("http://localhost/", 80, "http://localhost/"),
            ("http://localhost/", 50123, "http://localhost:50123/"),
        ]
        for (text, port, expected) in cases {
            XCTAssertEqual(PeerLinkRoute.localURL(for: URL(string: text)!, port: port)?.absoluteString, expected)
        }
    }

    private func asks(_ text: String, gesture: Bool, onThisMac: Bool = false, approved: Bool = false) -> Bool {
        PeerLinkConsent.asksFirst(
            PeerLinkRoute.of(text), gesture: gesture, paneIsOnThisMac: onThisMac, portApproved: approved
        )
    }

    func testARemotePortOpensUnaskedOnlyWhenApprovedAndTheUserJustActed() {
        let link = "http://localhost:3000/"
        XCTAssertFalse(asks(link, gesture: true, approved: true))
        XCTAssertTrue(asks(link, gesture: false, approved: true))
        XCTAssertTrue(asks(link, gesture: true, approved: false))
        XCTAssertTrue(asks(link, gesture: false, approved: false))
    }

    func testARemoteWebLinkOpensUnaskedOnlyWhenTheUserJustActed() {
        XCTAssertFalse(asks("https://example.com/", gesture: true))
        XCTAssertTrue(asks("https://example.com/", gesture: false))
    }

    func testAPaneOfThisMacNeverAsks() {
        for link in ["http://localhost:3000/", "https://example.com/"] {
            XCTAssertFalse(asks(link, gesture: false, onThisMac: true), link)
        }
    }

    func testAClickOrKeyPressCountsForAFewSeconds() {
        let window = PeerLinkConsent.gestureWindow
        XCTAssertTrue(PeerLinkConsent.isRecent(sinceInput: [0, 900]))
        XCTAssertTrue(PeerLinkConsent.isRecent(sinceInput: [900, window - 0.1]))
        XCTAssertFalse(PeerLinkConsent.isRecent(sinceInput: [window, 900]))
    }

    func testForwardArgumentsNameTheOwnerAndStayOnLoopback() throws {
        let arguments = try PeerLinkForward.arguments(
            target: "me@host", sshPort: 2222, identityFile: nil, remotePort: 3000, localPort: 3000, owner: 4242
        )
        XCTAssertTrue(arguments.contains("127.0.0.1:3000:localhost:3000"))
        XCTAssertEqual(arguments.suffix(2), ["--", "me@host"])
        XCTAssertEqual(PeerSSHTunnel.ownerPidFromArgv("/usr/bin/ssh " + arguments.joined(separator: " ")), 4242)
        XCTAssertThrowsError(try PeerLinkForward.arguments(
            target: "-oProxyCommand=x", sshPort: nil, identityFile: nil, remotePort: 3000, localPort: 3000
        ))
    }

    /// A listener that keeps connections open, or hangs up at once the way ssh
    /// does when it cannot reach the far port.
    private func listen(family: Int32, hangsUp: Bool) throws -> (port: Int, stop: () -> Void) {
        let fd = socket(family, SOCK_STREAM, 0)
        var v4 = sockaddr_in()
        v4.sin_family = sa_family_t(AF_INET)
        v4.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var v6 = sockaddr_in6()
        v6.sin6_family = sa_family_t(AF_INET6)
        v6.sin6_addr = in6addr_loopback
        var storage = sockaddr_storage()
        var length = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
        withUnsafeMutableBytes(of: &storage) { raw in
            if family == AF_INET {
                withUnsafeBytes(of: &v4) { raw.copyMemory(from: $0) }
            } else {
                withUnsafeBytes(of: &v6) { raw.copyMemory(from: $0) }
            }
        }
        let bound = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address -> Bool in
                Darwin.bind(fd, address, length) == 0 && Darwin.listen(fd, 8) == 0 && getsockname(fd, address, &length) == 0
            }
        }
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        // The port sits at the same offset in both address families.
        let port = withUnsafeBytes(of: &storage) { Int($0[2]) << 8 | Int($0[3]) }
        if hangsUp {
            Thread.detachNewThread {
                while true {
                    let client = accept(fd, nil, nil)
                    guard client >= 0 else { return }
                    close(client)
                }
            }
        }
        return (port, { shutdown(fd, SHUT_RDWR); close(fd) })
    }

    func testProbeTellsAServerFromSSHHangingUp() throws {
        let serving = try listen(family: AF_INET, hangsUp: false)
        XCTAssertEqual(PeerLinkForward.probe(port: serving.port), .open)
        serving.stop()
        XCTAssertEqual(PeerLinkForward.probe(port: serving.port), .refused)
        let hungUp = try listen(family: AF_INET, hangsUp: true)
        XCTAssertEqual(PeerLinkForward.probe(port: hungUp.port), .closed)
        hungUp.stop()
    }

    func testAnIPv6OnlyServerMakesThePortUsed() async throws {
        let server = try listen(family: AF_INET6, hangsUp: false)
        let owner = await PeerLinkForward.listener(on: server.port)
        XCTAssertNotNil(owner)
        server.stop()
        let after = await PeerLinkForward.listener(on: server.port)
        XCTAssertNil(after)
    }
}
